use v5.42;
use Mojo::JSON qw(from_json);
use Mojo::Promise;
use Test::Mojo;
use Test2::V0;
use ComputeHub;

{
    package Local::HealthProbe;
    use v5.42;
    use Mojo::Base -base;
    has calls => 0;
    has 'response';
    sub ready_p ($self) {
        $self->calls($self->calls + 1);
        return $self->response->();
    }
}

local %ENV = (MOJO_MODE => 'development');
my $probe = Local::HealthProbe->new(response => sub { Mojo::Promise->resolve(1) });
my $app = ComputeHub->new(database => $probe);
my $log = $app->log->capture;
my $t = Test::Mojo->new($app);

$t->get_ok('/health/live')->status_is(200)->json_is({status => 'ok'});
is $probe->calls, 0, 'liveness does not call the database probe';

$t->get_ok('/health/ready')->status_is(200)->json_is({status => 'ok'});
my $request_id = $t->tx->res->headers->header('X-Request-ID');
like $request_id, qr/\A[\w-]+\z/, 'readiness publishes a request ID';
is $probe->calls, 1, 'readiness calls the probe';

subtest 'liveness responds while readiness is pending' => sub {
    my $probe_entered = Mojo::Promise->new;
    my $probe_result = Mojo::Promise->new;
    my $pending_probe = Local::HealthProbe->new(response => sub {
        $probe_entered->resolve;
        return $probe_result;
    });
    my $pending_app = ComputeHub->new(database => $pending_probe);
    my $pending_log = $pending_app->log->capture;
    my $pending = Test::Mojo->new($pending_app);
    $pending->ua->request_timeout(5);

    my ($readiness_tx, $readiness_error);
    my $readiness = $pending->ua->get_p('/health/ready')->then(
        sub ($tx) { $readiness_tx = $tx },
        sub ($error) { $readiness_error = $error },
    );

    # The probe signals entry. The UA timeout also settles the readiness race
    # if the handler never gets there, so a regression cannot hang the test.
    Mojo::Promise->race($probe_entered, $readiness)->wait;
    ok $pending_probe->calls == 1, 'readiness has entered the blocked probe';
    $pending->get_ok('/health/live')->status_is(200)->json_is({status => 'ok'});
    ok !defined($readiness_tx) && !defined($readiness_error), 'readiness is still pending after liveness';

    $probe_result->resolve(1);
    $readiness->wait;
    if ($readiness_tx) {
        $pending->tx($readiness_tx)->status_is(200)->json_is({status => 'ok'});
    }
    else {
        fail 'readiness responds after the probe is released';
    }
};

my $sensitive = 'synthetic-secret-for-health-test';
$probe->response(sub { Mojo::Promise->reject("Database connection failed: $sensitive") });
$t->get_ok('/health/ready')->status_is(503)->json_is({status => 'unavailable'});
unlike $t->tx->res->body, qr/\Q$sensitive\E/, 'a failed probe never exposes database details';

$probe->response(sub { die "Probe failed before returning a promise: $sensitive\n" });
$t->get_ok('/health/ready')->status_is(503)->json_is({status => 'unavailable'});

$app->get('/broken')->to(cb => sub { die "$sensitive\n" });
$t->get_ok('/broken')->status_is(500)->json_is({error => 'internal_error'});
$t->get_ok('/missing')->status_is(404)->json_is({error => 'not_found'});
unlike "$log", qr/\Q$sensitive\E/, 'application logs omit low-level errors';

my @events = map { from_json($_) } @$log;
ok scalar grep({ $_->{event} eq 'health.ready' && $_->{request_id} eq $request_id
    && $_->{status} eq 'ok' } @events), 'readiness logs structured correlation and outcome';

my $unconfigured = Test::Mojo->new(ComputeHub->new);
$unconfigured->get_ok('/health/live')->status_is(200)->json_is({status => 'ok'});
$unconfigured->get_ok('/health/ready')->status_is(503)->json_is({status => 'unavailable'});

{
    local $ENV{DB_HOST} = 'postgresql-partial.invalid';
    my $partial = Test::Mojo->new(ComputeHub->new);
    $partial->get_ok('/health/live')->status_is(200)->json_is({status => 'ok'});
    $partial->get_ok('/health/ready')->status_is(503)->json_is({status => 'unavailable'});
}

done_testing;
