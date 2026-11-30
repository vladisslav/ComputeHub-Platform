package ComputeHub::Service::Resources;
use v5.42;
use Mojo::Base 'ComputeHub::Service::Database';
use ComputeHub::Service::Database qw(fail);

use ComputeHub::Repository::Resources;

use constant {
    RESOURCE_KEYS => [qw(vcpu memory_mib disk_mib)],
};

sub register_node ($self, $input) {
    return $self->_transaction(1, sub ($db) {
        return {data => _node(ComputeHub::Repository::Resources::register_node($db, $input->{name}, $input->{total}))};
    });
}

sub list_nodes ($self, $filters) {
    return $self->_transaction(0, sub ($db) {
        my $rows = ComputeHub::Repository::Resources::list_nodes($db, $filters->{limit} + 1, $filters->{after});
        return {data => $self->_page($rows, $filters->{limit}, \&_node)};
    });
}

sub get_node ($self, $id) {
    return $self->_transaction(0, sub ($db) {
        my $node = ComputeHub::Repository::Resources::get_node($db, $id) or fail('not_found');
        return {data => _node($node)};
    });
}

sub set_availability ($self, $id, $availability) {
    return $self->_transaction(1, sub ($db) {
        ComputeHub::Repository::Resources::lock_node($db, $id) or fail('not_found');
        ComputeHub::Repository::Resources::set_availability($db, $id, $availability);
        return {data => _node(ComputeHub::Repository::Resources::get_node($db, $id))};
    });
}

sub list_reservations ($self, $filters) {
    return $self->_transaction(0, sub ($db) {
        my $rows = ComputeHub::Repository::Resources::list_reservations($db, $filters->{limit} + 1, $filters);
        return {data => $self->_page($rows, $filters->{limit}, \&ComputeHub::Repository::Resources::reservation_view)};
    });
}

sub get_reservation ($self, $id) {
    return $self->_transaction(0, sub ($db) {
        my $row = _standalone($db, $id) or fail('not_found');
        return {data => ComputeHub::Repository::Resources::reservation_view($row)};
    });
}

sub create_reservation ($self, $input) {
    return $self->_transaction(1, sub ($db) {
        my ($id, $node_id, $name) = @$input{qw(id node_id name)};
        if (my $existing = _standalone($db, $id)) {
            return _replay($existing, $input);
        }
        # Recheck replay under the lock. A same-node request may have claimed
        # the UUID while this transaction waited on the node row.
        my $node = ComputeHub::Repository::Resources::lock_node($db, $node_id);
        if (my $existing = _standalone($db, $id)) {
            return _replay($existing, $input);
        }
        fail('not_found') unless $node;
        fail('name_conflict') if ComputeHub::Repository::Resources::held_name($db, $node_id, $name);
        fail('node_disabled') unless $node->{availability} eq 'active';
        fail('insufficient_capacity') unless ComputeHub::Repository::Resources::fits($db, $node_id, $input->{resources});

        if (my $row = ComputeHub::Repository::Resources::create_reservation($db, $input)) {
            return {data => ComputeHub::Repository::Resources::reservation_view($row), created => 1};
        }
        # A different node can win the UUID without holding this node's lock.
        return _replay(_standalone($db, $id), $input);
    });
}

sub release_reservation ($self, $id) {
    return $self->_transaction(1, sub ($db) {
        my $row = _standalone($db, $id) or fail('not_found');
        ComputeHub::Repository::Resources::lock_node($db, $row->{node_id}) or fail('internal_error');
        $row = _standalone($db, $id) or fail('not_found');
        ComputeHub::Repository::Resources::release_reservation($db, $id) unless defined $row->{released_at};
        return {};
    });
}

sub _standalone ($db, $id) {
    my $row = ComputeHub::Repository::Resources::get_reservation($db, $id);
    fail('not_found') if $row && ($row->{kind} // '') ne 'standalone';
    return $row;
}

sub _replay ($row, $input) {
    fail('internal_error') unless $row;
    fail('reservation_id_conflict') if $row->{node_id} ne $input->{node_id} || $row->{name} ne $input->{name}
        || grep { $row->{$_} != $input->{resources}{$_} } RESOURCE_KEYS->@*;
    fail('reservation_released') if defined $row->{released_at};
    return {data => ComputeHub::Repository::Resources::reservation_view($row), created => 0};
}

sub _node ($row) {
    my %view = map { ($_ => $row->{$_}) } qw(id name availability created_at);
    for my $key (RESOURCE_KEYS->@*) {
        my $total = $row->{$key};
        my $allocated = $row->{"allocated_$key"} // 0;
        fail('internal_error') if $allocated !~ /\A[0-9]{1,10}\z/ || $allocated > $total;
        $view{total}{$key} = 0 + $total;
        $view{allocated}{$key} = 0 + $allocated;
        $view{available}{$key} = $total - $allocated;
    }
    return \%view;
}

1;

=head1 NAME

ComputeHub::Service::Resources - node capacity and standalone reservations

=head1 CONCURRENCY

The node row is the serialization point for capacity changes across standalone
reservations and managed instances. All three resource dimensions must fit.
Only rows with a null release timestamp hold capacity. Writers take the node
lock before reading available capacity or changing it. Under READ COMMITTED
the subsequent capacity query sees allocations committed while the lock was
being acquired.

=head1 METHODS

Successful data results use C<{data => ...}>. Domain and database failures
use C<{error => $code}>.

=head2 register_node($input)

Insert a node from C<name> and C<total> and return its resource view.
C<total> supplies C<vcpu>, C<memory_mib> and C<disk_mib>.

=head2 list_nodes($filters), get_node($id)

Return a UUID-ordered page using C<limit> and optional C<after>, or a single
node by UUID. Each view includes total, allocated and available capacity.

=head2 set_availability($id, $availability)

Change admission for a node and return its updated view. The node lock orders
the change against concurrent allocation. Existing reservations retain capacity.

=head2 list_reservations($filters), get_reservation($id)

Return standalone reservation history, including released rows. The list
accepts C<limit> and optional C<node_id>, C<name> and C<after>. A managed
instance is invisible to the standalone lookup.

=head2 create_reservation($input)

Reserve capacity using the client-supplied C<id>, C<node_id>, C<name> and
C<resources>. The UUID identifies immutable request parameters across retries.
An exact replay of a held reservation returns the existing view with
C<created => 0>. New allocations return C<created => 1>. A released UUID
cannot be reused.

=head2 release_reservation($id)

Release capacity while retaining the standalone reservation as history.
Success returns an empty hash, including repeated release of an existing UUID.

=cut
