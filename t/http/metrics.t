use v5.42;
use Test2::V0;
use Test::Mojo;
use ComputeHub;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use Mojo::Promise;
use Mojo::Util qw(steady_time);

{
    package Local::MetricsWork;
    use v5.42;
    use Mojo::Base -base;
    has 'snapshot';
    has calls => 0;
    sub metrics_p ($self, $started) {
        $self->calls($self->calls + 1);
        return Mojo::Promise->reject('private connection detail') unless $self->snapshot;
        return Mojo::Promise->resolve($self->snapshot);
    }
}

{
    package Local::TrackedMetricsPg;
    use v5.42;
    use Mojo::Base 'Mojo::Pg';
    has 'pid_marker';
    sub db ($self) {
        # The diagnostic closes inherited descriptors. Open this synthetic
        # marker in the child itself before issuing the libpq call.
        open my $marker, '>', $self->pid_marker or die "Cannot write observation marker\n";
        say {$marker} $$;
        close $marker;
        return $self->SUPER::db;
    }
}

local %ENV = (API_TOKEN => 'test-operator-token');
my $work = Local::MetricsWork->new;
my $test = Test::Mojo->new(ComputeHub->new(mode => 'test', lifecycle_work => $work));
my $auth = {Authorization => 'Bearer test-operator-token'};

$test->get_ok('/metrics')->status_is(401)->header_is('WWW-Authenticate' => 'Bearer');
is $work->calls, 0, 'authorization is checked before any diagnostics work';
$test->get_ok('/metrics', {Authorization => 'Bearer wrong'})->status_is(401);
is $work->calls, 0, 'a wrong token cannot dispatch work';

$work->snapshot({
    pending_deliveries => 4, blocked_deliveries => 2, oldest_due_seconds => 17, expired_worker_leases => 3,
    workers => {state => 'available', registered => 3, recent_heartbeats => 2, stale_heartbeats => 1},
    operations => [{action => 'start', status => 'failed', code => 'provider_rejected', count => 6}],
    jobs => [{state => 'finished', count => 5}],
    blocked_operations => ['an-operation-id-must-not-be-exposed'],
});
$test->get_ok('/metrics', $auth)->status_is(200)
    ->header_is('Content-Type' => 'text/plain; version=0.0.4; charset=utf-8')
    ->content_like(qr/^# TYPE computehub_lifecycle_pending_deliveries gauge$/m)
    ->content_like(qr/^computehub_lifecycle_pending_deliveries 4$/m)
    ->content_like(qr/^computehub_lifecycle_blocked_deliveries 2$/m)
    ->content_like(qr/^computehub_lifecycle_oldest_due_seconds 17$/m)
    ->content_like(qr/^computehub_lifecycle_expired_worker_leases 3$/m)
    ->content_like(qr/^computehub_lifecycle_worker_registrations\{state="recent"\} 2$/m)
    ->content_like(qr/^computehub_lifecycle_worker_registrations\{state="stale"\} 1$/m)
    ->content_like(qr/^computehub_lifecycle_worker_state\{state="available"\} 1$/m)
    ->content_like(qr/^computehub_lifecycle_operations\{action="start",status="failed",code="provider_rejected"\} 6$/m)
    ->content_like(qr/^computehub_lifecycle_queue_jobs\{state="finished"\} 5$/m)
    ->content_unlike(qr/an-operation-id-must-not-be-exposed/);

for my $state (qw(uninitialized absent unavailable)) {
    $work->snapshot->{workers} = $state eq 'uninitialized' ? undef
        : {state => $state, registered => 0, recent_heartbeats => 0, stale_heartbeats => 0};
    $test->get_ok('/metrics', $auth)->status_is(200)
        ->content_like(qr/^computehub_lifecycle_worker_state\{state="$state"\} 1$/m);
}

$work->snapshot(undef);
$test->get_ok('/metrics', $auth)->status_is(503)
    ->content_like(qr/^computehub_metrics_snapshot_available 0$/m)
    ->content_like(qr/^computehub_lifecycle_worker_state\{state="unknown"\} 1$/m)
    ->content_unlike(qr/private connection detail|expired_worker_leases/);

for my $fault (qw(refusal stall)) {
    subtest "libpq loopback $fault" => sub {
        my $listener = IO::Socket::INET->new(LocalAddr => '127.0.0.1', Listen => 1, Proto => 'tcp')
            or die "Cannot open loopback listener: $!\n";
        my $port = $listener->sockport;
        close $listener if $fault eq 'refusal';
        my $directory = tempdir(CLEANUP => 1);
        my $marker = "$directory/child";
        # Keep libpq's own connect timeout beyond the scrape deadline. The stall fixture
        # leaves the TCP listener open without answering the PostgreSQL startup packet.
        my $pg = Local::TrackedMetricsPg->new->pid_marker($marker)
            ->dsn("dbi:Pg:host=127.0.0.1;port=$port;dbname=metrics_fixture;sslmode=disable;gssencmode=disable;connect_timeout=8")
            ->username('metrics_fixture')->password('synthetic-loopback-password');
        my $app = ComputeHub->new(mode => 'test', database => ComputeHub::Database->new(pg => $pg));
        my $client = Test::Mojo->new($app);
        $client->ua->request_timeout(5);
        my $start = steady_time;
        $client->get_ok('/metrics', $auth)->status_is(503)
            ->content_like(qr/^computehub_lifecycle_worker_state\{state="unknown"\} 1$/m)
            ->content_unlike(qr/metrics_fixture|127\.0\.0\.1|synthetic-loopback-password/);
        my $elapsed = steady_time - $start;
        note sprintf '%s returned in %.3f seconds', $fault, $elapsed;
        cmp_ok $elapsed, '<', $fault eq 'stall' ? 3 : 1, 'response fits the loopback time budget';
        cmp_ok $elapsed, '>=', 2.85, 'the deadline interrupted a stalled connection' if $fault eq 'stall';

        open my $reader, '<', $marker or die "Diagnostic did not write its observation marker\n";
        my $pid = <$reader> // '';
        chomp $pid;
        like $pid, qr/\A[1-9][0-9]*\z/, 'the HTTP request opened a real libpq connection in a child';
        if ($pid =~ /\A[1-9][0-9]*\z/) {
            my $cleanup_deadline = steady_time + 0.5;
            Mojo::Promise->timer(0.01)->wait while kill(0, $pid) && steady_time < $cleanup_deadline;
            ok !kill(0, $pid), 'the diagnostic child was reaped';
        }
    };
}

done_testing;
