use v5.42;
use lib 't/lib';
use ComputeHub::Lifecycle::Worker;
use ComputeHub::Provider::Simulator;
use ComputeHub::Service::Lifecycle;
use ComputeHub::Service::Resources;
use ComputeHub::Service::Work;
use ComputeHub::Test::Postgres;
use IO::Handle;
use Mojo::JSON qw(encode_json decode_json);
use Mojo::Util qw(steady_time);
use POSIX qw(_exit WNOHANG);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use Test2::V0;
use Time::HiRes qw(usleep);

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

sub services ($pg) {
    my $database = ComputeHub::Database->new(pg => $pg);
    my %common = (database => $database, statement_timeout_ms => 12_000, lock_timeout_ms => 10_000);
    return (
        ComputeHub::Service::Lifecycle->new(%common),
        ComputeHub::Service::Work->new(%common),
        ComputeHub::Provider::Simulator->new(%common),
        ComputeHub::Service::Resources->new(%common),
    );
}

sub receive ($socket) { return decode_json(scalar readline($socket) // die "Race channel closed\n") }

sub race ($pg, $schema, $lock_sql, $id, @calls) {
    my $gate = $pg->db;
    my $guard = $gate->begin;
    $gate->query($lock_sql, $id);
    my @children;
    my @results;
    local $SIG{PIPE} = 'IGNORE';
    local $SIG{ALRM} = sub { die "Race deadline expired\n" };
    alarm 25;
    my $ok = eval {
        for my $call (@calls) {
            socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair failed\n";
            $parent->autoflush(1);
            $child->autoflush(1);
            my $pid = fork // die "fork failed\n";
            if (!$pid) {
                close $parent;
                close $_->{socket} for @children;
                local $SIG{ALRM} = sub { _exit(2) };
                alarm 20;
                my $done = eval {
                    my $own_pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
                    print {$child} encode_json($own_pg->db->pid), "\n" or die "Race send failed\n";
                    defined readline($child) or die "Race channel closed\n";
                    print {$child} encode_json($call->(services($own_pg))), "\n" or die "Race send failed\n";
                    1;
                };
                _exit($done ? 0 : 1);
            }
            close $child;
            push @children, {pid => $pid, socket => $parent};
            $children[-1]{backend} = receive($parent);
        }
        print {$_->{socket}} "go\n" or die "Race send failed\n" for @children;
        my $deadline = steady_time + 6;
        my $observer = $pg->db;
        while (1) {
            my $waiting = $observer->query(
                'SELECT (cardinality(pg_blocking_pids(?::int)) > 0 AND cardinality(pg_blocking_pids(?::int)) > 0)::int',
                map { $_->{backend} } @children,
            )->array->[0];
            last if $waiting;
            die "Both competing transactions must reach the database lock\n" if steady_time >= $deadline;
            usleep(20_000);
        }
        $guard->commit;
        @results = map { receive($_->{socket}) } @children;
        1;
    };
    alarm 0;
    for my $child (@children) {
        close $child->{socket};
        if (waitpid($child->{pid}, WNOHANG) == 0) {
            kill 'KILL', $child->{pid} unless $ok;
            waitpid($child->{pid}, 0);
        }
        $ok = 0 if $? != 0;
    }
    die "Lifecycle race synchronization failed\n" unless $ok;
    return @results;
}

sub due ($pg, $id) {
    $pg->db->query("UPDATE lifecycle_outbox SET due_at = clock_timestamp() - interval '1 second' WHERE operation_id = ?", $id);
}

sub expire_worker ($pg, $id) {
    $pg->db->query("UPDATE lifecycle_operations SET worker_until = clock_timestamp() - interval '1 second' WHERE id = ?", $id);
}

sub deliver ($work, $id) {
    my $ticket = $work->claim_delivery->{data} or die "Expected a delivery ticket\n";
    die "Unexpected delivery ticket\n" unless $ticket->{id} eq $id && $ticket->{kind} eq 'enqueue';
    return $ticket;
}

sub start_receipt_child ($schema, $children, $call) {
    socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair failed\n";
    $parent->autoflush(1);
    $child->autoflush(1);
    my $pid = fork // die "fork failed\n";
    if (!$pid) {
        close $parent;
        close $_->{socket} for @$children;
        local $SIG{ALRM} = sub { _exit(2) };
        alarm 20;
        my $done = eval {
            my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
            # Warm this fresh pool before starting the short lease. The service
            # checks the same single session out of the pool for its transaction.
            print {$child} encode_json($pg->db->pid), "\n" or die "Receipt race send failed\n";
            (readline($child) // '') eq "go\n" or die "Receipt race start signal missing\n";
            print {$child} encode_json($call->($child, services($pg))), "\n" or die "Receipt race send failed\n";
            1;
        };
        _exit($done ? 0 : 1);
    }
    close $child;
    push @$children, {pid => $pid, socket => $parent};
    return ($parent, receive($parent));
}

sub wait_for_database ($condition) {
    my $deadline = steady_time + 6;
    do {
        return 1 if $condition->();
        usleep(20_000);
    } while (steady_time < $deadline);
    return 0;
}

sub recover_in_flight_receipt ($pg, $schema, $claim) {
    my @children;
    my @results;
    my $phase = 'opening independent database sessions';
    local $SIG{PIPE} = 'IGNORE';
    local $SIG{ALRM} = sub { die "Receipt race deadline expired\n" };
    alarm 25;
    my $ok = eval {
        my ($simulator, $simulator_pid) = start_receipt_child($schema, \@children, sub ($socket, $api, $work, $provider, @) {
            $provider->fault(sub ($operation) {
                # The real simulator already holds the operation lock and has
                # validated the live lease. Pause before it makes any writes.
                print {$socket} encode_json('locked'), "\n" or die "Receipt race send failed\n";
                (readline($socket) // '') eq "commit\n" or die "Receipt race commit signal missing\n";
                return undef;
            });
            return $provider->apply($claim);
        });
        my ($recovery, $recovery_pid) = start_receipt_child($schema, \@children, sub ($socket, $api, $work, @) {
            return $work->recover_expired;
        });

        my $observer = $pg->db;
        $phase = 'starting the simulator with a live lease';
        # Set the deadline before the row is locked. An UPDATE to expire the
        # claim while the simulator owns the lock would itself block.
        $observer->query("UPDATE lifecycle_operations SET worker_until = clock_timestamp() + interval '2 seconds' WHERE id = ?",
            $claim->{id});
        print {$simulator} "go\n" or die "Receipt race send failed\n";
        my $signal = receive($simulator);
        die "Simulator barrier missing\n" if ref $signal || $signal ne 'locked';

        $phase = 'observing lease expiration on the PostgreSQL clock';
        die "Lease did not expire\n" unless wait_for_database(sub {
            return $observer->query('SELECT (worker_until <= clock_timestamp())::int FROM lifecycle_operations WHERE id = ?',
                $claim->{id})->array->[0];
        });
        $phase = 'observing recovery blocked by the simulator backend';
        print {$recovery} "go\n" or die "Receipt race send failed\n";
        my $blocked = wait_for_database(sub {
            return $observer->query('SELECT (?::int = ANY(pg_blocking_pids(?::int)))::int',
                $simulator_pid, $recovery_pid)->array->[0];
        });
        ok $blocked, 'recovery waits on the simulator transaction before the receipt commits';
        die "Recovery did not reach the operation lock\n" unless $blocked;

        $phase = 'committing the simulator effect and collecting recovery results';
        print {$simulator} "commit\n" or die "Receipt race send failed\n";
        @results = (receive($simulator), receive($recovery));
        for my $child (@children) {
            waitpid($child->{pid}, 0) == $child->{pid} or die "Receipt race wait failed\n";
            delete $child->{pid};
            die "Receipt race child failed\n" if $? != 0;
        }
        1;
    };
    alarm 0;
    # On any failed handshake, terminate and reap every child before the
    # schema helper attempts cleanup. Their sessions can still hold locks.
    local $SIG{INT} = local $SIG{TERM} = 'IGNORE';
    for my $child (@children) {
        close $child->{socket};
        next unless defined $child->{pid};
        kill 'KILL', $child->{pid};
        waitpid($child->{pid}, 0);
    }
    die "Receipt race failed while $phase\n" unless $ok;
    return @results;
}

ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    $pg->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    my ($lifecycle, $work, $provider, $resources) = services($pg);
    my $node = $resources->register_node({name => 'host', total => {vcpu => 6, memory_mib => 600, disk_mib => 600}})
        ->{data}{id};
    my $input = {node_id => $node, name => 'vm', resources => {vcpu => 1, memory_mib => 2, disk_mib => 3}};
    my $request = 'lifecycle-test';
    my $op = sub ($action, $key, $id = undef, $payload = {}) {
        return $lifecycle->submit($action, $key, $id, $payload, $request);
    };
    my $run = sub ($id, $simulator = $provider) {
        my $ticket = deliver($work, $id);
        return ComputeHub::Lifecycle::Worker->new(work => $work, provider => $simulator)
            ->perform($id, $ticket->{generation});
    };
    my $status = sub ($id) { return $lifecycle->get_operation($id)->{data} };
    my $state = sub ($id) { return $lifecycle->get_instance($id)->{data}{state} };

    $pg->db->query("ALTER TABLE lifecycle_audit ADD CONSTRAINT reject_accept_test CHECK (event <> 'accepted')");
    is $op->('provision', 'first', undef, $input), {error => 'internal_error'}, 'audit failure aborts acceptance';
    is $pg->db->query(<<'SQL')->array, [0, 0, 0, 0], 'allocation, operation, key and intent roll back';
SELECT (SELECT count(*) FROM instances), (SELECT count(*) FROM lifecycle_operations),
       (SELECT count(*) FROM lifecycle_requests), (SELECT count(*) FROM lifecycle_outbox)
SQL
    $pg->db->query('ALTER TABLE lifecycle_audit DROP CONSTRAINT reject_accept_test');

    my $submit = sub ($api, @) { return $api->submit('provision', 'first', undef, $input, $request) };
    my ($winner, $replay) = race($pg, $schema, 'SELECT id FROM nodes WHERE id = ? FOR UPDATE', $node, $submit, $submit);
    my $accepted = $winner->{data} or die "Provision was not accepted\n";
    is $replay->{data}, $accepted, 'simultaneous exact HTTP requests recover the same identifiers';
    my ($instance, $provision) = @$accepted{qw(instance_id operation_id)};
    is $op->('provision', 'first', undef, {%$input, name => 'changed'}), {error => 'idempotency_conflict'},
        'key cannot be reused with different parameters';
    is $pg->db->query('SELECT count(*) FROM lifecycle_outbox')->array->[0], 1, 'one durable intent before first dispatch';
    is $resources->release_reservation($instance), {error => 'not_found'}, 'standalone release cannot affect a managed instance';
    is $resources->get_reservation($instance), {error => 'not_found'}, 'standalone read cannot see a managed instance';

    # Restart after acceptance, then lose an enqueue acknowledgement.
    ($lifecycle, $work, $provider, $resources) = services(ComputeHub::Test::Postgres::pg_for($settings, $schema));
    my $lost = deliver($work, $provision);
    due($pg, $provision);
    my $redelivery = deliver($work, $provision);
    ok $redelivery->{generation} > $lost->{generation}, 'an expired unacknowledged handoff gets a new generation';
    is $work->claim_job($provision, $lost->{generation}), {}, 'obsolete queue copy cannot claim work';

    my $duplicate = sub ($api, $w, $sim, @) {
        return ComputeHub::Lifecycle::Worker->new(work => $w, provider => $sim)->perform($provision, $redelivery->{generation});
    };
    race($pg, $schema, 'SELECT id FROM lifecycle_operations WHERE id = ? FOR UPDATE', $provision, $duplicate, $duplicate);
    is [$status->($provision)->@{qw(status attempts)}, $state->($instance)], ['succeeded', 1, 'stopped'],
        'concurrent duplicate jobs create one provider attempt';
    is $pg->db->query('SELECT count(*) FROM simulator_receipts WHERE operation_id = ?', $provision)->array->[0], 1,
        'the effect and its receipt are recorded exactly once';
    is $op->('provision', 'first', undef, $input)->{data}, $accepted, 'an unknown response is recoverable after completion';

    my ($start, $delete) = race($pg, $schema, 'SELECT id FROM instances WHERE id = ? FOR UPDATE', $instance,
        sub ($api, @) { return $api->submit('start', 'start-race', $instance, {}, $request) },
        sub ($api, @) { return $api->submit('delete', 'delete-race', $instance, {}, $request) },
    );
    is scalar(grep { $_->{data} } ($start, $delete)), 1, 'concurrent start and delete accept one operation';
    is scalar(grep { ($_->{error} // '') eq 'operation_in_progress' } ($start, $delete)), 1, 'the contender gets conflict';
    my $race_op = ($start->{data} // $delete->{data})->{operation_id};
    $run->($race_op);
    if ($delete->{data}) {
        my $new = $op->('provision', 'replace-race', undef, $input)->{data} or die "Replacement rejected\n";
        $instance = $new->{instance_id};
        $run->($new->{operation_id});
        $run->($op->('start', 'start-replacement', $instance)->{data}{operation_id});
    }
    is $state->($instance), 'running', 'started instance is running';

    $resources->set_availability($node, 'disabled');
    is $op->('provision', 'disabled-host', undef, {%$input, name => 'extra'}), {error => 'node_disabled'},
        'disabled node rejects new capacity';
    my $stop = $op->('stop', 'stop', $instance)->{data}{operation_id};
    my $temporary = ComputeHub::Provider::Simulator->new(database => $provider->database,
        fault => sub ($operation) { return $operation->{attempts} == 1 ? 'transient' : undef });
    $run->($stop, $temporary);
    is [$status->($stop)->@{qw(status attempts)}, $state->($instance)], ['pending', 1, 'stopping'],
        'temporary provider failure keeps a pending retry';
    is $pg->db->query('SELECT count(*) FROM simulator_receipts WHERE operation_id = ?', $stop)->array->[0], 0,
        'temporary errors do not poison provider receipts';
    due($pg, $stop);
    $run->($stop, $temporary);
    is [$status->($stop)->@{qw(status attempts)}, $state->($instance)], ['succeeded', 2, 'stopped'],
        'temporary provider failure can be retried on a disabled node';

    my $late = $op->('start', 'late-worker', $instance)->{data}{operation_id};
    my $old_ticket = deliver($work, $late);
    my $old = $work->claim_job($late, $old_ticket->{generation})->{data};
    expire_worker($pg, $late);
    subtest 'an expired claim is rejected before its fence is replaced' => sub {
        my $db = $pg->db;
        is $db->query(<<'SQL', $late)->array, ['running', $old->{fence}, $old_ticket->{generation}, 1, 1],
SELECT status, fence, generation, attempts, (worker_until <= clock_timestamp())::int
FROM lifecycle_operations WHERE id = ?
SQL
            'PostgreSQL sees an expired lease with the original fence, generation and attempt';
        is $provider->apply($old), {}, 'the simulator rejects the expired claim with a current fence';
        is $work->finish_job($old, {kind => 'success', state => 'running'}), {},
            'the finalizer rejects the expired claim with a current fence';
        is $db->query('SELECT state FROM simulator_instances WHERE instance_id = ?', $instance)->array, ['stopped'],
            'the provider state did not change';
        is $db->query('SELECT count(*) FROM simulator_receipts WHERE operation_id = ?', $late)->array, [0],
            'no receipt was created';
        is $db->query(<<'SQL', $late)->array, ['running', $old->{fence}, $old_ticket->{generation}, 1, 0],
SELECT status, fence, generation, attempts, (completed_at IS NOT NULL)::int
FROM lifecycle_operations WHERE id = ?
SQL
            'the operation remains in its original attempt without completion';
        is $state->($instance), 'starting', 'the managed instance did not transition';
        is $db->query("SELECT count(*) FROM lifecycle_audit WHERE operation_id = ? AND event IN ('succeeded', 'failed')",
            $late)->array, [0], 'the finalizer recorded no terminal transition';
    };
    $work->recover_expired;
    due($pg, $late);
    my $new_ticket = deliver($work, $late);
    my $current = $work->claim_job($late, $new_ticket->{generation})->{data};
    is $provider->apply($old), {}, 'expired worker cannot apply a new provider effect';
    is $work->finish_job($old, {kind => 'success', state => 'running'}), {}, 'expired worker cannot finalize';
    is $state->($instance), 'starting', 'only the current fence can make progress';
    ok $provider->apply($current)->{data}, 'current worker writes a durable receipt';
    expire_worker($pg, $late);
    ($lifecycle, $work, $provider, $resources) = services(ComputeHub::Test::Postgres::pg_for($settings, $schema));
    $work->recover_expired;
    is $state->($instance), 'running', 'restart reconciles an effect committed before domain finalization';
    is $status->($late)->{attempts}, 2, 'receipt recovery does not consume another attempt';
    my $reboot = $op->('reboot', 'reboot', $instance)->{data}{operation_id};
    $run->($reboot);
    is $status->($reboot)->{status}, 'succeeded', 'reboot completes asynchronously';

    my $uncertain = $op->('delete', 'uncertain-delete', $instance)->{data}{operation_id};
    my $unknown = ComputeHub::Provider::Simulator->new(database => $provider->database,
        fault => sub ($operation) { return 'unknown' });
    for (1 .. 3) {
        due($pg, $uncertain);
        $run->($uncertain, $unknown);
    }
    is [$status->($uncertain)->@{qw(status attempts error_code)}, $state->($instance)],
        ['failed', 3, 'provider_outcome_unknown', 'error'], 'bounded attempts preserve capacity after uncertain deletion';
    is $resources->get_node($node)->{data}{allocated}{vcpu}, 1, 'uncertain deletion does not free cores';
    my $final = $op->('delete', 'confirmed-delete', $instance)->{data}{operation_id};
    $run->($final);
    is $state->($instance), 'released', 'later confirmed deletion releases an instance in error';
    is $resources->get_node($node)->{data}{allocated}{vcpu}, 0, 'confirmed deletion frees node capacity';

    $resources->set_availability($node, 'active');
    subtest 'recovery reconciles a receipt from an in-flight simulator transaction' => sub {
        my $accepted = $op->('provision', 'in-flight-receipt', undef, {%$input, name => 'in-flight-receipt'})->{data}
            or die "Receipt race provision was not accepted\n";
        my ($id, $vm) = @$accepted{qw(operation_id instance_id)};
        my $ticket = deliver($work, $id);
        my $claim = $work->claim_job($id, $ticket->{generation})->{data} or die "Receipt race claim failed\n";

        my ($applied, $recovered) = recover_in_flight_receipt($pg, $schema, $claim);
        is $applied, {data => {kind => 'success', state => 'stopped'}}, 'the simulator commits its provision';
        is $recovered, {data => {status => 'succeeded', id => $id}}, 'waiting recovery finalizes the committed receipt';

        my $db = $pg->db;
        is $db->query('SELECT state FROM simulator_instances WHERE instance_id = ?', $vm)->arrays->to_array,
            [['stopped']], 'one provisioned simulator instance remains';
        is $db->query('SELECT state FROM simulator_receipts WHERE operation_id = ?', $id)->arrays->to_array,
            [['stopped']], 'one committed receipt remains';
        is $db->query(<<'SQL', $id)->array, ['succeeded', 1, $ticket->{generation}, $claim->{fence}, 1],
SELECT status, attempts, generation, fence, (completed_at IS NOT NULL)::int
FROM lifecycle_operations WHERE id = ?
SQL
            'recovery completes the original attempt without advancing its generation or fence';
        is $state->($vm), 'stopped', 'the managed instance matches the provider state';
        is $db->query(<<'SQL', $id)->arrays->to_array, [['succeeded']], 'one terminal transition was audited';
SELECT event FROM lifecycle_audit WHERE operation_id = ? AND event IN ('succeeded', 'failed')
SQL
    };

    subtest 'a locked node does not hide independent expired work' => sub {
        my $other_node = $resources->register_node({
            name => 'recovery-host', total => {vcpu => 2, memory_mib => 20, disk_mib => 20},
        })->{data}{id} or die "Independent recovery node registration failed\n";
        my @expired;
        for my $host ($node, $other_node) {
            my $name = $host eq $node ? 'recovery-older' : 'recovery-independent';
            my $accepted = $op->('provision', $name, undef, {%$input, node_id => $host, name => $name})->{data}
                or die "Recovery provision was not accepted\n";
            my $id = $accepted->{operation_id};
            my $ticket = deliver($work, $id);
            my $claim = $work->claim_job($id, $ticket->{generation})->{data}
                or die "Recovery fixture worker could not claim its job\n";
            $provider->apply($claim)->{data} or die "Recovery fixture provider did not commit a receipt\n";
            push @expired, $id;
        }
        my ($older, $independent) = @expired;
        $pg->db->query(<<'SQL', $older, $older, $independent);
UPDATE lifecycle_operations
SET worker_until = statement_timestamp() - CASE WHEN id = ? THEN interval '20 seconds' ELSE interval '10 seconds' END
WHERE id IN (?, ?)
SQL

        # Keep the oldest node row locked in a separate connection until the
        # first recovery returns. Previously the candidate always hit lock_timeout.
        my $locker = $pg->db;
        my $guard = $locker->begin;
        $locker->query('SELECT id FROM nodes WHERE id = ? FOR UPDATE', $node);
        my (undef, $recovery) = services(ComputeHub::Test::Postgres::pg_for($settings, $schema));
        $recovery->lock_timeout_ms(500);
        my $result = $recovery->recover_expired;
        my $older_status = $status->($older)->{status};
        $guard->commit;

        is $result, {data => {status => 'succeeded', id => $independent}},
            'recovery commits the unlocked operation before the oldest node is released';
        is $older_status, 'running', 'the locked operation remains recoverable';
        is $recovery->recover_expired, {data => {status => 'succeeded', id => $older}},
            'the oldest operation recovers once its node lock is released';
    };

    my $block = $op->('provision', 'blocked', undef, $input)->{data};
    my $blocked_id = $block->{operation_id};
    my $obsolete;
    for (1 .. 3) {
        due($pg, $blocked_id);
        $obsolete = deliver($work, $blocked_id);
    }
    due($pg, $blocked_id);
    is $work->claim_delivery->{data}{code}, 'delivery_blocked', 'three uncertain deliveries stop automatic dispatch';
    is [$status->($blocked_id)->@{qw(status attempts error_code)}], ['pending', 0, 'delivery_blocked'],
        'blocked delivery is visible and spends no provider attempts';
    is $work->rearm($provision), {error => 'delivery_not_blocked'}, 'completed operations cannot be rearmed';
    is $work->rearm($blocked_id), {}, 'operator rearms one blocked operation';
    is $work->rearm($blocked_id), {error => 'delivery_not_blocked'}, 'rearm is guarded against accidental repetition';
    is $work->claim_job($blocked_id, $obsolete->{generation}), {}, 'pre-recovery generations are fenced out';
    my $permanent = ComputeHub::Provider::Simulator->new(database => $provider->database,
        fault => sub ($operation) { return 'permanent' });
    $run->($blocked_id, $permanent);
    is [$status->($blocked_id)->@{qw(status attempts)}, $state->($block->{instance_id})],
        ['failed', 1, 'released'], 'definitive provision failure releases confirmed absent VM';

    my @conflicting = race($pg, $schema, 'SELECT id FROM nodes WHERE id = ? FOR UPDATE', $node,
        map {
            my $payload = {%$input, name => "conflict-$_"};
            sub ($api, @) { return $api->submit('provision', 'concurrent-conflict', undef, $payload, $request) }
        } ('a', 'b'),
    );
    is scalar(grep { $_->{data} } @conflicting), 1, 'concurrent different requests persist one operation per key';
    is scalar(grep { ($_->{error} // '') eq 'idempotency_conflict' } @conflicting), 1,
        'the concurrent different request cannot adopt the winning key';
});

done_testing;
