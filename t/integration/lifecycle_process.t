use v5.42;
use lib 't/lib';

use ComputeHub;
use ComputeHub::Command::lifecycle_dispatch;
use ComputeHub::Command::lifecycle_worker;
use ComputeHub::Command::lifecycle_recover;
use ComputeHub::Lifecycle::Queue;
use ComputeHub::Test::Postgres;
use ComputeHub::Test::ProcessGroup;
use Mojo::Util qw(steady_time);
use Test2::V0;
use Time::HiRes qw(usleep);

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
plan skip_all => 'Set COMPUTEHUB_RUN_PROCESS_TESTS=1 for the isolated process crash drill'
    unless ($ENV{COMPUTEHUB_RUN_PROCESS_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

sub application ($schema, $settings) {
    my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    return ComputeHub->new(mode => 'test', database => ComputeHub::Database->new(pg => $pg));
}

sub run_command ($kind, $app, $once) {
    if ($kind eq 'dispatcher') {
        return ComputeHub::Command::lifecycle_dispatch->new(app => $app)->run($once ? '--once' : ());
    }
    return ComputeHub::Command::lifecycle_worker->new(app => $app)->run('--jobs', '1');
}

my %hooks = (
    after_dispatch_claim => ['ComputeHub::Service::Work::claim_delivery', sub ($result, $id, @args) {
        return $result->{data} && $result->{data}{id} eq $id && $result->{data}{kind} eq 'enqueue';
    }],
    after_enqueue => ['ComputeHub::Lifecycle::Queue::enqueue', sub ($result, $id, @args) {
        return $args[0] eq $id && defined $result->{job_id};
    }],
    after_worker_claim => ['ComputeHub::Service::Work::claim_job', sub ($result, $id, @args) {
        return $result->{data} && $result->{data}{id} eq $id;
    }],
    after_provider_receipt => ['ComputeHub::Provider::Simulator::apply', sub ($result, $id, @args) {
        return $args[0]{id} eq $id && $result->{data} && $result->{data}{kind} eq 'success';
    }],
    after_dequeue => ['ComputeHub::Lifecycle::Worker::perform', sub ($result, $id, @args) {
        return $args[0] eq $id;
    }, 1],
);

sub command ($kind, $schema, $settings, $once = 0, $phase = undef, $id = undef) {
    return sub ($channel) {
        my $app = application($schema, $settings);
        return run_command($kind, $app, $once) unless defined $phase;

        # The Minion job child inherits each wrapper. At worker entry Minion has
        # already committed its dequeue, so that checkpoint precedes perform.
        my ($method, $matches, $before) = @{$hooks{$phase}};
        no strict 'refs';
        no warnings 'redefine';
        my $original = \&{$method};
        local *{$method} = sub ($self, @args) {
            ComputeHub::Test::ProcessGroup::checkpoint($channel, $phase) if $before && $matches->(undef, $id, @args);
            my $result = $original->($self, @args);
            ComputeHub::Test::ProcessGroup::checkpoint($channel, $phase) if !$before && $matches->($result, $id, @args);
            return $result;
        };
        return run_command($kind, $app, $once);
    };
}

sub snapshot ($pg, $id) {
    return $pg->db->query(<<'SQL', $id)->hash // die "Fixture operation is missing\n";
SELECT o.status, o.attempts, o.generation, o.error_code, (o.worker_until IS NOT NULL)::int AS leased,
       i.state AS instance_state, b.state AS delivery_state, b.job_id,
       (SELECT count(*)::int FROM simulator_receipts r WHERE r.operation_id = o.id) AS receipts,
       (SELECT count(*)::int FROM simulator_instances s WHERE s.instance_id = i.id) AS simulated,
       (SELECT count(*)::int FROM minion_jobs j WHERE j.args->>0 = o.id::text) AS jobs,
       (SELECT count(*)::int FROM lifecycle_audit a WHERE a.operation_id = o.id AND a.event = 'succeeded') AS successes,
       (SELECT count(*)::int FROM lifecycle_audit a WHERE a.operation_id = o.id AND a.event = 'delivery_rearmed') AS rearms
FROM lifecycle_operations o JOIN instances i ON i.id = o.instance_id
LEFT JOIN lifecycle_outbox b ON b.operation_id = o.id WHERE o.id = ?
SQL
}

sub due ($pg, $id) {
    my $updated = $pg->db->query(
        "UPDATE lifecycle_outbox SET due_at = clock_timestamp() - interval '1 second' WHERE operation_id = ?", $id,
    );
    die "Fixture delivery cannot be made due\n" unless $updated->rows == 1;
}

sub expire ($pg, $id) {
    my $updated = $pg->db->query(<<'SQL', $id);
UPDATE lifecycle_operations SET worker_until = clock_timestamp() - interval '1 second'
WHERE id = ? AND status = 'running'
SQL
    die "Fixture worker lease cannot be expired\n" unless $updated->rows == 1;
}

sub until_observed ($name, $observe, $until) {
    while (steady_time < $until) {
        my $result = $observe->();
        return $result if $result;
        usleep(1_000_000);
    }
    die "Timed out waiting for $name\n";
}

sub dispatch_once ($schema, $settings) {
    ComputeHub::Test::ProcessGroup::with_group(command('dispatcher', $schema, $settings, 1), sub ($group) {
        $group->wait_success;
    });
}

sub recover ($schema, $settings, $pg, $id, $attempts, $generation, $receipt_already_exists = 0,
    $instance_state = 'stopped', $budget = 60, $worker_ready = 0) {
    # Include process startup and the original database lease or visibility
    # window in one deadline. Starting the replacement worker after dispatcher
    # recovery makes the abandoned generation and receipt observable first.
    my $started = steady_time;
    my $until = $started + $budget;
    my $verify_terminal = sub {
        my $completed = until_observed('terminal operation', sub {
            my $state = snapshot($pg, $id);
            return $state if $state->{status} eq 'succeeded' || $state->{status} eq 'failed';
            return undef;
        }, $until);
        my $elapsed = steady_time - $started;
        ok $elapsed <= $budget, 'recovery meets its total wall-clock budget';
        diag sprintf('Recovery observed in %.3f seconds (budget %d seconds)', $elapsed, $budget);
        is [@$completed{qw(status attempts generation instance_state receipts simulated successes delivery_state)}],
            ['succeeded', $attempts, $generation, $instance_state, 1, $instance_state eq 'released' ? 0 : 1, 1, undef],
            'fresh dispatcher and worker leave one receipt and one successful terminal transition';
    };
    ComputeHub::Test::ProcessGroup::with_group(command('dispatcher', $schema, $settings), sub ($dispatcher) {
        return $verify_terminal->() if $worker_ready;
        until_observed('replacement dispatch', sub {
            my $state = snapshot($pg, $id);
            return $receipt_already_exists ? $state->{status} eq 'succeeded'
                : ($state->{delivery_state} // '') eq 'queued' && $state->{generation} == $generation;
        }, $until);

        if (!$receipt_already_exists && $generation > 1) {
            my $work = ComputeHub::Service::Work->new(database => ComputeHub::Database->new(pg => $pg));
            is $work->claim_job($id, $generation - 1), {}, 'the old delivery cannot claim before its replacement starts';
        }

        ComputeHub::Test::ProcessGroup::with_group(command('worker', $schema, $settings), sub ($worker) {
            until_observed('replacement worker registration', sub {
                return $pg->db->query('SELECT 1 FROM minion_workers WHERE pid = ?', $worker->pid)->array;
            }, $until);
            $verify_terminal->();
        });
    });
}

# The subprocesses use only the validated settings object, with no ambient database or worker settings.
local %ENV = (MOJO_MODE => 'test');
ComputeHub::Test::ProcessGroup::verify_available();
ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $app = application($schema, $settings);
    my $pg = $app->database->pg;
    $pg->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    my $queue = ComputeHub::Lifecycle::Queue->from_database($app->database);
    $queue->minion->backend->pg->db; # Initialize the queue in the verified disposable schema.
    my $node = $app->resource_service->register_node({name => 'process-fixture', total => {
        vcpu => 12, memory_mib => 12, disk_mib => 12,
    }})->{data}{id} // die "Fixture node creation failed\n";
    my $provision = sub ($case) {
        return $app->lifecycle_service->submit('provision', $case, undef, {
            node_id => $node, name => $case, resources => {vcpu => 1, memory_mib => 1, disk_mib => 1},
        }, 'process-fixture')->{data} // die "Fixture operation acceptance failed\n";
    };

    for my $phase (qw(after_dispatch_claim after_enqueue)) {
        subtest $phase => sub {
            my $accepted = $provision->($phase);
            my $id = $accepted->{operation_id};
            ComputeHub::Test::ProcessGroup::with_group(command('dispatcher', $schema, $settings, 1, $phase, $id),
                sub ($dispatcher) {
                    $dispatcher->crash_at($phase, 0, sub {
                        my $state = snapshot($pg, $id);
                        is [@$state{qw(status attempts generation delivery_state job_id receipts jobs)}],
                            ['pending', 0, 1, 'dispatching', undef, 0, $phase eq 'after_enqueue' ? 1 : 0],
                            'checkpoint exposes exactly the durable dispatch boundary';
                    });
                });
            is $provision->($phase), $accepted, 'replay after process death recovers the original IDs';
            recover($schema, $settings, $pg, $id, 1, 2);
        };
    }

    # A receipt lets recovery settle the existing attempt. A worker killed
    # before the effect leaves only its lease and needs a new fenced attempt.
    for my $phase (qw(after_worker_claim after_provider_receipt)) {
        subtest $phase => sub {
            my $id = $provision->($phase)->{operation_id};
            dispatch_once($schema, $settings);
            my $receipt = $phase eq 'after_provider_receipt' ? 1 : 0;
            ComputeHub::Test::ProcessGroup::with_group(command('worker', $schema, $settings, 0, $phase, $id),
                sub ($worker) {
                    $worker->crash_at($phase, 1, sub {
                        my $state = snapshot($pg, $id);
                        is [@$state{qw(status attempts generation instance_state leased delivery_state receipts simulated jobs)}],
                            ['running', 1, 1, 'provisioning', 1, undef, $receipt, $receipt, 1],
                            'checkpoint exposes the expected committed worker and provider records';
                    });
                });
            recover($schema, $settings, $pg, $id, $receipt ? 1 : 2, $receipt ? 1 : 2, $receipt);
        };
    }

    subtest 'missing acknowledged job' => sub {
        my $id = $provision->('missing_acknowledged')->{operation_id};
        dispatch_once($schema, $settings);
        my $handoff = snapshot($pg, $id);
        my $job = $queue->minion->job($handoff->{job_id});
        die "Fixture queue job cannot be removed\n" unless $job && $job->remove;
        recover($schema, $settings, $pg, $id, 1, 2, 0, 'stopped', 120);
    };

    subtest 'active acknowledged job dies before its domain claim' => sub {
        my $id = $provision->('active_preclaim')->{operation_id};
        dispatch_once($schema, $settings);
        my $phase = 'after_dequeue';
        ComputeHub::Test::ProcessGroup::with_group(command('worker', $schema, $settings, 0, $phase, $id),
            sub ($worker) {
                $worker->crash_at($phase, 1, sub {
                    my $state = snapshot($pg, $id);
                    my $job = $pg->db->query('SELECT state FROM minion_jobs WHERE id = ?', $state->{job_id})->array;
                    is [@$state{qw(status attempts leased delivery_state receipts)}, $job->[0]],
                        ['pending', 0, 0, 'queued', 0, 'active'], 'dequeue is durable before the first domain claim';
                });
            });
        # The first probe can precede the dequeue age limit. Keep the replacement
        # worker available during both scheduled probes as in normal recovery.
        ComputeHub::Test::ProcessGroup::with_group(command('worker', $schema, $settings), sub ($worker) {
            until_observed('replacement worker registration', sub {
                return $pg->db->query('SELECT 1 FROM minion_workers WHERE pid = ?', $worker->pid)->array;
            }, steady_time + 20);
            recover($schema, $settings, $pg, $id, 1, 2, 0, 'stopped', 135, 1);
        });
    };

    subtest 'guarded operator rearm' => sub {
        # Shorten persisted deadlines in this bounded state-checking case.
        # The four main crash drills observe the original lease durations.
        my $id = $provision->('guarded_rearm')->{operation_id};
        for (1 .. 3) {
            die "Fixture could not claim dispatch\n" unless $app->lifecycle_work->claim_delivery->{data}{id} eq $id;
            due($pg, $id);
        }
        dispatch_once($schema, $settings);
        my $blocked = snapshot($pg, $id);
        is [@$blocked{qw(status attempts delivery_state error_code)}], ['pending', 0, 'blocked', 'delivery_blocked'],
            'the third ambiguous handoff leaves bounded blocked work';
        my $command = ComputeHub::Command::lifecycle_recover->new(app => $app);
        {
            open my $stdout, '>', \my $output or die "Fixture output setup failed\n";
            local *STDOUT = $stdout;
            $command->run('--operation', $id);
            like dies { $command->run('--operation', $id) }, qr/does not have a blocked pending delivery/,
                'rearm rejects accidental repetition';
        }
        is snapshot($pg, $id)->{rearms}, 1, 'the intervention is audited once';
        recover($schema, $settings, $pg, $id, 1, $blocked->{generation} + 1);
    };

    subtest 'interrupted deletion retains capacity' => sub {
        # Force lease expiry between attempts to isolate the capacity invariant.
        my $target = $provision->('delete_fixture');
        recover($schema, $settings, $pg, $target->{operation_id}, 1, 1);
        my $remove = sub ($key) {
            my $accepted = $app->lifecycle_service->submit('delete', $key, $target->{instance_id}, {}, 'process-fixture');
            return $accepted->{data}{operation_id} // die "Fixture deletion acceptance failed\n";
        };
        my $allocated = sub { return $app->resource_service->get_node($node)->{data}{allocated}{vcpu} };
        my $held = $allocated->() // die "Fixture capacity lookup failed\n";
        my $id = $remove->('interrupted_delete');
        for my $attempt (1 .. 3) {
            due($pg, $id);
            dispatch_once($schema, $settings);
            my $phase = 'after_worker_claim';
            ComputeHub::Test::ProcessGroup::with_group(command('worker', $schema, $settings, 0, $phase, $id),
                sub ($worker) {
                    $worker->crash_at($phase, 1, sub {
                        my $state = snapshot($pg, $id);
                        is [@$state{qw(status attempts instance_state receipts simulated)}],
                            ['running', $attempt, 'deleting', 0, 1], 'the interrupted delete has no provider receipt';
                    });
                });
            expire($pg, $id);
            dispatch_once($schema, $settings);
        }
        my $failed = snapshot($pg, $id);
        is [@$failed{qw(status attempts error_code instance_state)}, $allocated->()],
            ['failed', 3, 'provider_outcome_unknown', 'error', $held], 'exhausted uncertain deletion keeps the allocation';
        recover($schema, $settings, $pg, $remove->('confirmed_delete'), 1, 1, 0, 'released');
        is $allocated->(), $held - 1, 'confirmed deletion releases exactly one allocation';
    };
});

done_testing;
