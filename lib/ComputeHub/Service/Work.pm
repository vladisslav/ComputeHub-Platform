package ComputeHub::Service::Work;
use v5.42;
use Mojo::Base 'ComputeHub::Service::Database';

use ComputeHub::Repository::Lifecycle;
use ComputeHub::Repository::Resources;
use ComputeHub::Repository::Work;
use ComputeHub::Service::Database qw(fail);
use Mojo::Util qw(steady_time);

has dispatch_lease_seconds => 15;
has worker_lease_seconds => 30;
has visibility_seconds => 60;

my %success = (provision => 'stopped', start => 'running', stop => 'stopped', reboot => 'running', delete => 'released');

sub claim_delivery ($self) {
    return $self->_transaction(1, sub ($db) {
        my $selected = ComputeHub::Repository::Work::next_delivery($db) or return {};
        my $id = $selected->{id};
        # The operation lock also guards outbox changes. Read a fresh snapshot after taking it.
        my $operation = ComputeHub::Repository::Work::operation($db, $id);
        my $delivery = ComputeHub::Repository::Work::delivery($db, $id);
        return {} unless $delivery && $operation->{status} eq 'pending'
            && $delivery->{state} ne 'blocked' && $delivery->{due_now};

        my $generation = $operation->{generation};
        if ($delivery->{state} eq 'queued') {
            ComputeHub::Repository::Work::schedule_probe($db, $id, $self->visibility_seconds);
            return {data => {kind => 'probe', id => $id, generation => $generation, job_id => $delivery->{job_id}}};
        }
        if ($delivery->{deliveries} >= 3) {
            _block($db, $id);
            return {data => {kind => 'handled', id => $id, code => 'delivery_blocked'}};
        }
        if ($delivery->{state} eq 'dispatching') {
            $generation = _reissue($db, $id);
        }
        my $token = ComputeHub::Repository::Work::start_dispatch($db, $id, $self->dispatch_lease_seconds);
        return {data => {kind => 'enqueue', id => $id, generation => $generation, token => $token}};
    });
}

sub acknowledge ($self, $ticket, $result) {
    return $self->_transaction(1, sub ($db) {
        my $id = $ticket->{id};
        my ($operation, $delivery) = _pending_delivery($db, $id, $ticket->{generation});
        return {} unless $delivery && $delivery->{state} eq 'dispatching'
            && $delivery->{dispatch_token} eq $ticket->{token};

        if (defined $result->{job_id}) {
            ComputeHub::Repository::Work::acknowledge($db, $id, $result->{job_id}, $self->visibility_seconds);
            ComputeHub::Repository::Lifecycle::audit($db, $id, 'dispatched');
        } elsif ($result->{rejected}) {
            ComputeHub::Repository::Work::ready_delivery($db, $id, $delivery->{deliveries} - 1, 30);
        }
        return {};
    });
}

sub lost_delivery ($self, $ticket) {
    return $self->_transaction(1, sub ($db) {
        my $id = $ticket->{id};
        my ($operation, $delivery) = _pending_delivery($db, $id, $ticket->{generation});
        return {} unless $delivery && $delivery->{state} eq 'queued' && $delivery->{job_id} eq $ticket->{job_id};
        if ($delivery->{deliveries} >= 3) {
            _block($db, $id);
            return {data => {code => 'delivery_blocked'}};
        }
        _reissue($db, $id);
        ComputeHub::Repository::Work::ready_delivery($db, $id, $delivery->{deliveries});
        return {};
    });
}

sub claim_job ($self, $id, $generation) {
    return $self->_transaction(1, sub ($db) {
        my ($operation, $delivery) = _pending_delivery($db, $id, $generation);
        return {} unless $delivery && $delivery->{state} =~ /\A(?:dispatching|queued)\z/ && $operation->{attempts} < 3;
        my $claim = ComputeHub::Repository::Work::claim_worker($db, $id, $self->worker_lease_seconds);
        ComputeHub::Repository::Lifecycle::audit($db, $id, 'worker_claimed');
        return {data => $claim};
    });
}

sub finish_job ($self, $claim, $result) {
    return $self->_transaction(1, sub ($db) {
        my $operation = _lock_running($db, $claim->{id}) or return {};
        return {} unless ComputeHub::Repository::Work::live_fence($db, $claim->{id}, $claim->{fence});
        my $receipt = ComputeHub::Repository::Work::receipt($db, $claim->{id});
        $result = {kind => 'success', state => $receipt->{state}} if $receipt;
        return _settle($db, $operation, $result);
    });
}

sub recover_expired ($self) {
    return $self->_transaction(1, sub ($db) {
        my $candidate = ComputeHub::Repository::Work::expired_worker($db) or return {};
        my $operation = _lock_running($db, $candidate->{id}) or return {};
        return {} if ComputeHub::Repository::Work::live_fence($db, $operation->{id}, $operation->{fence});
        my $receipt = ComputeHub::Repository::Work::receipt($db, $operation->{id});
        ComputeHub::Repository::Lifecycle::audit($db, $operation->{id}, 'worker_lease_expired');
        return _settle($db, $operation, $receipt ? {kind => 'success', state => $receipt->{state}} : {kind => 'unknown'});
    });
}

sub rearm ($self, $id) {
    return $self->_transaction(1, sub ($db) {
        my $operation = ComputeHub::Repository::Work::lock_operation($db, $id) or fail('not_found');
        my $delivery = ComputeHub::Repository::Work::delivery($db, $id);
        fail('delivery_not_blocked') unless $operation->{status} eq 'pending'
            && ($operation->{error_code} // '') eq 'delivery_blocked' && $delivery && $delivery->{state} eq 'blocked';
        ComputeHub::Repository::Work::advance_delivery($db, $id);
        ComputeHub::Repository::Work::ready_delivery($db, $id, 0);
        ComputeHub::Repository::Lifecycle::audit($db, $id, 'delivery_rearmed');
        return {};
    });
}

# Read one database snapshot through the usual transaction error handling.
# Include up to 20 blocked operation IDs for the operator command by default.
sub diagnostics ($self, $show_blocked_operations = 1) {
    return $self->_transaction(0, sub ($db) {
        # Use one consistent snapshot across the domain and Minion queries.
        $db->query('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY');
        return {data => ComputeHub::Repository::Work::diagnostics($db, $show_blocked_operations)};
    });
}

# Resolve the HTTP diagnostic snapshot or undef within the shared slot's deadline.
sub metrics_p ($self, $started = steady_time) {
    return $self->database->metrics_p(sub { $self->diagnostics(0)->{data} }, $started);
}

sub _pending_delivery ($db, $id, $generation) {
    my $operation = ComputeHub::Repository::Work::lock_operation($db, $id);
    return unless $operation && $operation->{status} eq 'pending' && $operation->{generation} eq $generation;
    return ($operation, ComputeHub::Repository::Work::delivery($db, $id));
}

sub _lock_running ($db, $id) {
    my $operation = ComputeHub::Repository::Work::operation($db, $id);
    return undef unless $operation && $operation->{status} eq 'running';
    # Use the unlocked lookup only to discover the node and instance IDs.
    # Re-read the operation under its lock before trusting status or fence.
    my $instance = ComputeHub::Repository::Resources::get_reservation($db, $operation->{instance_id})
        or fail('internal_error');
    ComputeHub::Repository::Resources::lock_node($db, $instance->{node_id}) or fail('internal_error');
    ComputeHub::Repository::Lifecycle::lock_instance($db, $instance->{id}) or fail('internal_error');
    $operation = ComputeHub::Repository::Work::lock_operation($db, $id);
    return $operation->{status} eq 'running' ? $operation : undef;
}

sub _block ($db, $id) {
    ComputeHub::Repository::Work::block_delivery($db, $id);
    ComputeHub::Repository::Lifecycle::audit($db, $id, 'delivery_blocked', 'delivery_blocked');
}

sub _reissue ($db, $id) {
    my $generation = ComputeHub::Repository::Work::advance_delivery($db, $id);
    ComputeHub::Repository::Lifecycle::audit($db, $id, 'delivery_reissued');
    return $generation;
}

sub _settle ($db, $op, $result) {
    my $id = $op->{id};
    my $kind = $result->{kind} // 'unknown';
    my $code = $kind eq 'transient' ? 'provider_temporarily_unavailable'
        : $kind eq 'permanent' ? 'provider_rejected' : 'provider_outcome_unknown';

    if ($kind eq 'success' && ($result->{state} // '') eq $success{$op->{action}}) {
        ComputeHub::Repository::Lifecycle::set_state($db, $op->{instance_id}, $result->{state});
        ComputeHub::Repository::Work::finish_worker($db, $id, 'succeeded', undef);
        ComputeHub::Repository::Lifecycle::audit($db, $id, 'succeeded');
        return {data => {status => 'succeeded', id => $id}};
    }

    if ($kind eq 'success') {
        $kind = 'unknown';
    }
    if ($kind ne 'permanent' && $op->{attempts} < 3) {
        ComputeHub::Repository::Work::retry_worker($db, $id, $code);
        ComputeHub::Repository::Lifecycle::schedule($db, $id, $op->{attempts} == 1 ? 2 : 10);
        ComputeHub::Repository::Lifecycle::audit($db, $id, 'retry_scheduled', $code);
        return {data => {status => 'pending', id => $id}};
    }

    # An ambiguous provider outcome cannot prove that capacity was released.
    # Only a known absent provision or a confirmed successful delete frees it.
    my $observed = $kind eq 'unknown' ? '' : ($result->{observed} // '');
    my $state = 'error';
    if ($op->{action} eq 'provision' && $observed eq 'released') {
        $state = 'released';
    } elsif ($op->{action} =~ /\A(?:start|stop|reboot)\z/ && $observed eq $op->{prior_state}) {
        $state = $op->{prior_state};
    }
    ComputeHub::Repository::Lifecycle::set_state($db, $op->{instance_id}, $state);
    ComputeHub::Repository::Work::finish_worker($db, $id, 'failed', $code);
    ComputeHub::Repository::Lifecycle::audit($db, $id, 'failed', $code);
    return {data => {status => 'failed', id => $id, code => $code}};
}

1;

=head1 NAME

ComputeHub::Service::Work - durable lifecycle delivery and recovery

=head1 CONCURRENCY

Each method that changes state owns a separate database transaction. The
operation row lock guards its outbox row. Paths changing instance state
or capacity acquire locks in node, instance, operation order. Paths holding
only the operation lock must leave node and instance locks to another
transaction.

The delivery generation invalidates old Minion jobs. The dispatch token
identifies the specific enqueue attempt allowed to acknowledge. The worker
fence identifies the provider attempt allowed to apply and finalize work
while its database-clock lease remains live. The delivery and provider
attempt budgets count different events.

=head1 METHODS

Methods with a transaction return C<{data => ...}> for a result,
C<{error => $code}> for failure, or an empty hash for a successful call
without data, including when a guarded action has become stale.

=head2 claim_delivery()

Lock a due outbox operation and commit an enqueue ticket, visibility probe
ticket, or handled result when delivery was blocked. An enqueue ticket
includes operation ID, generation and dispatch token. A probe ticket
includes the acknowledged Minion job ID. An empty hash means no eligible work.

=head2 acknowledge($ticket, $result)

Record the Minion job ID and schedule a visibility probe if the pending
generation and dispatch token still match. A proven pre-enqueue rejection
restores the delivery count and delays retry. An ambiguous enqueue remains
leased until expiry so recovery can replace the generation safely.

=head2 lost_delivery($ticket)

Apply a visibility probe result under the operation lock. The operation must
still be pending with the same generation and acknowledged job ID. Reissue
with a new generation or block if the potentially successful delivery budget
is exhausted.

=head2 claim_job($id, $generation)

Accept the current delivery and return a claim in C<data> with its fencing
token. Atomically increment provider attempts, set a worker lease and remove
the outbox row. A job can claim before the dispatcher acknowledges enqueue.

=head2 finish_job($claim, $result)

Settle a provider attempt only if its fence is current and its lease remains
live after all locks are acquired. A committed simulator receipt takes
precedence over the supplied provider result.

=head2 recover_expired()

Find an expired worker lease and recheck it after locking the affected rows.
A durable receipt can finalize the operation. An absent receipt follows the
bounded unknown-outcome retry path.

=head2 rearm($id)

Reopen only pending operations with a blocked delivery. Reset the delivery
budget, advance the generation and audit the operator action. Provider
attempts and allocated capacity remain as recorded.

=head2 diagnostics($show_blocked_operations = 1)

Read a repeatable-read, read-only snapshot of lifecycle and Minion counters.
The optional flag includes a bounded sample of blocked operation IDs.

=head2 metrics_p($started)

Resolve to the diagnostics snapshot without operation IDs, or undef on failure.
C<$started> defaults to the current monotonic time and anchors the shared
diagnostic slot deadline.

=cut
