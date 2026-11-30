use v5.42;
use lib 't/lib';
use ComputeHub::Service::Resources;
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

{
    package Local::RaceDatabase;
    use v5.42;
    use Mojo::Base 'Mojo::Pg::Database';
    our $after_query;
    sub query ($self, $sql, @args) {
        my $result = $self->SUPER::query($sql, @args);
        $after_query->($sql) if $after_query;
        return $result;
    }
}

my $sequence = 0;
sub resources ($cpu, $ram, $disk) { return {vcpu => $cpu, memory_mib => $ram, disk_mib => $disk} }
sub reservation ($node, $name, $requested) {
    return {id => sprintf('00000000-0000-4000-8000-%012x', ++$sequence),
        node_id => $node, name => $name, resources => $requested};
}
sub register ($service, $name, $total) {
    return $service->register_node({name => $name, total => $total})->{data}{id}
        // die "Could not register test node\n";
}

sub receive ($socket) {
    my $line = readline($socket) // die "Integration race channel closed\n";
    return decode_json($line);
}

sub send_message ($socket, $message) {
    print {$socket} encode_json($message), "\n" or die "Integration race channel write failed\n";
}

sub start_worker ($schema, $run, $hold_when = undef) {
    socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair failed\n";
    $parent->autoflush(1);
    $child->autoflush(1);
    my $pid = fork // die "fork failed\n";
    if (!$pid) {
        close $parent;
        local $SIG{INT} = local $SIG{TERM} = 'DEFAULT';
        local $SIG{ALRM} = sub { _exit(2) };
        alarm 20;
        my $ok = eval {
            my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema)->database_class('Local::RaceDatabase');
            my $backend_pid = $pg->db->pid;
            send_message($child, {backend_pid => $backend_pid});
            receive($child);
            my $held = 0;
            local $Local::RaceDatabase::after_query = sub ($sql) {
                return if !$hold_when || $held || $sql !~ $hold_when;
                $held = 1;
                send_message($child, {holding => 1});
                receive($child);
            };
            my $service = ComputeHub::Service::Resources->new(
                database => ComputeHub::Database->new(pg => $pg),
                statement_timeout_ms => 12_000, lock_timeout_ms => 10_000,
            );
            send_message($child, {result => $run->($service)});
            1;
        };
        _exit($ok ? 0 : 1);
    }
    close $child;
    return {pid => $pid, socket => $parent};
}

sub race ($schema, $observer, $hold_when, $first, $second) {
    local $SIG{ALRM} = sub { die "Integration race deadline expired\n" };
    local $SIG{PIPE} = 'IGNORE';
    alarm 18;
    my (@workers, @results);
    my $ok = eval {
        push @workers, start_worker($schema, $first, $hold_when);
        my $blocker = receive($workers[0]{socket})->{backend_pid};
        send_message($workers[0]{socket}, {start => 1});
        die "First transaction did not reach its lock point\n" unless receive($workers[0]{socket})->{holding};

        push @workers, start_worker($schema, $second);
        my $waiter = receive($workers[1]{socket})->{backend_pid};
        send_message($workers[1]{socket}, {start => 1});
        my $deadline = steady_time + 5;
        my $blocked;
        until ($blocked || steady_time >= $deadline) {
            $blocked = $observer->query(
                'SELECT CASE WHEN ?::integer = ANY (pg_blocking_pids(?::integer)) THEN 1 ELSE 0 END',
                $blocker, $waiter,
            )->array->[0];
            usleep(20_000) unless $blocked;
        }
        die "PostgreSQL did not report the expected blocking relation\n" unless $blocked;
        send_message($workers[0]{socket}, {continue => 1});
        @results = map { receive($_->{socket})->{result} // die "Missing race result\n" } @workers;
        1;
    };
    alarm 0;
    for my $worker (@workers) {
        close $worker->{socket};
        my $pid = $worker->{pid};
        if (waitpid($pid, WNOHANG) == 0) {
            kill 'KILL', $pid unless $ok;
            waitpid($pid, 0);
        }
        $ok = 0 if $? != 0;
    }
    die "PostgreSQL race synchronization failed\n" unless $ok;
    return @results;
}

ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    $pg->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    my $service = ComputeHub::Service::Resources->new(database => ComputeHub::Database->new(pg => $pg));

    my $node = register($service, 'boundary', resources(2147483647, 4, 4));
    my $request = reservation($node, 'vm-a', resources(2147483647, 1, 1));
    my $first = $service->create_reservation($request);
    ok $first->{created}, 'new UUID creates one reservation';
    is $service->create_reservation($request), {data => $first->{data}, created => 0},
        'identical request returns the original representation';
    is $service->get_reservation($request->{id})->{data}, $first->{data}, 'committed write is found by UUID';
    is $service->create_reservation({%$request, resources => resources(1, 1, 1)}),
        {error => 'reservation_id_conflict'}, 'changed parameters conflict';
    is $service->create_reservation(reservation($node, 'other', resources(1, 1, 1))),
        {error => 'insufficient_capacity'}, 'maximum integer reservation does not wrap';
    is $service->get_node($node)->{data}{available}, resources(0, 3, 3), 'usage shows full CPU capacity allocated';
    is $service->set_availability($node, 'disabled')->{data}{availability}, 'disabled', 'disable an allocated node';
    is $service->create_reservation($request), {data => $first->{data}, created => 0}, 'a disabled node permits exact replay';
    is $service->release_reservation($request->{id}), {}, 'release succeeds on a disabled node';
    is $service->release_reservation($request->{id}), {}, 'release is idempotent';
    is $service->get_node($node)->{data}{allocated}, resources(0, 0, 0), 'release removes the allocation';
    is $service->create_reservation($request), {error => 'reservation_released'}, 'released UUID cannot be reused';
    is $service->create_reservation({%$request, name => 'different'}), {error => 'reservation_id_conflict'},
        'changed parameters conflict even after release';
    $service->set_availability($node, 'active');
    ok $service->create_reservation(reservation($node, 'vm-a', resources(1, 1, 1)))->{created},
        'same name can be used under a new ID';
    my $history = $service->list_reservations({node_id => $node, name => 'vm-a', limit => 10})->{data};
    is scalar(@{$history->{items}}), 2, 'name filter returns both held and released history';

    my $before = $service->get_node($node)->{data}{allocated};
    my $aborted = reservation($node, 'aborted', resources(1, 1, 1));
    is $service->_transaction(1, sub ($db) {
        ComputeHub::Repository::Resources::lock_node($db, $node);
        ComputeHub::Repository::Resources::create_reservation($db, $aborted);
        die "Synthetic rollback\n";
    }), {error => 'internal_error'}, 'aborted write returns a sanitized error';
    is $service->get_node($node)->{data}{allocated}, $before, 'rollback preserves usage';
    is $service->get_reservation($aborted->{id}), {error => 'not_found'}, 'rollback removes the attempted row';

    my @baseline = map { $pg->db->query("SHOW $_")->array->[0] } qw(statement_timeout lock_timeout);
    is $service->_transaction(0, sub ($db) {
        return [map { $db->query("SHOW $_")->array->[0] } qw(statement_timeout lock_timeout)];
    }), ['2s', '1s'], 'transaction-local timeout values are active';
    is [map { $pg->db->query("SHOW $_")->array->[0] } qw(statement_timeout lock_timeout)], \@baseline,
        'commit restores pool timeout settings';
    my $short = ComputeHub::Service::Resources->new(
        database => $service->database, statement_timeout_ms => 100, lock_timeout_ms => 100,
    );
    is $short->_transaction(0, sub ($db) { $db->query('SELECT pg_sleep(0.3)'); return {} }),
        {error => 'db_busy'}, 'actual PostgreSQL statement timeout maps to db_busy';
    is [map { $pg->db->query("SHOW $_")->array->[0] } qw(statement_timeout lock_timeout)], \@baseline,
        'rollback after a timeout restores pool settings';
    {
        $short->statement_timeout_ms(1000);
        my $holder = $pg->db;
        my $guard = $holder->begin;
        ComputeHub::Repository::Resources::lock_node($holder, $node);
        is $short->set_availability($node, 'disabled'), {error => 'db_busy'},
            'actual PostgreSQL lock timeout maps to db_busy';
    }
    is $service->get_node($node)->{data}{availability}, 'active', 'timed-out update left the node active';

    $pg->db->query(
        'ALTER TABLE nodes ADD CONSTRAINT resource_test_deferred_unique UNIQUE (availability) DEFERRABLE INITIALLY DEFERRED',
    );
    my $insert_completed;
    my $rejected_commit = $service->_transaction(1, sub ($db) {
        ComputeHub::Repository::Resources::register_node($db, 'deferred-failure', resources(1, 1, 1));
        $insert_completed = 1;
        return {};
    });
    ok $insert_completed, 'deferred uniqueness allows the insert before checking the transaction';
    is $rejected_commit, {error => 'internal_error'}, 'a server rejection during COMMIT is a known outcome';
    is $pg->db->query('SELECT count(*) FROM nodes WHERE name = ?', 'deferred-failure')->array->[0], 0,
        'the rejected transaction left no new node';
    $pg->db->query('ALTER TABLE nodes DROP CONSTRAINT resource_test_deferred_unique');

    my $observer = $pg->db;
    my @capacity_cases = (
        [cpu => resources(1, 2, 2)],
        [ram => resources(2, 1, 2)],
        [disk => resources(2, 2, 1)],
    );
    my $node_lock = qr/FOR UPDATE\z/;
    for my $case (@capacity_cases) {
        my ($component, $capacity) = @$case;
        my $id = register($service, "race-$component", $capacity);
        my $a = reservation($id, 'first', resources(1, 1, 1));
        my $b = reservation($id, 'second', resources(1, 1, 1));
        my ($winner, $loser) = race($schema, $observer, $node_lock,
            sub ($s) { $s->create_reservation($a) }, sub ($s) { $s->create_reservation($b) });
        ok $winner->{created}, "$component lock holder commits";
        is $loser, {error => 'insufficient_capacity'}, "$component competitor sees committed usage";
        is $service->get_node($id)->{data}{allocated}, resources(1, 1, 1), "$component usage stays within capacity";
    }

    for my $reserve_first (1, 0) {
        my $id = register($service, "disable-$reserve_first", resources(2, 2, 2));
        my $candidate = reservation($id, 'vm', resources(1, 1, 1));
        my $reserve = sub ($s) { $s->create_reservation($candidate) };
        my $disable = sub ($s) { $s->set_availability($id, 'disabled') };
        my ($first_result, $second_result) = race($schema, $observer, $node_lock,
            $reserve_first ? ($reserve, $disable) : ($disable, $reserve));
        if ($reserve_first) {
            ok $first_result->{created}, 'reservation that locks first commits';
            is $second_result->{data}{allocated}, resources(1, 1, 1), 'disable preserves the committed reservation';
        } else {
            is $first_result->{data}{availability}, 'disabled', 'disable that locks first commits';
            is $second_result, {error => 'node_disabled'}, 'later reservation observes disabled state';
        }
    }

    my $replay_node = register($service, 'uuid-replay', resources(1, 1, 1));
    my $replay = reservation($replay_node, 'same-request', resources(1, 1, 1));
    my ($created, $replayed) = race($schema, $observer, $node_lock,
        sub ($s) { $s->create_reservation($replay) }, sub ($s) { $s->create_reservation($replay) });
    ok $created->{created}, 'first identical request creates the reservation';
    is $replayed, {data => $created->{data}, created => 0}, 'concurrent exact retry returns the winner without reallocating';
    is $service->get_node($replay_node)->{data}{allocated}, resources(1, 1, 1), 'concurrent replay allocates once';

    my $a = register($service, 'uuid-a', resources(2, 2, 2));
    my $b = register($service, 'uuid-b', resources(2, 2, 2));
    my $proposal = reservation($a, 'same-uuid', resources(1, 1, 1));
    my ($winner, $loser) = race($schema, $observer, qr/\AINSERT INTO instances/,
        sub ($s) { $s->create_reservation($proposal) },
        sub ($s) { $s->create_reservation({%$proposal, node_id => $b}) });
    ok $winner->{created}, 'one primary key wins across different node locks';
    is $loser, {error => 'reservation_id_conflict'}, 'other node reports conflicting UUID parameters';
    is $service->get_node($b)->{data}{allocated}, resources(0, 0, 0), 'UUID loser does not allocate capacity';
});

done_testing;
