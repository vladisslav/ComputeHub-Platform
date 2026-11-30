package ComputeHub::Provider::Simulator;
use v5.42;
use Mojo::Base 'ComputeHub::Service::Database';

use ComputeHub::Repository::Work;

has 'fault';

my %start_state = (start => 'stopped', stop => 'running', reboot => 'running');
my %finish_state = (start => 'running', stop => 'stopped', reboot => 'running');

sub apply ($self, $claim) {
    return $self->_transaction(1, sub ($db) {
        my $operation = ComputeHub::Repository::Work::lock_operation($db, $claim->{id});
        return {} unless $operation && ComputeHub::Repository::Work::live_fence($db, $claim->{id}, $claim->{fence});
        if (my $receipt = ComputeHub::Repository::Work::receipt($db, $operation->{id})) {
            return {data => {kind => 'success', state => $receipt->{state}}};
        }

        my $id = $operation->{instance_id};
        my $action = $operation->{action};
        my $row = $db->query('SELECT state FROM simulator_instances WHERE instance_id = ?', $id)->hash;
        my $observed = $row ? $row->{state} : 'released';
        if (my $fault = $self->fault) {
            my $kind = $fault->($operation);
            if (defined $kind) {
                die "Invalid simulator fault kind\n" unless $kind =~ /\A(?:transient|permanent|unknown)\z/;
                return {data => {kind => $kind, observed => $observed}};
            }
        }

        my $state;
        if ($action eq 'provision' && !$row) {
            $state = 'stopped';
            $db->query('INSERT INTO simulator_instances (instance_id, state) VALUES (?, ?)', $id, $state);
        } elsif ($action eq 'delete') {
            $state = 'released';
            $db->query('DELETE FROM simulator_instances WHERE instance_id = ?', $id);
        } elsif (exists $start_state{$action} && $observed eq $start_state{$action}) {
            $state = $finish_state{$action};
            $db->query('UPDATE simulator_instances SET state = ? WHERE instance_id = ?', $state, $id);
        } else {
            return {data => {kind => 'permanent', observed => $observed}};
        }
        $db->query('INSERT INTO simulator_receipts (operation_id, state) VALUES (?, ?)', $operation->{id}, $state);
        return {data => {kind => 'success', state => $state}};
    });
}

1;

=head1 NAME

ComputeHub::Provider::Simulator - transactional provider effects and receipts

=head1 METHODS

=head2 apply($claim)

Apply the action identified by the claimed operation UUID and fence. Returns
a C<data> outcome describing success or a provider failure, a sanitized
database error, or an empty hash if the claim is no longer live.

The operation lock serializes the fence check, receipt lookup and effect.
A simulator state change and its operation receipt commit together. After
a crash between this commit and domain finalization, another attempt can
return the recorded state without applying the effect again. The simulator
only locks the operation in this transaction. Capacity changes belong to
domain finalization under its broader lock order.

An injected C<fault> callback receives the locked operation and can return
C<transient>, C<permanent> or C<unknown> before any simulator write.

=cut
