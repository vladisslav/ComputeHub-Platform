package ComputeHub::Controller::Resources;
use v5.42;
use Mojo::Base 'Mojolicious::Controller';

use JSON::PP ();
use Mojo::Util qw(secure_compare);

my $json = JSON::PP->new->utf8->allow_bignum;
my %errors = (
    invalid_input           => [400, 'The request is invalid.'],
    unauthorized            => [401, 'A valid bearer token is required.'],
    not_found               => [404, 'The resource was not found.'],
    name_conflict           => [409, 'The name is already in use.'],
    node_disabled           => [409, 'The node is disabled.'],
    insufficient_capacity   => [409, 'The node has insufficient capacity.'],
    reservation_id_conflict => [409, 'This reservation ID is associated with different request parameters.'],
    reservation_released    => [409, 'This reservation ID has already been released. Use a new ID for a new reservation.'],
    idempotency_conflict    => [409, 'This Idempotency-Key is already associated with a different request.'],
    operation_in_progress  => [409, 'This instance already has an active operation.'],
    invalid_transition     => [409, 'The action is invalid for the current instance state.'],
    internal_error          => [500, 'An internal error occurred.'],
    auth_unconfigured       => [503, 'Resource authentication is unavailable.'],
    db_busy                 => [503, 'The database is busy.'],
    db_unavailable          => [503, 'The database is unavailable.'],
    write_outcome_unknown   => [503, 'The write outcome could not be confirmed. Check the resource before retrying.'],
);

sub authenticate ($c, $expected) {
    return _error($c, 'auth_unconfigured') unless defined $expected;
    my $authorization = $c->req->headers->authorization // '';
    return 1 if $authorization =~ /\ABearer ([!-~]+)\z/i && secure_compare($expected, $1);
    $c->res->headers->www_authenticate('Bearer');
    return _error($c, 'unauthorized');
}

sub register_node ($c) {
    my $body = _body($c, qw(name total)) or return _error($c, 'invalid_input');
    my $name = _name($body->{name}) // return _error($c, 'invalid_input');
    my $total = _quantities($body->{total}) or return _error($c, 'invalid_input');
    return _execute($c, 'register_node', [{name => $name, total => $total}], 201);
}

sub list_nodes ($c) {
    my $filters = _filters($c) or return _error($c, 'invalid_input');
    return _execute($c, 'list_nodes', [$filters]);
}

sub get_node ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _execute($c, 'get_node', [$id]);
}

sub set_availability ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    my $body = _body($c, 'availability') or return _error($c, 'invalid_input');
    my $availability = $body->{availability};
    return _error($c, 'invalid_input') unless defined $availability && !ref $availability
        && $availability =~ /\A(?:active|disabled)\z/;
    return _execute($c, 'set_availability', [$id, $availability]);
}

sub create_reservation ($c) {
    my $body = _body($c, qw(id node_id name resources)) or return _error($c, 'invalid_input');
    my $id = _uuid($body->{id}) // return _error($c, 'invalid_input');
    my $node_id = _uuid($body->{node_id}) // return _error($c, 'invalid_input');
    my $name = _name($body->{name}) // return _error($c, 'invalid_input');
    my $resources = _quantities($body->{resources}) or return _error($c, 'invalid_input');
    return _execute($c, 'create_reservation', [{id => $id, node_id => $node_id, name => $name, resources => $resources}]);
}

sub list_reservations ($c) {
    my $filters = _filters($c, qw(node_id name)) or return _error($c, 'invalid_input');
    return _execute($c, 'list_reservations', [$filters]);
}

sub get_reservation ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _execute($c, 'get_reservation', [$id]);
}

sub release_reservation ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _execute($c, 'release_reservation', [$id], 204);
}

sub provision_instance ($c) {
    my $body = _body($c, qw(node_id name resources)) or return _error($c, 'invalid_input');
    my $node_id = _uuid($body->{node_id}) // return _error($c, 'invalid_input');
    my $name = _name($body->{name}) // return _error($c, 'invalid_input');
    my $resources = _quantities($body->{resources}) or return _error($c, 'invalid_input');
    return _submit($c, 'provision', undef, {node_id => $node_id, name => $name, resources => $resources});
}

sub instance_action ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    my $body = _body($c, 'action') or return _error($c, 'invalid_input');
    my $action = $body->{action};
    return _error($c, 'invalid_input') unless defined $action && !ref $action && $action =~ /\A(?:start|stop|reboot)\z/;
    return _submit($c, $action, $id, {});
}

sub delete_instance ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _submit($c, 'delete', $id, {});
}

sub list_instances ($c) {
    my $filters = _filters($c, qw(node_id name)) or return _error($c, 'invalid_input');
    return _execute($c, 'list_instances', [$filters], 200, 'lifecycle_service');
}

sub get_instance ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _execute($c, 'get_instance', [$id], 200, 'lifecycle_service');
}

sub get_operation ($c) {
    my $id = _uuid($c->stash('id')) // return _error($c, 'invalid_input');
    return _execute($c, 'get_operation', [$id], 200, 'lifecycle_service');
}

sub _submit ($c, $action, $id, $input) {
    my $keys = $c->req->headers->every_header('Idempotency-Key');
    return _error($c, 'invalid_input') unless @$keys == 1 && $keys->[0] =~ /\A[!-~]{1,128}\z/;
    return _execute($c, 'submit', [$action, $keys->[0], $id, $input, $c->req->request_id], 202, 'lifecycle_service');
}

sub _execute ($c, $operation, $args, $status = 200, $service_name = 'resource_service') {
    # The promise spans the child transaction. The HTTP event loop remains
    # available while a database request waits for a connection or response.
    my $writes = $c->req->method !~ /\A(?:GET|HEAD)\z/;
    $c->render_later;
    return $c->app->execute_resource_p($service_name, $operation, $args, $writes, $c->tx)->then(
        sub ($result) { _render_result($c, $operation, $status, $result, $writes) },
        sub { _error($c, $writes ? 'write_outcome_unknown' : 'db_unavailable') },
    );
}

sub _render_result ($c, $operation, $status, $result, $writes) {
    return _error($c, 'internal_error') unless ref $result eq 'HASH';
    my $data = $result->{data};
    my $code = $result->{error};
    # A dispatched write may have committed even if the reply lacks its result.
    $code //= $writes ? 'write_outcome_unknown' : 'db_unavailable'
        if $status != 204 && ref $data ne 'HASH';
    if ($code) {
        my $message;
        if ($code eq 'write_outcome_unknown') {
            $message = 'Check the reservation by UUID before retrying. Reuse the original UUID and request parameters.'
                if $operation eq 'create_reservation';
            $message = 'Retry the same request with the original Idempotency-Key to recover its operation.'
                if $operation eq 'submit';
        }
        return _error($c, $code, $message);
    }
    return $c->rendered(204) if $status == 204;

    $status = 201 if $operation eq 'create_reservation' && $result->{created};
    if ($status == 201) {
        my $collection = $operation eq 'register_node' ? 'nodes' : 'reservations';
        $c->res->headers->location("/v1/$collection/$data->{id}");
    }
    $c->res->headers->location("/v1/operations/$data->{operation_id}") if $status == 202;
    return $c->render(status => $status, json => $data);
}

sub _error ($c, $code, $message = undef) {
    $code = 'internal_error' unless exists $errors{$code};
    my ($status, $default) = @{$errors{$code}};
    my $request_id = $c->req->request_id;
    if ($status >= 500) {
        $c->app->log->warn({event => 'resources.error', request_id => $request_id, code => $code});
    }
    $c->render(status => $status, json => {
        error => {code => $code, message => $message // $default}, request_id => $request_id,
    });
    return undef;
}

sub _body ($c, @keys) {
    return undef unless ($c->req->headers->content_type // '') =~ /\Aapplication\/json(?:\s*;.*)?\z/i;
    my $body = eval { $json->decode($c->req->body) };
    return _has_fields($body, @keys) ? $body : undef;
}

sub _has_fields ($data, @keys) {
    return ref $data eq 'HASH' && keys(%$data) == @keys && !grep { !exists $data->{$_} } @keys;
}

sub _uuid ($value) {
    return undef unless defined $value && !ref $value
        && $value =~ /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i;
    return lc $value;
}

sub _name ($value) {
    return undef unless defined $value && !ref $value && length($value) <= 100
        && index($value, "\0") < 0 && $json->encode($value) =~ /\A"/;
    $value =~ s/\A +| +\z//g;
    return length($value) ? $value : undef;
}

sub _quantities ($data) {
    my @keys = qw(vcpu memory_mib disk_mib);
    return undef unless _has_fields($data, @keys);
    my %values;
    for my $key (@keys) {
        my $value = $data->{$key};
        # Preserve exact decimal values until integer and range checks finish.
        if (ref($value) eq 'Math::BigFloat' || ref($value) eq 'Math::BigInt') {
            return undef unless $value->bcmp(1) >= 0 && $value->bcmp(2147483647) <= 0 && $value->is_int;
            $value = $value->numify;
        }
        return undef unless defined $value && !ref $value && $json->encode($value) =~ /\A[1-9][0-9]{0,9}\z/
            && $value <= 2147483647;
        $values{$key} = 0 + $value;
    }
    return \%values;
}

sub _filters ($c, @fields) {
    my $query = $c->req->url->query->to_hash;
    my %allowed = map { ($_ => 1) } qw(limit after), @fields;
    return undef if grep { !$allowed{$_} || ref $query->{$_} } keys %$query;
    my $limit = $query->{limit} // 50;
    return undef unless $limit =~ /\A[1-9][0-9]{0,2}\z/ && $limit <= 100;

    my %filters = (limit => 0 + $limit);
    for my $key (qw(after node_id name)) {
        next unless exists $query->{$key};
        my $value = $key eq 'name' ? _name($query->{$key}) : _uuid($query->{$key});
        return undef unless defined $value;
        $filters{$key} = $value;
    }
    return \%filters;
}

1;
