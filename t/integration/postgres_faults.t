use v5.42;
use lib 't/lib';

use ComputeHub;
use ComputeHub::Command::lifecycle_dispatch;
use ComputeHub::Command::lifecycle_worker;
use ComputeHub::Lifecycle::Queue;
use ComputeHub::Test::Postgres;
use ComputeHub::Test::PostgresLoad;
use ComputeHub::Test::ProcessGroup;
use ComputeHub::Test::TCPRelay;
use IO::Socket::INET;
use List::Util qw(max);
use Mojo::File qw(tempdir);
use Mojo::IOLoop;
use Mojo::JSON qw(encode_json);
use Mojo::Promise;
use Mojo::Server::Prefork;
use Mojo::UserAgent;
use Mojo::Util qw(steady_time);
use POSIX qw(ceil);
use Test2::V0;

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
plan skip_all => 'Set COMPUTEHUB_RUN_PG_FAULT_TESTS=1 for the isolated loopback fault drill'
    unless ($ENV{COMPUTEHUB_RUN_PG_FAULT_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

use constant CLIENT_TIMEOUT => 5;
use constant TOKEN => 'synthetic-postgres-fault-fixture-token';
use constant WORKER_HEADER => 'X-ComputeHub-Test-Worker';

sub routed_pg ($settings, $schema, $relay, $label = 'fault') {
    # Connect to loopback while libpq and SNI continue to use the original certificate hostname.
    return ComputeHub::Test::PostgresLoad::tagged_pg({%$settings, port => $relay->port, hostaddr => '127.0.0.1'},
        $schema, $label);
}

sub http_worker ($database, $port, $marker, $directory, $inline = 0) {
    # Test mode runs the same service transaction in the HTTP worker, reproducing
    # the pre-executor boundary with the explicitly injected, guarded pool.
    my $app = ComputeHub->new(mode => $inline ? 'test' : 'production', database => $database);
    $app->hook(before_dispatch => sub ($c) { $c->res->headers->header(WORKER_HEADER, "$marker-$$") });
    $app->log->level('fatal');
    Mojo::Server::Prefork->new(app => $app, workers => 2, spare => 0, keep_alive_timeout => 30,
        listen => ["http://127.0.0.1:$port"], pid_file => $directory->child('fault-fixture.pid')->to_string)->run;
}

sub client () {
    return Mojo::UserAgent->new(max_connections => 1, request_timeout => CLIENT_TIMEOUT,
        connect_timeout => CLIENT_TIMEOUT, inactivity_timeout => 0);
}

sub attempt ($ua, $base, $path, $marker, $provision = undef) {
    my $start = steady_time;
    my $headers = {Authorization => 'Bearer ' . TOKEN};
    my $request = $provision
        ? $ua->post_p("$base$path" => {%$headers, 'Idempotency-Key' => 'fault-write-fixture'} => json => $provision)
        : $ua->get_p("$base$path" => $headers);
    return $request->then(sub ($tx) {
        my $elapsed = steady_time - $start;
        my $status = $tx->res->code;
        my $identity = $tx->res->headers->header(WORKER_HEADER) // '';
        my ($pid) = $identity =~ /\A\Q$marker\E-([1-9][0-9]*)\z/;
        die "HTTP request reached a different application\n" unless defined $pid && defined $status;
        my $request_id = $tx->res->headers->header('X-Request-ID') // '';
        my %result = (status => $status, elapsed => $elapsed, worker => 0 + $pid,
            request_id => ($request_id =~ /\A[\w-]{1,64}\z/ ? $request_id : undef));
        if ($path eq '/health/ready') {
            my $body = $tx->res->json;
            $result{readiness} = {status => $body->{status}} if ref($body) eq 'HASH' && keys(%$body) == 1
                && ($body->{status} // '') =~ /\A(?:ok|unavailable)\z/;
        }
        if ($provision) {
            my $body = $tx->res->json;
            if (ref($body) eq 'HASH') {
                my $uuid = qr/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/;
                for my $key (qw(instance_id operation_id)) {
                    $result{$key} = $body->{$key} if ($body->{$key} // '') =~ $uuid;
                }
                if (ref($body->{error}) eq 'HASH' && ($body->{error}{code} // '') eq 'write_outcome_unknown') {
                    $result{error_code} = 'write_outcome_unknown';
                }
            }
        }
        return \%result;
    }, sub ($error) {
        return {transport => ($error =~ /timeout/i ? 'timeout' : 'other'), elapsed => steady_time - $start};
    });
}

sub await ($promise) {
    my (@result, $failed);
    $promise->then(sub (@value) { @result = @value }, sub (@error) { $failed = 1 })->wait;
    die "Fault fixture asynchronous check failed\n" if $failed;
    return @result;
}

sub wait_for_fault ($relay, $counter, $expected, $seconds) {
    my $signal = Mojo::Promise->new;
    my $end = steady_time + $seconds;
    my $check;
    $check = Mojo::IOLoop->recurring(0.05 => sub {
        my $observed = eval { $relay->status->{$counter} // 0 };
        return if defined $observed && $observed < $expected && steady_time < $end;
        Mojo::IOLoop->remove($check);
        defined $observed ? $signal->resolve($observed) : $signal->reject('relay unavailable');
    });
    my ($observed) = await($signal);
    return $observed;
}

sub wait_for_database ($observation, $name = 'database observation', $deadline = steady_time + 30) {
    while (steady_time < $deadline) {
        my $result = $observation->();
        return $result if $result;
        await(Mojo::Promise->new->timer(0.5));
    }
    die "Fault fixture timed out waiting for $name\n";
}

sub pinned_workers ($base, $marker, $per_worker = 1) {
    my %workers;
    for (1 .. 10) {
        my @probes = map { client() } 1 .. 4;
        my @health = await(Mojo::Promise->all(map { attempt($_, $base, '/health/live', $marker) } @probes));
        for my $index (0 .. $#health) {
            my $result = $health[$index][0];
            next unless ($result->{status} // 0) == 200;
            my $clients = $workers{$result->{worker}} //= [];
            push @$clients, $probes[$index] if @$clients < $per_worker;
        }
        return \%workers if keys(%workers) == 2 && !(grep { @$_ < $per_worker } values %workers);
        die "Unexpected number of HTTP workers\n" if keys(%workers) > 2;
        await(Mojo::Promise->new->timer(0.2));
    }
    die "Could not pin a client connection to each of the two HTTP workers\n";
}

sub samples ($fault, $phase, $path, $results) {
    my @elapsed = sort { $a <=> $b } map { 0 + sprintf '%.3f', $_->{elapsed} * 1000 }
        grep { defined $_->{status} } @$results;
    my $timeouts = grep { ($_->{transport} // '') eq 'timeout' } @$results;
    my $other = grep { ($_->{transport} // '') eq 'other' } @$results;
    my $within = grep { ($_->{status} // 0) == 200 && $_->{elapsed} <= 0.5 } @$results;
    my %percentiles;
    for my $percentile (50, 95, 99) {
        $percentiles{"p${percentile}_ms"} = $elapsed[ceil(@elapsed * $percentile / 100) - 1] if @elapsed;
    }
    note encode_json({fault => $fault, phase => $phase, request => $path, attempts => scalar(@$results),
        completed => scalar(@elapsed), timeouts => $timeouts, other_transport_failures => $other,
        max_client_elapsed_ms => 0 + sprintf('%.3f', 1000 * (sort { $b <=> $a } map { $_->{elapsed} } @$results)[0]),
        max_completed_ms => $elapsed[-1], timeout_lower_bound_ms => ($timeouts ? CLIENT_TIMEOUT * 1000 : undef),
        p99_descriptive => @elapsed < 100 ? 1 : 0, %percentiles,
        timely_200 => $within, requests => [map { my %entry = %$_; delete $entry{readiness}; \%entry } @$results]});
    return $within;
}

sub probe_batch ($base, $path, $marker, $count = 1) {
    my @clients = map { client() } 1 .. $count;
    my @results = await(Mojo::Promise->all(map { attempt($_, $base, $path, $marker) } @clients));
    return [map { $_->[0] } @results];
}

sub sample_fault_sessions ($file, $phase, $run) {
    my $start = steady_time;
    my $ok = eval { $run->(); 1 };
    my $failure = $@;
    my $end = steady_time;
    my @samples = grep { $_->{at} >= $start && $_->{at} <= $end }
        @{ComputeHub::Test::PostgresLoad::records($file)};
    note encode_json({phase => $phase, session_samples => scalar @samples,
        sample_delay_seconds => ComputeHub::Test::PostgresLoad::SAMPLE_DELAY,
        workload_peak => max(map { $_->{workload} } @samples),
        aggregate_peak => max(map { $_->{aggregate} } @samples)});
    ok @samples, 'recorded same-role sessions during the fault phase' if $ok;
    die $failure unless $ok;
}

sub established_baseline ($database, $relay) {
    my $socket = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp')
        or die "Cannot reserve baseline HTTP fixture port\n";
    my $port = $socket->sockport;
    close $socket;
    my $base = "http://127.0.0.1:$port";
    my $marker = join '-', 'baseline', $$, int(steady_time * 1_000_000);
    my $directory = tempdir;
    ComputeHub::Test::ProcessGroup::with_group(
        sub ($channel) { http_worker($database, $port, $marker, $directory, 1) },
        sub ($server) {
            my $pinned = pinned_workers($base, $marker);
            my @pids = sort { $a <=> $b } keys %$pinned;
            my %members = map { ($_ => 1) } $server->_verified_members;
            die "Baseline workers are outside the test group\n" if grep { !$members{$_} || $_ == $server->pid } @pids;
            my @warm = await(Mojo::Promise->all(map { attempt($pinned->{$_}[0], $base, '/v1/nodes', $marker) } @pids));
            is [map { [$_->[0]{status}, $_->[0]{worker}] } @warm], [map { [200, 0 + $_] } @pids],
                'each inline HTTP worker holds an established database connection';
            $relay->mode('read_stall');
            my $ok = eval {
                my @loads = map { attempt($pinned->{$_}[0], $base, '/v1/nodes', $marker) } @pids;
                die "Baseline did not stall both HTTP workers\n" unless wait_for_fault($relay, 'established_active', 2, 4) == 2;
                my $probes = probe_batch($base, '/health/live', $marker, 5);
                is samples('read_stall', 'inline_baseline_both_workers_blocked', 'liveness', $probes), 0,
                    'synchronous baseline misses the liveness target with both workers blocked';
                is scalar(grep { ($_->{transport} // '') eq 'timeout' } @$probes), 5,
                    'the baseline holds the fault through all client deadlines';
                my @results = await(Mojo::Promise->all(@loads));
                samples('read_stall', 'inline_baseline_both_workers_blocked', 'list_nodes', [map { $_->[0] } @results]);
                1;
            };
            my $failure = $@;
            $relay->mode('forward');
            die $failure unless $ok;
        });
}

sub verify_replay ($relay, $ua, $base, $marker, $provision, $direct) {
    my ($warm) = await(attempt($ua, $base, '/v1/nodes', $marker));
    is $warm->{status}, 200, 'the uncertain-write fixture starts on an established database connection';
    $relay->mode('read_stall');
    my $write = attempt($ua, $base, '/v1/instances', $marker, $provision);
    ok wait_for_fault($relay, 'established_active', 1, 4) >= 1, 'the relay holds the response on the established link';
    my ($unknown) = await($write);
    samples('read_stall', 'uncertain_write', 'provision', [$unknown]);
    is [$unknown->{status}, $unknown->{error_code}], [503, 'write_outcome_unknown'],
        'an interrupted submitted write has an explicitly uncertain response';

    $relay->mode('forward');
    my ($accepted) = await(attempt($ua, $base, '/v1/instances', $marker, $provision));
    my ($replay) = await(attempt($ua, $base, '/v1/instances', $marker, $provision));
    samples('read_stall', 'same_key_after_recovery', 'provision', [$accepted, $replay]);
    is [$accepted->{status}, $replay->{status}], [202, 202], 'the recovered request and exact replay are both accepted';
    ok defined $accepted->{instance_id} && defined $accepted->{operation_id}, 'reconciliation returns durable identifiers';
    is [@$replay{qw(instance_id operation_id)}], [@$accepted{qw(instance_id operation_id)}],
        'the original key recovers the same instance and operation';
    my $count = $direct->db->query(<<'SQL', $provision->{node_id}, $provision->{name})->array->[0];
SELECT count(*) FROM lifecycle_operations o JOIN instances i ON i.id = o.instance_id WHERE i.node_id = ? AND i.name = ?
SQL
    is $count, 1, 'there is exactly one durable acceptance';
}

sub exercise ($mode, $database, $relay, $provision, $direct, $per_worker = 1) {
    my $socket = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp')
        or die "Cannot reserve HTTP fixture port\n";
    my $port = $socket->sockport;
    close $socket;
    my $base = "http://127.0.0.1:$port";
    my $marker = join '-', $$, int(steady_time * 1_000_000);
    my $directory = tempdir;

    ComputeHub::Test::ProcessGroup::with_group(sub ($channel) { http_worker($database, $port, $marker, $directory) },
        sub ($server) {
            my $pinned = pinned_workers($base, $marker, $per_worker);
            my @pids = sort { $a <=> $b } keys %$pinned;
            my @clients = map { $pinned->{$_}->@* } @pids;
            my @expected_workers = map { (0 + $_) x $per_worker } @pids;
            my %members = map { ($_ => 1) } $server->_verified_members;
            die "HTTP worker is outside its test-owned process group\n" if grep { !$members{$_} || $_ == $server->pid } @pids;
            note encode_json({fault => $mode, worker_pids => \@pids});
            if ($mode eq 'read_stall' || $mode eq 'reset_reply') {
                my @warm = await(Mojo::Promise->all(map { attempt($_, $base, '/v1/nodes', $marker) } @clients));
                is [map { [$_->[0]{status}, $_->[0]{worker}] } @warm], [map { [200, $_] } @expected_workers],
                    'pinned HTTP clients warm a PostgreSQL connection for every targeted executor';
            }
            $relay->mode($mode);

            my $idle = probe_batch($base, '/health/live', $marker, 5);
            is samples($mode, 'idle', 'liveness', $idle), 5, 'every idle liveness probe returns 200 within 500 ms';
            my $readiness = probe_batch($base, '/health/ready', $marker);
            samples($mode, 'idle', 'readiness', $readiness);
            unless ($mode eq 'reset_reply') {
                my $ready = $readiness->[0];
                is [$ready->{status}, $ready->{readiness}], [503, {status => 'unavailable'}], 'readiness fails with a sanitized 503';
                ok $ready->{elapsed} <= 4, 'idle readiness returns within four seconds';
            }

            my $load_start = steady_time;
            my @load = map { attempt($_, $base, '/v1/nodes', $marker) } @clients;
            my $counter = {tls_stall => 'tls_active', read_stall => 'established_active', reset_reply => 'resets'}->{$mode};
            my $requested = scalar @clients;
            my $affected = $counter ? wait_for_fault($relay, $counter, $requested, 4) : 0;
            my $phase = $affected >= $requested && $mode =~ /\A(?:tls_stall|read_stall)\z/
                ? "${requested}_database_calls_stalled" : 'concurrent_resources';
            note encode_json({fault => $mode, phase => $phase, affected_links => $affected});
            ok $affected >= $requested, 'the relay observed every targeted faulted connection' if $counter;

            my $readiness_client = client();
            my $combined_ready = attempt($readiness_client, $base, '/health/ready', $marker);
            my $combined_live = probe_batch($base, '/health/live', $marker, 5);
            is samples($mode, $phase, 'liveness', $combined_live), 5,
                'every liveness probe with concurrent resources returns 200 within 500 ms';
            samples($mode, $phase, 'readiness', [await($combined_ready)]);
            my @resources = await(Mojo::Promise->all(@load));
            for my $index (0 .. $#expected_workers) {
                my $result = $resources[$index][0];
                is $result->{worker}, $expected_workers[$index], 'completed resource response confirms the pinned HTTP worker'
                    if defined $result->{status};
            }
            samples($mode, $phase, 'list_nodes', [map { $_->[0] } @resources]);
            if ($mode eq 'read_stall') {
                my $hold = $load_start + CLIENT_TIMEOUT + 0.2 - steady_time;
                await(Mojo::Promise->new->timer($hold)) if $hold > 0;
            }

            $relay->mode('forward');
            my $healthy;
            for (1 .. 3) {
                $healthy = probe_batch($base, '/health/ready', $marker)->[0];
                last if ($healthy->{status} // 0) == 200;
                await(Mojo::Promise->new->timer(0.2));
            }
            samples($mode, 'recovered', 'readiness', [$healthy]);
            is $healthy->{status}, 200, 'readiness recovers through the restored verified connection';
            my $restored = probe_batch($base, '/v1/nodes', $marker);
            samples($mode, 'recovered', 'list_nodes', $restored);
            is $restored->[0]{status}, 200, 'resources recover through the restored verified connection';
            verify_replay($relay, $clients[0], $base, $marker, $provision, $direct)
                if $mode eq 'read_stall' && $per_worker == 1;
        });
}

sub background ($settings, $schema, $relay, $direct, $provision) {
    my $database = ComputeHub::Database->new(pg => $direct);
    my $queue = ComputeHub::Lifecycle::Queue->from_database($database);
    $queue->minion->backend->pg->db;
    my $app = sub ($label) {
        return ComputeHub->new(mode => 'test',
            database => ComputeHub::Database->new(pg => routed_pg($settings, $schema, $relay, $label)));
    };
    ComputeHub::Test::ProcessGroup::with_group(sub ($channel) {
        my $application = $app->('fault-dispatcher');
        ComputeHub::Command::lifecycle_dispatch->new(app => $application)->run;
    }, sub ($dispatcher) {
        my $start_worker = sub ($channel) {
            my $application = $app->('fault-worker');
            ComputeHub::Command::lifecycle_worker->new(app => $application)->run('--jobs', '1');
        };
        my $lifecycle = ComputeHub::Service::Lifecycle->new(database => $database);
        my ($id, $finished, $recovery_start, $previous_exit);
        my $terminal = sub {
            my $state = $lifecycle->get_operation($id)->{data};
            return $state && $state->{status} =~ /\A(?:succeeded|failed)\z/ ? $state : undef;
        };
        ComputeHub::Test::ProcessGroup::with_group($start_worker, sub ($worker) {
            wait_for_database(sub { $direct->db->query('SELECT 1 FROM minion_workers WHERE pid = ?', $worker->pid)->array },
                'Minion registration');
            # Establish both background processes before closing their links.
            # The observer submits work directly while their reconnects stall.
            wait_for_database(sub {
                return $direct->db->query(q{SELECT 1 FROM pg_catalog.pg_stat_activity
                    WHERE usename = current_user AND datname = current_database() AND application_name = ? LIMIT 1},
                    "$schema-fault-dispatcher")->array;
            }, 'established dispatcher connection');
            $relay->mode('tls_stall');
            my $input = {%$provision, name => 'background-recovery'};
            my $accepted = $lifecycle->submit('provision', 'background-recovery', undef, $input, 'fault-fixture')->{data}
                // die "Fault fixture could not accept background operation\n";
            $id = $accepted->{operation_id};
            # An idle dispatcher can wait five seconds before its next poll.
            ok wait_for_fault($relay, 'tls_waiters', 1, 12) >= 1,
                'the relay verifies a background reconnect reached the TLS stall';
            my $pending = $lifecycle->get_operation($id)->{data};
            is [@$pending{qw(status attempts)}], ['pending', 0], 'background work stays durable during the outage';

            $relay->mode('forward');
            $recovery_start = steady_time;
            while (steady_time < $recovery_start + 20) {
                $previous_exit = $worker->poll_exit;
                last if defined $previous_exit || ($finished = $terminal->());
                await(Mojo::Promise->new->timer(0.5));
            }
        });
        unless ($finished) {
            # Minion can exit after its backend throws. Simulate the operator
            # or service supervisor by replacing the already-contained group.
            ComputeHub::Test::ProcessGroup::with_group($start_worker, sub ($worker) {
                $finished = wait_for_database($terminal, 'operation after Minion replacement', $recovery_start + 60);
            });
        }
        note encode_json({phase => 'background_recovery', original_worker_exit_status => $previous_exit,
            recovery_seconds => steady_time - $recovery_start});
        is [@$finished{qw(status attempts)}], ['succeeded', 1], 'restored PostgreSQL allows the background operation to complete';
        my $receipts = $direct->db->query('SELECT count(*) FROM simulator_receipts WHERE operation_id = ?', $id)->array->[0];
        is $receipts, 1, 'the recovered background operation has exactly one provider receipt';
    });
}

local %ENV = (MOJO_MODE => 'production', API_TOKEN => TOKEN, MOJO_SECRET => 'synthetic-postgres-fault-fixture-secret');
ComputeHub::Test::ProcessGroup::verify_available();
ComputeHub::Test::TCPRelay::preflight();
ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $direct = ComputeHub::Test::PostgresLoad::tagged_pg($settings, $schema, 'fault-observer');
    $direct->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    my $resources = ComputeHub::Service::Resources->new(database => ComputeHub::Database->new(pg => $direct));
    my $total = {vcpu => 4, memory_mib => 4, disk_mib => 4};
    my $node = $resources->register_node({name => 'fault-fixture', total => $total})->{data}{id}
        // die "Fault fixture node creation failed\n";
    my $provision = {node_id => $node, name => 'uncertain-write', resources => {vcpu => 1, memory_mib => 1, disk_mib => 1}};
    my $directory = tempdir;
    my $samples = $directory->child('sessions.jsonl')->to_string;
    ComputeHub::Test::ProcessGroup::with_group(sub ($channel) {
        ComputeHub::Test::PostgresLoad::sample_sessions($settings, $schema, $samples);
    }, sub ($sampler) {
        ComputeHub::Test::PostgresLoad::await_condition('fault session sampler', 8, sub {
            return ComputeHub::Test::PostgresLoad::records($samples)->[0];
        });
        ComputeHub::Test::TCPRelay::with_relay($settings, sub ($relay) {
            my $pg = routed_pg($settings, $schema, $relay);
            my $verified = $pg->db;
            ComputeHub::Test::Postgres::verify_target($verified, $settings, $schema);
            $verified->disconnect;

            subtest 'established read stall synchronous baseline' => sub {
                sample_fault_sessions($samples, 'inline_baseline', sub {
                    established_baseline(ComputeHub::Database->new(pg => routed_pg($settings, $schema, $relay)), $relay);
                });
            };
            for my $mode (qw(refuse tls_stall read_stall reset_reply)) {
                subtest $mode => sub {
                    my $database = ComputeHub::Database->new(pg => routed_pg($settings, $schema, $relay));
                    my $ok = eval { sample_fault_sessions($samples, $mode, sub {
                        exercise($mode, $database, $relay, $provision, $direct);
                    }); 1 };
                    my $failure = $@;
                    $relay->mode('forward');
                    die $failure unless $ok;
                };
            }
            subtest 'established read stall saturates all four executors' => sub {
                my $database = ComputeHub::Database->new(pg => routed_pg($settings, $schema, $relay));
                my $ok = eval { sample_fault_sessions($samples, 'read_stall_full_occupancy', sub {
                    exercise('read_stall', $database, $relay, $provision, $direct, 2);
                }); 1 };
                my $failure = $@;
                $relay->mode('forward');
                die $failure unless $ok;
            };
            subtest 'background outage and recovery' => sub {
                sample_fault_sessions($samples, 'background', sub { background($settings, $schema, $relay, $direct, $provision) });
            };
        });
    });
});

done_testing;
