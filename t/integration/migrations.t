use v5.42;
use lib 't/lib';
use Test2::V0;
use ComputeHub::Test::Postgres;

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

sub sqlstate ($db, $sql, @args) {
    return '' if eval { $db->query($sql, @args); 1 };
    return $db->dbh->state // '';
}

ComputeHub::Test::Postgres::with_schemas($settings, 2, sub ($first, $second) {
    my $first_pg = ComputeHub::Test::Postgres::pg_for($settings, $first);
    my $second_pg = ComputeHub::Test::Postgres::pg_for($settings, $second);
    my $one = $first_pg->migrations->name('computehub')->from_file('migrations/schema.sql');
    my $two = $second_pg->migrations->name('computehub')->from_file('migrations/schema.sql');

    $one->migrate(1);
    is $one->active, 1, 'first schema can start on Resource Model';
    is $two->active, 0, 'another schema has its own migration history';
    $two->migrate;
    is $two->active, 2, 'same migration name independently reaches lifecycle in the second schema';

    my $db = $first_pg->db;
    my $node = $db->query('INSERT INTO nodes (name, vcpu, memory_mib, disk_mib) VALUES (?, 2, 2, 2) RETURNING id',
        'test-node')->array->[0];
    is sqlstate($db, 'INSERT INTO nodes (name, vcpu, memory_mib, disk_mib) VALUES (?, 0, 2, 2)', 'invalid'),
        '23514', 'database rejects non-positive quantities';
    is sqlstate($db, 'INSERT INTO nodes (name, vcpu, memory_mib, disk_mib) VALUES (?, 1, 2, 2)', ' test-node '),
        '23514', 'database rejects untrimmed names';
    is sqlstate($db, 'INSERT INTO nodes (name, vcpu, memory_mib, disk_mib) VALUES (?, 1, 2, 2)', 'test-node'),
        '23505', 'node names are unique';

    my $id = 'ee67f469-6df3-4a1b-a3ec-c817cc0ea3a0';
    my $next = 'acf5fdfd-a675-4c97-b503-4c355fe9e858';
    my $insert = 'INSERT INTO instances (id, node_id, name, vcpu, memory_mib, disk_mib) VALUES (?, ?, ?, 1, 1, 1)';
    is sqlstate($db, $insert, $id, $next, 'vm-a'), '23503', 'a reservation requires an existing node';
    is sqlstate($db, $insert, $id, $node, undef), '23502', 'a reservation requires a name';
    $db->query($insert, $id, $node, 'vm-a');
    $one->migrate->migrate;
    is $one->active, 2, 'upgrading a populated Resource Model works and is repeatable';
    is $db->query('SELECT kind, state, name FROM instances WHERE id = ?', $id)->hash,
        {kind => 'standalone', state => 'reserved', name => 'vm-a'}, 'upgrade preserves the standalone reservation';
    is sqlstate($db, "UPDATE instances SET state = 'running' WHERE id = ?", $id), '23514',
        'standalone rows cannot have managed states';
    is sqlstate($db, $insert, $next, $node, 'vm-a'), '23505', 'held name is unique';
    is sqlstate($db, 'UPDATE instances SET released_at = now() WHERE id = ?', $id),
        '23514', 'release timestamp is coupled to state';
    $db->query("UPDATE instances SET state = 'released', released_at = now() WHERE id = ?", $id);
    is sqlstate($db, $insert, $id, $node, 'different'), '23505', 'released UUID remains permanently unique';
    is sqlstate($db, $insert, $next, $node, 'vm-a'), '', 'released name can be reused by a new UUID';
    # PostgreSQL versions can report the RESTRICT-specific code for this FK.
    like sqlstate($db, 'DELETE FROM nodes WHERE id = ?', $node), qr/\A(?:23001|23503)\z/, 'node history blocks deletion';
    is $db->query('SELECT count(*)::int FROM instances WHERE node_id = ?', $node)->array->[0], 2,
        'blocked deletion preserves both released and held history';
    is $second_pg->db->query('SELECT count(*) FROM instances')->array->[0], 0, 'schemas isolate application data';

    subtest 'one pending or running operation per instance' => sub {
        my $instance = '2ce87b47-a90a-42d5-afb6-6932a13ec6de';
        my $first = 'b243bbfd-5c57-43c7-b426-a087bab00c9b';
        my $second = 'b4a1d876-d148-4141-817f-d405cb636ebc';
        $db->query(<<'SQL', $instance, $node);
INSERT INTO instances (id, node_id, name, vcpu, memory_mib, disk_mib, kind, state)
VALUES (?, ?, 'active-operation-test', 1, 1, 1, 'managed', 'stopped')
SQL

        my $insert_pending = <<'SQL';
INSERT INTO lifecycle_operations (id, instance_id, action, prior_state, request_id)
VALUES (?, ?, 'start', 'stopped', 'active-operation-test')
SQL
        my $insert_running = <<'SQL';
INSERT INTO lifecycle_operations (id, instance_id, action, prior_state, request_id, status, attempts, fence, worker_until)
VALUES (?, ?, 'start', 'stopped', 'active-operation-test', 'running', 1, 1, clock_timestamp() + interval '15 seconds')
SQL
        my $expect_conflict = sub ($sql, $description) {
            # Roll back each probe independently, including unexpected success,
            # so one accepted duplicate cannot mask a later probe with its UUID.
            my $probe = $db->begin;
            my $state = sqlstate($db, $sql, $second, $instance);
            # PostgreSQL's diagnostic identifies the index independently of
            # localized error text. Read it before another SQL statement runs.
            my $constraint = $state eq '23505' ? $db->dbh->pg_error_field('constraint') : undef;
            is [$state, $constraint], ['23505', 'lifecycle_one_active_operation'], $description;
        };
        $db->query($insert_pending, $first, $instance);
        $expect_conflict->($insert_pending, 'an existing pending row excludes another pending row');
        $expect_conflict->($insert_running, 'an existing pending row excludes a running row');
        $db->query(<<'SQL', $first);
UPDATE lifecycle_operations SET status = 'running', attempts = 1, fence = 1,
    worker_until = clock_timestamp() + interval '15 seconds' WHERE id = ?
SQL
        $expect_conflict->($insert_pending, 'an existing running row excludes a pending row');
        $expect_conflict->($insert_running, 'an existing running row excludes another running row');

        # Once the lease is cleared and completion recorded, the first row
        # remains valid history and releases its slot in the partial index.
        $db->query(<<'SQL', $first);
UPDATE lifecycle_operations SET status = 'succeeded', worker_until = NULL,
    completed_at = clock_timestamp() WHERE id = ?
SQL
        is sqlstate($db, $insert_pending, $second, $instance), '', 'a new pending row can use the released slot';
        is $db->query('SELECT id, status FROM lifecycle_operations WHERE instance_id = ? ORDER BY id', $instance)
            ->arrays->to_array, [[$first, 'succeeded'], [$second, 'pending']], 'terminal history coexists with active work';
    };
});

done_testing;
