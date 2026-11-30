package ComputeHub::Service::Lifecycle;
use v5.42;
use Mojo::Base 'ComputeHub::Service::Database';

use ComputeHub::Repository::Lifecycle;
use ComputeHub::Repository::Resources;
use ComputeHub::Service::Database qw(fail);
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(encode_json);

my %allowed = (
    start => {stopped => 'starting'},
    stop => {running => 'stopping'},
    reboot => {running => 'rebooting'},
    delete => {map { ($_ => 'deleting') } qw(stopped running error)},
);

sub submit ($self, $action, $key, $id, $input, $request_id) {
    my $key_hash = sha256_hex($key);
    my $fingerprint = sha256_hex(encode_json([$action, $id, $input]));

    return $self->_transaction(1, sub ($db) {
        # A competing key insert waits for its owner. The replay SELECT is a
        # separate statement so it sees the winner's committed operation.
        my $claim = ComputeHub::Repository::Lifecycle::claim_key($db, $key_hash, $fingerprint);
        unless ($claim) {
            my $prior = ComputeHub::Repository::Lifecycle::accepted_request($db, $key_hash) or fail('internal_error');
            fail('idempotency_conflict') if $prior->{fingerprint} ne $fingerprint;
            return {data => {operation_id => $prior->{operation_id}, instance_id => $prior->{instance_id}}};
        }

        my $operation = $claim->{operation_id};
        my ($instance, $prior_state);
        if ($action eq 'provision') {
            $instance = _allocate($db, $input);
        } else {
            my $row = ComputeHub::Repository::Lifecycle::lock_instance($db, $id) or fail('not_found');
            fail('operation_in_progress') if ComputeHub::Repository::Lifecycle::in_progress($db, $id);
            $prior_state = $row->{state};
            my $transition = $allowed{$action}{$prior_state} or fail('invalid_transition');
            ComputeHub::Repository::Lifecycle::set_state($db, $id, $transition);
            $instance = $id;
        }
        ComputeHub::Repository::Lifecycle::create_operation($db, $operation, $instance, $action, $prior_state, $request_id);
        ComputeHub::Repository::Lifecycle::schedule($db, $operation);
        ComputeHub::Repository::Lifecycle::audit($db, $operation, 'accepted');
        return {data => {operation_id => $operation, instance_id => $instance}};
    });
}

sub list_instances ($self, $filters) {
    return $self->_transaction(0, sub ($db) {
        my $rows = ComputeHub::Repository::Resources::list_reservations($db, $filters->{limit} + 1, $filters, 'managed');
        return {data => $self->_page($rows, $filters->{limit}, \&ComputeHub::Repository::Resources::reservation_view)};
    });
}

sub get_instance ($self, $id) {
    return $self->_transaction(0, sub ($db) {
        my $row = ComputeHub::Repository::Resources::get_reservation($db, $id) or fail('not_found');
        fail('not_found') unless $row->{kind} eq 'managed';
        return {data => ComputeHub::Repository::Resources::reservation_view($row)};
    });
}

sub get_operation ($self, $id) {
    return $self->_transaction(0, sub ($db) {
        my $row = ComputeHub::Repository::Lifecycle::operation_view($db, $id) or fail('not_found');
        $row->{attempts} = 0 + $row->{attempts};
        return {data => $row};
    });
}

sub _allocate ($db, $input) {
    my $id = $input->{node_id};
    my $node = ComputeHub::Repository::Resources::lock_node($db, $id) or fail('not_found');
    fail('name_conflict') if ComputeHub::Repository::Resources::held_name($db, $id, $input->{name});
    fail('node_disabled') unless $node->{availability} eq 'active';
    fail('insufficient_capacity') unless ComputeHub::Repository::Resources::fits($db, $id, $input->{resources});
    return ComputeHub::Repository::Lifecycle::provision($db, $input);
}

1;

=head1 NAME

ComputeHub::Service::Lifecycle - transactional acceptance of instance operations

=head1 METHODS

=head2 submit($action, $key, $id, $input, $request_id)

Accept a validated lifecycle request. C<$key> is the caller's idempotency key.
C<$id> identifies an existing instance and is undefined for provision, which
takes its allocation arguments from C<$input>. C<$request_id> correlates the
accepted operation with the HTTP request.

The key hash, request fingerprint, instance transition, operation, outbox
intent and audit event commit together. An exact replay returns the existing
operation and instance IDs in C<data>. A key reused for a different fingerprint
returns C<idempotency_conflict>. Rejected requests roll back the key claim.

Provision locks the node before allocating capacity. Actions on an existing
instance serialize on its row. The partial unique index on active operations
also enforces the one-operation-per-instance rule at the database boundary.
The outbox makes acceptance independent of Minion availability.

=head2 list_instances($filters), get_instance($id)

Return managed instances as a page or by UUID. The list takes C<limit> and
optional C<after>, C<node_id> and C<name>. Results use the C<data> or C<error>
service envelope.

=head2 get_operation($id)

Return the operation status view by UUID in C<data>, or a service error.

=cut
