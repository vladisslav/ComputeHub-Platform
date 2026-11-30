use v5.42;
use lib 't/lib';

use ComputeHub::Test::Postgres;
use ComputeHub::Test::PostgresLoad;
use ComputeHub::Test::ProcessGroup;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use List::Util qw(max);
use Mojo::JSON qw(encode_json);
use Mojo::Util qw(steady_time);
use Test2::V0;

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
plan skip_all => 'Set COMPUTEHUB_RUN_LOAD_TESTS=1 for the Hypnotoad reload drill'
    unless ($ENV{COMPUTEHUB_RUN_LOAD_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);
my $token = 'synthetic-hypnotoad-reload-token';

sub fixture_script ($directory) {
    my $path = "$directory/hypnotoad-fixture.pl";
    open my $script, '>', $path or die "Cannot write reload fixture\n";
    print {$script} <<'APP';
use v5.42;
use lib 'lib', 't/lib';
use ComputeHub;
use ComputeHub::Test::PostgresLoad;
use Mojo::Server::Hypnotoad;

{
    package Local::Hypnotoad::Overlap;
    use Mojo::Base 'Mojo::Server::Hypnotoad';
    no warnings 'redefine';

    sub configure ($self, $name) {
        $self->SUPER::configure($name);
        $self->prefork->on(spawn => sub ($server, $pid) {
            ComputeHub::Test::PostgresLoad::append_record("$ENV{FIXTURE_DIR}/workers.jsonl", {
                generation => 0 + $ENV{HYPNOTOAD_REV}, pid => $pid,
            });
        });
    }

    sub _manage ($self) {
        # Pause the replacement manager before it signals the old manager.
        # Both real Prefork generations keep serving until the controller
        # completes its sample and kills the verified test process group.
        return if $ENV{HYPNOTOAD_PID} && $ENV{HYPNOTOAD_PID} ne $$;
        return $self->SUPER::_manage;
    }
}

unless (caller) {
    Local::Hypnotoad::Overlap->new->run(__FILE__);
    exit 0;
}

my $settings = ComputeHub::Config::load_database(\%ENV, 'production');
$settings->{hostaddr} = $ENV{FIXTURE_DB_HOSTADDR};
my $pg = ComputeHub::Test::PostgresLoad::tagged_pg($settings, $ENV{FIXTURE_SCHEMA}, "reload-$ENV{HYPNOTOAD_REV}");
my $app = ComputeHub->new(mode => 'production', database => ComputeHub::Database->new(pg => $pg));
open my $log, '>>', "$ENV{FIXTURE_DIR}/http.jsonl" or die "Cannot open reload fixture log\n";
$log->autoflush(1);
$app->log->handle($log);
$app->config(hypnotoad => {
    listen => ["http://127.0.0.1:$ENV{FIXTURE_PORT}"], pid_file => "$ENV{FIXTURE_DIR}/hypnotoad.pid",
    workers => 2, spare => 0, heartbeat_interval => 1, upgrade_timeout => 45,
});
no warnings 'void';  # The loader evaluates the final expression with do FILE.
$app;
APP
    close $script or die "Cannot close reload fixture\n";
    return $path;
}

sub rows ($db, $schema) {
    return $db->query(<<'SQL', "$schema-reload-", "$schema-reload-2", "$schema-reload-3")->hash;
SELECT count(*)::int AS aggregate,
       count(*) FILTER (WHERE starts_with(application_name, ?))::int AS workload,
       count(*) FILTER (WHERE application_name = ?)::int AS old_generation,
       count(*) FILTER (WHERE application_name = ?)::int AS new_generation
FROM pg_catalog.pg_stat_activity
WHERE usename = current_user AND backend_type = 'client backend'
SQL
}

ComputeHub::Test::ProcessGroup::verify_available();
ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $db = ComputeHub::Test::Postgres::pg_for($settings, $schema)->db;
    my $setup = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    $setup->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    undef $setup;
    my $directory = tempdir(CLEANUP => 1);
    my $script = fixture_script($directory);
    my $socket = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp')
        or die "Cannot reserve reload fixture port\n";
    my $port = $socket->sockport;
    close $socket;
    my $request = {route => 'nodes.list', method => 'GET', path => '/v1/nodes', expected => 200, target => 2};
    my @client_samples;
    my $probe = sub {
        my $phase = ComputeHub::Test::PostgresLoad::http_phase($port, $token, [$request, $request], 0.2, 2);
        push @client_samples, @{$phase->{rows}};
    };
    ComputeHub::Test::ProcessGroup::with_group(sub ($channel) {
        local %ENV = (API_TOKEN => $token, MOJO_MODE => 'production', HYPNOTOAD_FOREGROUND => 1,
            MOJO_SECRET => 'synthetic-computehub-reload-fixture-key', FIXTURE_SCHEMA => $schema,
            FIXTURE_PORT => $port, FIXTURE_DIR => $directory);
        $ENV{FIXTURE_DB_HOSTADDR} = $settings->{hostaddr} if defined $settings->{hostaddr};
        my %map = (HOST => 'host', PORT => 'port', NAME => 'name', USER => 'username',
            PASSWORD => 'password', SSLMODE => 'sslmode', SSLROOTCERT => 'sslrootcert');
        for my $key (keys %map) {
            $ENV{"DB_$key"} = $settings->{$map{$key}} if defined $settings->{$map{$key}};
        }
        exec $^X, $script or die "Cannot start Hypnotoad reload fixture\n";
    }, sub ($http) {
        my $warm = ComputeHub::Test::PostgresLoad::await_condition('old Hypnotoad generation', 15, sub {
            $probe->();
            my $sample = rows($db, $schema);
            return $sample->{old_generation} ? $sample : undef;
        });
        is $warm->{new_generation}, 0, 'the replacement generation has not started';
        my @owned = $http->_verified_members;
        die "Reload fixture is missing its prefork workers\n" unless @owned >= 3;
        kill 'USR2', $http->pid or die "Cannot request hot reload of the verified fixture\n";

        my @samples;
        my $started = steady_time;
        my $overlap = ComputeHub::Test::PostgresLoad::await_condition('overlapping Hypnotoad generations', 25, sub {
            $probe->();
            my $sample = rows($db, $schema);
            push @samples, $sample;
            return $sample if $sample->{old_generation} && $sample->{new_generation};
            sleep 1;
            return undef;
        });
        my %overlapping = map { ($_ => 1) } $http->_verified_members;
        my %generations;
        for my $entry (@{ComputeHub::Test::PostgresLoad::records("$directory/workers.jsonl")}) {
            push @{$generations{$entry->{generation}}}, $entry->{pid} if $overlapping{$entry->{pid}};
        }
        is [map { scalar @{$generations{$_} // []} } (2, 3)], [2, 2],
            'both two-worker generations belong to the verified process group';
        my $aggregate = max(map { $_->{aggregate} } @samples);
        my $workload = max(map { $_->{workload} } @samples);
        note encode_json({phase => 'hypnotoad_reload', duration_seconds => steady_time() - $started,
            samples => scalar(@samples), minimum_delay_between_samples_seconds => 1, pre_reload => $warm,
            overlap => $overlap, workload_peak => $workload, aggregate_peak => $aggregate});
        ok $workload <= ComputeHub::Test::PostgresLoad::WORKLOAD_SESSION_BUDGET,
            'reload workload stays within the session budget';
        ok $aggregate <= ComputeHub::Test::PostgresLoad::AGGREGATE_SESSION_BUDGET,
            'same-role aggregate stays within the session budget';
        my $events = ComputeHub::Test::PostgresLoad::records("$directory/http.jsonl");
        my @http = grep { ($_->{event} // '') eq 'http.completed' } @$events;
        my %serving = map { ($_->{pid} => 1) } @http;
        ok scalar(grep { $serving{$_} } @{$generations{$_} // []}), "generation $_ served a measured HTTP request"
            for (2, 3);
        note encode_json({phase => 'hypnotoad_reload_http', worker_pids => [sort { $a <=> $b } keys %serving],
            client => ComputeHub::Test::PostgresLoad::summarizes(\@client_samples),
            server_seconds => ComputeHub::Test::PostgresLoad::distribution([map { $_->{duration_seconds} } @http])});
    });
});

done_testing;
