use v5.42;
use Test2::V0;
use Test::Mojo;
use ComputeHub;

{
    package Local::LifecycleService;
    use v5.42;
    use Mojo::Base -base;
    has 'response';
    has calls => sub { [] };
    sub submit ($self, @args) { return $self->_record('submit', @args) }
    sub get_instance ($self, @args) { return $self->_record('get_instance', @args) }
    sub list_instances ($self, @args) { return $self->_record('list_instances', @args) }
    sub get_operation ($self, @args) { return $self->_record('get_operation', @args) }
    sub _record ($self, @args) { push @{$self->calls}, \@args; return $self->response }
}

local %ENV = (MOJO_MODE => 'test', API_TOKEN => 'synthetic-lifecycle-token');
my $store = Local::LifecycleService->new;
my $t = Test::Mojo->new(ComputeHub->new(lifecycle_service => $store));
my $auth = {Authorization => "Bearer $ENV{API_TOKEN}"};
my $headers = {%$auth, 'Idempotency-Key' => 'key-one'};
my $node = '8179dcd4-ea83-4c27-b7f5-bdedf9dca02e';
my $id = '5a144133-075c-47df-8527-f567952b20f7';
my $op = '5f1aa442-a99c-41bf-939e-fcd00a099508';
my $create = {node_id => $node, name => 'vm', resources => {vcpu => 1, memory_mib => 512, disk_mib => 1024}};
my $accepted = {instance_id => $id, operation_id => $op};

$t->get_ok("/v1/operations/$op")->status_is(401);
$t->post_ok('/v1/instances' => $auth => json => $create)->status_is(400)->json_is('/error/code' => 'invalid_input');
$t->post_ok('/v1/instances' => $headers => json => {%$create, name => '   '})->status_is(400);
is $store->calls, [], 'auth and malformed requests do not reach the service';
$store->response({data => $accepted});
$t->post_ok('/v1/instances' => $headers => json => $create)->status_is(202)
    ->header_is(Location => "/v1/operations/$op")->json_is($accepted);
my $call = $store->calls->[-1];
is [@$call[0 .. 4]], ['submit', 'provision', 'key-one', undef, $create], 'accept passes a canonical request';
ok length($call->[5]), 'accept passes request correlation';
$t->post_ok("/v1/instances/$id/actions" => $headers => json => {action => 'start'})->status_is(202)
    ->json_is('/operation_id' => $op);
is [@{$store->calls->[-1]}[0 .. 4]], ['submit', 'start', 'key-one', $id, {}], 'action uses the requested instance';
$t->delete_ok("/v1/instances/$id" => $headers)->status_is(202)->header_is(Location => "/v1/operations/$op");
is [@{$store->calls->[-1]}[0 .. 4]], ['submit', 'delete', 'key-one', $id, {}], 'deletion is a lifecycle operation';
$t->post_ok("/v1/instances/$id/actions" => $headers => json => {action => 'delete'})->status_is(400);
$store->response({error => 'idempotency_conflict'});
$t->delete_ok("/v1/instances/$id" => $headers)->status_is(409)->json_is('/error/code' => 'idempotency_conflict');
$store->response({error => 'write_outcome_unknown'});
$t->delete_ok("/v1/instances/$id" => $headers)->status_is(503)->content_like(qr/original Idempotency-Key/);

$store->response({data => {id => $op, instance_id => $id, status => 'pending', attempts => 0}});
$t->get_ok("/v1/operations/$op" => $auth)->status_is(200)->json_is('/status' => 'pending');
$store->response({data => {id => $id, state => 'provisioning'}});
$t->get_ok("/v1/instances/$id" => $auth)->status_is(200)->json_is('/state' => 'provisioning');
$store->response({data => {items => [], next_cursor => undef}});
$t->get_ok('/v1/instances?limit=3' => $auth)->status_is(200)->json_is('/items' => []);
is $store->calls->[-1], ['list_instances', {limit => 3}], 'list accepts shared pagination';
$t->get_ok('/v1/instances/not-a-uuid' => $auth)->status_is(400);
done_testing;
