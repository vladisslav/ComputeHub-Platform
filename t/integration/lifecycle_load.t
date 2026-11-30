use v5.42;
use lib 't/lib';

use ComputeHub;
use ComputeHub::Command::lifecycle_dispatch;
use ComputeHub::Command::lifecycle_worker;
use ComputeHub::Lifecycle::Queue;
use ComputeHub::Test::Postgres;
use ComputeHub::Test::PostgresLoad;
use ComputeHub::Test::ProcessGroup;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use List::Util qw(max min);
use Mojo::JSON qw(encode_json);
use Mojo::Server::Prefork;
use Mojo::Util qw(steady_time);
use Test2::V0;

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
plan skip_all => 'Set COMPUTEHUB_RUN_LOAD_TESTS=1 for the bounded HTTP and lifecycle load drill'
    unless ($ENV{COMPUTEHUB_RUN_LOAD_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

use constant MIXED_ATTEMPTS => 300;
use constant MIXED_INTERVAL => 0.2;
use constant MIXED_IN_FLIGHT => 10;
use constant BURST_ATTEMPTS => 20;
use constant BURST_CAPACITY => 3;
use constant GROUP_LIFETIME => 180;
my $token = 'computehub-loopback-load-fixture';

sub app_for ($schema, $label, $mode = 'test') {
    my $pg = ComputeHub::Test::PostgresLoad::tagged_pg($settings, $schema, $label);
    return ComputeHub->new(mode => $mode, database => ComputeHub::Database->new(pg => $pg));
}

sub serve ($schema, $directory) {
    # Prefork is Hypnotoad's HTTP server. Development mode exercises the real
    # per-worker database executor with the test schema injected directly.
    my $app = app_for($schema, 'http', 'development');
    open my $log, '>>', "$directory/http.jsonl" or die "HTTP measurement output could not be opened\n";
    $log->autoflush(1);
    $app->log->handle($log);
    my $server = Mojo::Server::Prefork->new(app => $app, workers => 2, spare => 0,
        listen => ['http://127.0.0.1:0'], pid_file => "$directory/http.pid", silent => 1);
    $server->start;
    ComputeHub::Test::PostgresLoad::append_record("$directory/port.jsonl", {port => $server->ports->[0]});
    $server->run;
}

sub run_worker ($schema, $timings) {
    # The receipt table has no timestamp. Observe the return from each real
    # transaction in the same Minion job process using one monotonic clock.
    # No wrapper changes a service result or delays the production transaction.
    my ($claim_job, $apply, $finish_job) = (\&ComputeHub::Service::Work::claim_job,
        \&ComputeHub::Provider::Simulator::apply, \&ComputeHub::Service::Work::finish_job);
    my (%claimed, %receipt);
    no warnings 'redefine';
    local *ComputeHub::Service::Work::claim_job = sub ($self, $id, $generation) {
        my $result = $claim_job->($self, $id, $generation);
        $claimed{$id} = steady_time() if $result->{data};
        return $result;
    };
    local *ComputeHub::Provider::Simulator::apply = sub ($self, $claim) {
        my $result = $apply->($self, $claim);
        $receipt{$claim->{id}} = steady_time() if ($result->{data}{kind} // '') eq 'success';
        return $result;
    };
    local *ComputeHub::Service::Work::finish_job = sub ($self, $claim, $outcome) {
        my $result = $finish_job->($self, $claim, $outcome);
        my $finished = steady_time();
        my $id = $claim->{id};
        my $start = delete $claimed{$id};
        my $received = delete $receipt{$id};
        if (defined $start && defined $received && ($result->{data}{status} // '') eq 'succeeded') {
            ComputeHub::Test::PostgresLoad::append_record($timings, {
                id => $id, claim_to_receipt => $received - $start, claim_to_finalization => $finished - $start,
            });
        }
        return $result;
    };
    ComputeHub::Command::lifecycle_worker->new(app => app_for($schema, 'worker'))->run('--jobs', '2');
}

sub get_request ($route, $path, $target = 2) {
    return {route => $route, path => $path, method => 'GET', expected => 200, target => $target};
}

sub provision_request ($node, $key) {
    return {route => 'instances.create', path => '/v1/instances', method => 'POST', key => $key,
        expected => 202, target => 2, body => {node_id => $node, name => $key,
            resources => {vcpu => 1, memory_mib => 1, disk_mib => 1}}};
}

sub mixed_work ($node) {
    # Each eight-request group submits a provision then repeats the same key
    # with identical arguments. It also touches liveness and diagnostics.
    my @reads = (get_request('health.live', '/health/live', 0.25), get_request('nodes.list', '/v1/nodes'),
        get_request('nodes.get', "/v1/nodes/$node"), undef, get_request('health.live', '/health/live', 0.25),
        get_request('instances.list', "/v1/instances?node_id=$node"), undef, get_request('health.ready', '/health/ready', 4));
    return [map {
        $reads[$_ % @reads] // provision_request($node, 'mixed-' . int($_ / @reads));
    } 0 .. MIXED_ATTEMPTS - 1];
}

sub phase_report ($name, $phase, $server_log) {
    my (%routes, %server_routes, %client_routes, %workers);
    for my $row (@{$phase->{rows}}) {
        push @{$routes{$row->{request}{route}}}, $row;
        $client_routes{$row->{request_id}} = $row->{request}{route} if defined $row->{request_id};
    }
    my $events = ComputeHub::Test::PostgresLoad::records($server_log);
    database_timings($name, $events, \%client_routes);
    for my $event (@$events) {
        next unless ($event->{event} // '') eq 'http.completed';
        my $route = delete $client_routes{$event->{request_id}} or next;
        ++$workers{$event->{pid}};
        push @{$server_routes{$route}}, $event->{duration_seconds};
    }
    for my $route (sort keys %routes) {
        diag encode_json({phase => $name, route => $route,
            client => ComputeHub::Test::PostgresLoad::summarizes($routes{$route}),
            server_seconds => ComputeHub::Test::PostgresLoad::distribution($server_routes{$route} // [])});
    }
    diag encode_json({phase => $name, seconds => $phase->{seconds}, peak_in_flight => $phase->{peak},
        accounted_attempts_per_second => scalar(@{$phase->{rows}}) / $phase->{seconds},
        completed_by_http_worker => \%workers, client_responses_without_server_events => scalar keys %client_routes});
    return scalar keys %workers;
}

sub database_timings ($phase, $events, $requests) {
    my (%states, %measurements, %opened, %reused, %http_worker);
    for my $event (@$events) {
        next unless ($event->{event} // '') eq 'http.database';
        next unless exists $requests->{$event->{request_id}};
        ++$states{$event->{state}};
        if ($event->{state} eq 'completed') {
            push @{$measurements{$event->{queued} ? 'fifo_wait' : 'immediate_dispatch'}}, $event->{queue_seconds};
        }
        push @{$measurements{operation}}, $event->{operation_seconds} if defined $event->{operation_seconds};
        next unless my $checkout = $event->{checkout_state};
        push @{$measurements{"checkout_$checkout"}}, $event->{checkout_seconds};
        next unless defined $event->{backend_pid};
        my $executor = $event->{executor_pid};
        my $backend = $event->{backend_pid};
        $http_worker{$executor} = $event->{pid};
        $opened{$executor}{$backend}++ if $checkout eq 'connected';
        $reused{$executor}{$backend}++ if $checkout eq 'reused';
    }
    my %distributions = map { ($_ => ComputeHub::Test::PostgresLoad::distribution($measurements{$_})) } keys %measurements;
    my @verified = grep {
        my $executor = $_;
        grep { $reused{$executor}{$_} } keys %{$opened{$executor}}
    } keys %opened;
    diag encode_json({phase => $phase, measurement => 'http_database', admission_states => \%states,
        durations_seconds => \%distributions, opened_by_executor => \%opened, reused_by_executor => \%reused,
        executors_with_verified_reuse => scalar @verified});
    if ($phase eq 'mixed') {
        # Faster database placement can serve the schedule with one executor
        # per worker. Verify live backend reuse without forcing extra traffic.
        my %verified_workers = map { ($http_worker{$_} => 1) } @verified;
        is scalar(keys %verified_workers), 2, 'each HTTP worker reused a PostgreSQL backend across requests';
    }
}

sub verify_replays ($rows) {
    my %accepted;
    for my $row (@$rows) {
        next unless ($row->{status} // 0) == 202 && $row->{outcome} eq 'response';
        my $key = $row->{request}{key};
        my $body = $row->{body};
        ok ref $body eq 'HASH' && $body->{operation_id} && $body->{instance_id}, 'accepted submission returns both IDs';
        next unless ref $body eq 'HASH' && $body->{operation_id} && $body->{instance_id};
        is $body, $accepted{$key}, "repeated key $key returns the original IDs" if $accepted{$key};
        $accepted{$key} = $body;
    }
    return \%accepted;
}

sub check_capacity ($db, $nodes, $accepted) {
    my $resolved = $db->query(<<'SQL')->hashes->to_array;
SELECT r.key_hash, o.id AS operation_id, o.instance_id, o.status, i.node_id, i.state,
       (SELECT count(*)::int FROM simulator_receipts s WHERE s.operation_id = o.id) AS receipts,
       (SELECT count(*)::int FROM lifecycle_audit a WHERE a.operation_id = o.id AND a.event = 'succeeded') AS terminal_audits
FROM lifecycle_requests r JOIN lifecycle_operations o ON o.id = r.operation_id
JOIN instances i ON i.id = o.instance_id
SQL
    my %persisted = map { ($_->{key_hash} => $_) } @$resolved;
    is scalar(@$resolved), scalar(keys %$accepted), 'each accepted key has exactly one durable operation';
    for my $key (sort keys %$accepted) {
        my $row = $persisted{sha256_hex($key)} // {};
        is [@$row{qw(operation_id instance_id status state receipts terminal_audits)}],
            [@{$accepted->{$key}}{qw(operation_id instance_id)}, 'succeeded', 'stopped', 1, 1],
            "accepted key $key settles to one receipt and one terminal transition";
    }
    my %node_totals = map { ($_->{id} => $_) } @{$db->query(<<'SQL')->hashes->to_array};
SELECT n.id, COALESCE(sum(i.vcpu), 0)::int AS vcpu, COALESCE(sum(i.memory_mib), 0)::int AS memory_mib,
       COALESCE(sum(i.disk_mib), 0)::int AS disk_mib
FROM nodes n LEFT JOIN instances i ON i.node_id = n.id AND i.released_at IS NULL
GROUP BY n.id
SQL
    for my $scenario (sort keys %$nodes) {
        my $node = $nodes->{$scenario};
        my $expected = grep { /\A\Q$scenario\E-/ } keys %$accepted;
        my $actual = $node_totals{$node} // {};
        is [@$actual{qw(vcpu memory_mib disk_mib)}], [($expected) x 3], "allocated capacity accounts for every $scenario write";
        ok $expected <= BURST_CAPACITY, 'contention cannot overallocate the constrained node' if $scenario eq 'burst';
    }
}

sub lease_report ($db, $file, $accepted) {
    my $timings = ComputeHub::Test::PostgresLoad::records($file);
    my $expired = $db->query("SELECT count(*)::int FROM lifecycle_audit WHERE event = 'worker_lease_expired'")->array->[0];
    my %summary;
    for my $metric (qw(claim_to_receipt claim_to_finalization)) {
        $summary{$metric} = ComputeHub::Test::PostgresLoad::distribution([map { $_->{$metric} } @$timings]);
    }
    my @observed = sort map { $_->{id} } @$timings;
    my @expected = sort map { $_->{operation_id} } values %$accepted;
    is \@observed, \@expected, 'one timing sample per successful operation';
    diag encode_json({phase => 'worker_lease', expired_leases => $expired, %summary,
        renewal_signal => $expired || ($summary{claim_to_finalization}{p99} // 0) >= 15 ? 1 : 0});
    is $expired, 0, 'healthy load and contention do not expire worker leases';
}

sub session_report ($samples, $limits, $baseline, $mixed, $burst) {
    my @workload = grep { $_->{at} >= $mixed->{started} } @$samples;
    my @contention = grep { $_->{trigger} eq 'on_demand' } @workload;
    my $database_bound = min(grep { defined } @$limits{qw(role_limit server_limit)});
    ok @workload, 'session sampler collected data during load';
    my $workload_peak = max(0, map { $_->{workload} } @workload);
    my $aggregate_peak = max(0, map { $_->{aggregate} } @$samples);
    diag encode_json({phase => 'session_budget', sample_delay_seconds => ComputeHub::Test::PostgresLoad::SAMPLE_DELAY,
        samples => scalar @$samples, workload_samples => scalar @workload, baseline => $baseline,
        workload_peak => $workload_peak, aggregate_peak => $aggregate_peak, measured_limits => $limits,
        contention_barrier_samples => \@contention, database_limit_upper_bound => $database_bound,
        workload_budget => ComputeHub::Test::PostgresLoad::WORKLOAD_SESSION_BUDGET,
        aggregate_budget => ComputeHub::Test::PostgresLoad::AGGREGATE_SESSION_BUDGET});
    ok @contention, 'the session sampler recorded the contention barrier';
    ok $workload_peak <= ComputeHub::Test::PostgresLoad::WORKLOAD_SESSION_BUDGET,
        'sampled workload sessions fit the planned workload budget';
    ok $aggregate_peak <= ComputeHub::Test::PostgresLoad::AGGREGATE_SESSION_BUDGET,
        'sampled same-role sessions fit the aggregate budget';
    ok $database_bound >= ComputeHub::Test::PostgresLoad::AGGREGATE_SESSION_BUDGET,
        'role and server limits allow the planned budget';
}

local %ENV = (API_TOKEN => $token);
ComputeHub::Test::ProcessGroup::verify_available();
ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $directory = tempdir(CLEANUP => 1);
    my $samples = "$directory/sessions.jsonl";
    my $timings = "$directory/worker.jsonl";
    my %nodes;
    my $limits;
    {
        # Disconnect setup pools before sampling the baseline. The guard keeps
        # one separate administrative session open until the schema is dropped.
        my $setup = app_for($schema, 'setup');
        my $pg = $setup->database->pg;
        $pg->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
        ComputeHub::Lifecycle::Queue->from_database($setup->database)->minion->backend->pg->db;
        $limits = ComputeHub::Test::PostgresLoad::session_limits($pg->db);
        for my $scenario (qw(mixed burst)) {
            my $capacity = $scenario eq 'mixed' ? 50 : BURST_CAPACITY;
            $nodes{$scenario} = $setup->resource_service->register_node({name => $scenario, total => {
                vcpu => $capacity, memory_mib => $capacity, disk_mib => $capacity,
            }})->{data}{id} // die "Could not create load fixture node\n";
        }
    }
    ComputeHub::Test::ProcessGroup::with_group(sub ($control) {
        ComputeHub::Test::PostgresLoad::sample_sessions($settings, $schema, $samples);
    }, sub ($sampler) {
        my $baseline = ComputeHub::Test::PostgresLoad::await_condition('baseline session sample', 8, sub {
            return ComputeHub::Test::PostgresLoad::records($samples)->[0];
        });
        ComputeHub::Test::ProcessGroup::with_group(sub ($control) { serve($schema, $directory) }, sub ($http) {
            my $port = ComputeHub::Test::PostgresLoad::await_condition('HTTP listener', 8, sub {
                my $first = ComputeHub::Test::PostgresLoad::records("$directory/port.jsonl")->[0];
                return $first && $first->{port};
            });
            ComputeHub::Test::ProcessGroup::with_group(sub ($control) {
                ComputeHub::Command::lifecycle_dispatch->new(app => app_for($schema, 'dispatcher'))->run;
            }, sub ($dispatcher) {
                ComputeHub::Test::ProcessGroup::with_group(sub ($control) { run_worker($schema, $timings) }, sub ($worker) {
                    my $check = ComputeHub::Test::Postgres::pg_for($settings, $schema);
                    ComputeHub::Test::PostgresLoad::await_condition('two-slot Minion registration', 8, sub {
                        return $check->db->query('SELECT 1 FROM minion_workers WHERE pid = ?', $worker->pid)->array;
                    });
                    undef $check;

                    # Warm worker startup outside the 60-second measured schedule.
                    my $warmup = [get_request('health.live', '/health/live', 0.25)];
                    ComputeHub::Test::PostgresLoad::await_condition('HTTP liveness', 8, sub {
                        my $probe = ComputeHub::Test::PostgresLoad::http_phase($port, $token, $warmup, 0, 1);
                        return ($probe->{rows}[0]{status} // 0) == 200;
                    });
                    my $mixed = ComputeHub::Test::PostgresLoad::http_phase($port, $token, mixed_work($nodes{mixed}),
                        MIXED_INTERVAL, MIXED_IN_FLIGHT);
                    my $burst_requests = [map { provision_request($nodes{burst}, 'burst-' . ($_ % 10)) } 0 .. BURST_ATTEMPTS - 1];
                    # Wake the independently connected sampler as contention starts.
                    kill 'USR1', $sampler->pid or die "The contention session sampler is unavailable\n";
                    my $burst = ComputeHub::Test::PostgresLoad::http_phase($port, $token, $burst_requests, 0, BURST_ATTEMPTS);

                    is scalar(@{$mixed->{rows}}), MIXED_ATTEMPTS, 'every mixed attempt is included in the denominator';
                    ok $mixed->{peak} <= MIXED_IN_FLIGHT, 'mixed traffic respects the in-flight cap';
                    is scalar(@{$burst->{rows}}), BURST_ATTEMPTS, 'all contention requests are accounted for';
                    is phase_report('mixed', $mixed, "$directory/http.jsonl"), 2, 'both HTTP workers served mixed traffic';
                    phase_report('contention', $burst, "$directory/http.jsonl");
                    for my $category (['liveness', qr/\Ahealth\.live\z/], ['resources', qr/\A(?:nodes|instances)\./]) {
                        my $summary = ComputeHub::Test::PostgresLoad::summarizes(
                            [grep { $_->{request}{route} =~ $category->[1] } @{$mixed->{rows}}]);
                        ok $summary->{within_target} >= 0.95 * $summary->{attempts},
                            "$category->[0] meets its 95% mixed-load latency target";
                    }
                    for my $row (@{$burst->{rows}}) {
                        my $status = $row->{status} // 0;
                        my $code = ComputeHub::Test::PostgresLoad::error_code($row) // '';
                        ok $row->{outcome} eq 'response' && ($status == 202 || ($status == 409 && $code eq 'insufficient_capacity')
                                || ($status == 503 && $code eq 'db_busy')),
                            'contention returns acceptance, capacity conflict, or sanitized admission rejection';
                    }
                    my $accepted = verify_replays([@{$mixed->{rows}}, @{$burst->{rows}}]);
                    my ($key) = sort grep { /\Aburst-/ } keys %$accepted;
                    ok defined $key, 'at least one contention operation was accepted';
                    if (defined $key) {
                        my $replay = ComputeHub::Test::PostgresLoad::http_phase($port, $token,
                            [provision_request($nodes{burst}, $key)], 0, 1)->{rows}[0];
                        is [$replay->{status}, $replay->{body}], [202, $accepted->{$key}],
                            'sequential replay after the contention burst returns the original IDs';
                    }

                    my $db = ComputeHub::Test::Postgres::pg_for($settings, $schema)->db;
                    my $settling = steady_time;
                    my $all_settled = sub {
                        my $active = $db->query(q{SELECT count(*)::int FROM lifecycle_operations
                            WHERE status IN ('pending', 'running')})->array->[0];
                        return !$active && @{ComputeHub::Test::PostgresLoad::records($timings)} >= scalar keys %$accepted;
                    };
                    my $settled = eval {
                        ComputeHub::Test::PostgresLoad::await_condition('accepted jobs at the 45-second observation', 45, $all_settled);
                        1;
                    };
                    unless ($settled) {
                        my $operations = $db->query(q{SELECT status, error_code, count(*)::int AS count
                            FROM lifecycle_operations GROUP BY status, error_code ORDER BY status, error_code})->hashes->to_array;
                        my $delivery = $db->query(q{SELECT state, count(*)::int AS count FROM lifecycle_outbox
                            GROUP BY state ORDER BY state})->hashes->to_array;
                        my $jobs = $db->query(q{SELECT state, count(*)::int AS count FROM minion_jobs
                            GROUP BY state ORDER BY state})->hashes->to_array;
                        my $workers = $db->query(q{SELECT count(*)::int FROM minion_workers})->array->[0];
                        diag encode_json({phase => 'settlement_after_45_seconds', seconds => steady_time - $settling,
                            accepted => scalar(keys %$accepted), timing_samples => scalar(@{ComputeHub::Test::PostgresLoad::records($timings)}),
                            operations => $operations, delivery => $delivery, minion_jobs => $jobs, minion_workers => $workers});
                        # The HTTP targets and workload have already been scored.
                        # Track the backlog separately while the two jobs drain.
                        my $remaining = $settling + 75 - steady_time;
                        $settled = $remaining > 0 && eval {
                            ComputeHub::Test::PostgresLoad::await_condition('remaining accepted jobs', $remaining, $all_settled);
                            1;
                        };
                    }
                    ok $settled, 'accepted load operations reach terminal states with a worker timing sample';
                    diag encode_json({phase => 'settlement_final', seconds => steady_time - $settling, settled => $settled ? 1 : 0});
                    check_capacity($db, \%nodes, $accepted);
                    lease_report($db, $timings, $accepted);
                    session_report(ComputeHub::Test::PostgresLoad::records($samples), $limits, $baseline, $mixed, $burst);
                }, GROUP_LIFETIME);
            }, GROUP_LIFETIME);
        }, GROUP_LIFETIME);
    }, GROUP_LIFETIME);
});

done_testing;
