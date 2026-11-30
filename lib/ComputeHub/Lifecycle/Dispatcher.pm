package ComputeHub::Lifecycle::Dispatcher;
use v5.42;
use Mojo::Base -base;

use Mojo::Util qw(steady_time);

has 'work';
has 'queue';
has 'log';

sub pass ($self) {
    my $processed = 0;
    my $deferred;
    while ($processed < 10) {
        unless ($deferred) {
            my $expired = $self->work->recover_expired;
            if (my $code = $expired->{error}) {
                return $expired if $code ne 'db_busy';
                $deferred = $expired;
                $self->_event('worker_recovery_deferred', {code => $code});
            } elsif (my $data = $expired->{data}) {
                $self->_event('worker_lease_recovered', $data);
                ++$processed;
                next;
            }
        }

        my $claim = $self->work->claim_delivery;
        return $claim if $claim->{error};
        my $ticket = $claim->{data} or last;
        ++$processed;
        my $kind = $ticket->{kind};
        if ($kind eq 'enqueue') {
            my $result = eval { $self->queue->enqueue($ticket->{id}, $ticket->{generation}) };
            next unless $result && (defined $result->{job_id} || $result->{rejected});
            my $ack = $self->work->acknowledge($ticket, $result);
            return $ack if $ack->{error};
        } elsif ($kind eq 'probe') {
            my $state = eval { $self->queue->job_state($ticket->{job_id}) } // '';
            # lost_delivery rechecks pending, generation and job ID in one
            # transaction. A worker that claimed while we probed keeps its lease.
            next unless $state =~ /\A(?:missing|failed|finished|stalled)\z/;
            my $lost = $self->work->lost_delivery($ticket);
            return $lost if $lost->{error};
            $self->_event('delivery_blocked', $ticket) if $lost->{data};
        } else {
            $self->_event('delivery_blocked', $ticket);
        }
    }
    return $deferred if $deferred && !$processed;
    return {data => $processed};
}

sub run ($self) {
    my ($stop, $idle, $last_heartbeat) = (0, 1, undef);
    local $SIG{INT} = local $SIG{TERM} = sub { $stop = 1 };
    while (!$stop) {
        my $result = $self->pass;
        if ($result->{error}) {
            $self->_event('dispatcher_failed', {code => $result->{error}});
            $idle = 5;
        } else {
            my $now = steady_time;
            if (!defined $last_heartbeat || $now - $last_heartbeat >= 60) {
                $self->_event('dispatcher_heartbeat', {});
                $last_heartbeat = $now;
            }
            $idle = $result->{data} ? 1 : ($idle < 5 ? $idle + 1 : 5);
        }
        sleep $idle unless $stop;
    }
}

sub _event ($self, $event, $data) {
    my $log = $self->log or return;
    my %entry = (event => "lifecycle.$event");
    $entry{operation_id} = $data->{id} if defined $data->{id};
    $entry{code} = $data->{code} if defined $data->{code};
    $log->info(\%entry);
}

1;

=head1 NAME

ComputeHub::Lifecycle::Dispatcher - bridge from the transactional outbox to Minion

=head1 METHODS

=head2 pass()

Process up to ten recovery or delivery items. The delivery claim commits
before contacting Minion. A missing acknowledgement can therefore represent
either a failed enqueue or a durable job. PostgreSQL resolves the ambiguity
after the dispatch lease expires by issuing a fresh generation.

Return the processed count in C<data> or a sanitized C<error>. A lock timeout
during worker recovery can defer recovery while unrelated deliveries proceed.

=head2 run()

Poll until INT or TERM. Back off while idle or on error and log a heartbeat
after successful passes, at most once per minute.

=cut
