use v5.42;
use ComputeHub;
use Test::Mojo;
use Test2::V0;

{
    package Local::ResourceService;
    use v5.42;
    use Mojo::Base -base;
    has calls => sub { [] };
    has response => sub { {} };
    sub register_node ($self, @args) { return $self->respond('register_node', @args) }
    sub list_nodes ($self, @args) { return $self->respond('list_nodes', @args) }
    sub get_node ($self, @args) { return $self->respond('get_node', @args) }
    sub set_availability ($self, @args) { return $self->respond('set_availability', @args) }
    sub create_reservation ($self, @args) { return $self->respond('create_reservation', @args) }
    sub list_reservations ($self, @args) { return $self->respond('list_reservations', @args) }
    sub get_reservation ($self, @args) { return $self->respond('get_reservation', @args) }
    sub release_reservation ($self, @args) { return $self->respond('release_reservation', @args) }
    sub respond ($self, $method, @args) {
        push @{$self->calls}, [$method, @args];
        my $response = $self->response;
        return ref $response eq 'CODE' ? $response->() : $response;
    }
}

my $token = 'synthetic-resource-token';
local %ENV = (MOJO_MODE => 'test', API_TOKEN => $token);
my $service = Local::ResourceService->new;
my $app = ComputeHub->new(resource_service => $service);
my $t = Test::Mojo->new($app);
my $auth = {Authorization => "Bearer $token"};
my $node_id = '637dc4a0-44ea-47e0-89cf-e0df23be5521';
my $id = 'd6c5892d-1a14-40e1-b401-ec459a336ab3';
my $total = {vcpu => 8, memory_mib => 16384, disk_mib => 102400};
my $requested = {vcpu => 2, memory_mib => 4096, disk_mib => 20480};
my $created_at = '2026-11-26T10:00:00Z';
my $node = {
    id => $node_id, name => 'node-a', availability => 'active', total => $total, created_at => $created_at,
    allocated => {vcpu => 0, memory_mib => 0, disk_mib => 0}, available => $total,
};
my $input = {id => $id, node_id => $node_id, name => 'vm-a', resources => $requested};
my $reservation = {%$input, state => 'reserved', created_at => $created_at, released_at => undef};

$t->get_ok('/v1/nodes')->status_is(401)->header_is('WWW-Authenticate' => 'Bearer')
    ->json_is('/error/code' => 'unauthorized');
is $t->tx->res->json->{request_id}, $t->tx->res->headers->header('X-Request-ID'), 'error includes its request ID';
$t->get_ok('/v1/nodes' => {Authorization => 'Bearer wrong'})->status_is(401);
is $service->calls, [], 'authorization fails before any database service call';

$service->response({data => $node});
$t->post_ok('/v1/nodes' => $auth => json => {name => '  node-a ', total => $total})
    ->status_is(201)->header_is(Location => "/v1/nodes/$node_id")->json_is($node);
is $service->calls->[-1], ['register_node', {name => 'node-a', total => $total}], 'node names are canonicalized';

my $page = {items => [$node], next_cursor => $node_id};
$service->response({data => $page});
$t->get_ok("/v1/nodes?after=$node_id&limit=1" => $auth)->status_is(200)->json_is($page);
is $service->calls->[-1], ['list_nodes', {after => $node_id, limit => 1}], 'passes cursor and page size';

$service->response({data => $node});
$t->get_ok("/v1/nodes/$node_id" => $auth)->status_is(200)->json_is($node);
is $service->calls->[-1], ['get_node', $node_id], 'passes the node UUID';

$service->response({data => {%$node, availability => 'disabled'}});
$t->patch_ok("/v1/nodes/$node_id" => $auth => json => {availability => 'disabled'})
    ->status_is(200)->json_is('/availability' => 'disabled');
is $service->calls->[-1], ['set_availability', $node_id, 'disabled'], 'passes the authorized availability amendment';

$service->response({data => $reservation, created => 1});
$t->post_ok('/v1/reservations' => $auth => json => {%$input, id => uc($id), name => ' vm-a '})
    ->status_is(201)->header_is(Location => "/v1/reservations/$id")->json_is($reservation);
is $service->calls->[-1], ['create_reservation', $input], 'uses the canonical immutable UUID and parameters';

$service->response({data => $reservation, created => 0});
$t->post_ok('/v1/reservations' => $auth => json => $input)->status_is(200)->json_is($reservation);
for my $error (qw(reservation_id_conflict reservation_released name_conflict node_disabled insufficient_capacity)) {
    $service->response({error => $error});
    $t->post_ok('/v1/reservations' => $auth => json => $input)->status_is(409)->json_is('/error/code' => $error);
}

my $history = {items => [$reservation], next_cursor => undef};
$service->response({data => $history});
$t->get_ok("/v1/reservations?node_id=$node_id&name=vm-a" => $auth)->status_is(200)->json_is($history);
is $service->calls->[-1], ['list_reservations', {node_id => $node_id, name => 'vm-a', limit => 50}],
    'passes name and node filters and applies the default limit';

$service->response({data => $reservation});
$t->get_ok("/v1/reservations/$id" => $auth)->status_is(200)->json_is($reservation);
is $service->calls->[-1], ['get_reservation', $id], 'reads the durable UUID after a lost response';

$service->response({});
$t->delete_ok("/v1/reservations/$id" => $auth)->status_is(204)->content_is('');
is $service->calls->[-1], ['release_reservation', $id], 'release is by UUID';

$service->response({error => 'not_found'});
$t->get_ok("/v1/reservations/$id" => $auth)->status_is(404)->json_is('/error/code' => 'not_found');
$t->delete_ok("/v1/reservations/$id" => $auth)->status_is(404)->json_is('/error/code' => 'not_found');

my $invocations = @{$service->calls};
$t->get_ok('/v1/nodes?limit=101' => $auth)->status_is(400)->json_is('/error/code' => 'invalid_input');
$t->get_ok('/v1/nodes?limit=1&limit=2' => $auth)->status_is(400);
$t->get_ok('/v1/nodes?node_id=unsupported' => $auth)->status_is(400);
$t->get_ok('/v1/nodes/not-a-uuid' => $auth)->status_is(400);
$t->get_ok('/v1/nodes/bad.uuid' => $auth)->status_is(400)->json_is('/error/code' => 'invalid_input');
$t->post_ok('/v1/nodes' => $auth => json => {name => '   ', total => $total})->status_is(400);
$t->post_ok('/v1/nodes' => $auth => json => {name => "node\0name", total => $total})->status_is(400);
$t->post_ok('/v1/nodes' => $auth => json => {name => 7, total => $total})->status_is(400);
for my $bad (0, '2', 2.5, 2147483648, undef) {
    $t->post_ok('/v1/reservations' => $auth => json => {%$input, resources => {%$requested, vcpu => $bad}})
        ->status_is(400);
}
for my $fraction (qw(7.000000000000001 7.00000000000000000000001 2147483647.0000001)) {
    my $raw = qq({"id":"$id","node_id":"$node_id","name":"vm-a","resources":{"vcpu":$fraction,"memory_mib":1,"disk_mib":1}});
    $t->post_ok('/v1/reservations' => {%$auth, 'Content-Type' => 'application/json'} => $raw)
        ->status_is(400);
}
$t->post_ok('/v1/reservations' => $auth => json => {%$input, state => 'released'})->status_is(400);
$t->patch_ok("/v1/nodes/$node_id" => $auth => json => {availability => 'unknown'})->status_is(400);
is scalar(@{$service->calls}), $invocations, 'invalid requests do not invoke the service';

$service->response({data => $reservation, created => 0});
my $whole = qq({"id":"$id","node_id":"$node_id","name":"vm-a","resources":{"vcpu":2.0,"memory_mib":4096,"disk_mib":2.048e4}});
$t->post_ok('/v1/reservations' => {%$auth, 'Content-Type' => 'application/json'} => $whole)
    ->status_is(200);
is $service->calls->[-1], ['create_reservation', $input], 'exact whole numbers are canonicalized before replay';

for my $error (qw(db_busy db_unavailable write_outcome_unknown)) {
    $service->response({error => $error, driver_detail => 'synthetic sensitive detail'});
    $t->post_ok('/v1/reservations' => $auth => json => $input)->status_is(503)->json_is('/error/code' => $error)
        ->content_unlike(qr/sensitive detail/);
}
like $t->tx->res->json->{error}{message}, qr/UUID before retrying/, 'unknown write response gives reconciliation guidance';

$service->response(sub { die "synthetic sensitive detail\n" });
$t->get_ok('/v1/nodes' => $auth)->status_is(500)->json_is('/error/code' => 'internal_error')
    ->content_unlike(qr/sensitive detail/);

{
    local $ENV{API_TOKEN};
    Test::Mojo->new(ComputeHub->new)->get_ok('/v1/nodes' => $auth)->status_is(503)
        ->json_is('/error/code' => 'auth_unconfigured');
}
Test::Mojo->new(ComputeHub->new)->get_ok('/v1/nodes' => $auth)->status_is(503)
    ->json_is('/error/code' => 'db_unavailable');

{
    # A malformed reply after dispatch can follow a committed write. Exercise
    # the real child boundary so a false success cannot hide reconciliation.
    my $malformed = Local::ResourceService->new(response => {});
    my $client = Test::Mojo->new(ComputeHub->new(mode => 'development', resource_service => $malformed));
    $client->post_ok('/v1/nodes' => $auth => json => {name => 'malformed-reply', total => $total})
        ->status_is(503)->json_is('/error/code' => 'write_outcome_unknown');
    $client->app->database_executor->shutdown_p->wait;
}
{
    local $ENV{MOJO_MODE} = 'development';
    local $ENV{DB_HOST} = 'postgresql-partial.invalid';
    Test::Mojo->new(ComputeHub->new)->get_ok('/v1/nodes' => $auth)->status_is(503)
        ->json_is('/error/code' => 'db_unavailable');
}

done_testing;
