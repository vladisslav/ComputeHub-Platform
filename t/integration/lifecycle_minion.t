use v5.42;
use lib 't/lib';
use Test2::V0;
use Test::Mojo;
use ComputeHub;
use ComputeHub::Lifecycle::Dispatcher;
use ComputeHub::Lifecycle::Queue;
use ComputeHub::Lifecycle::Worker;
use ComputeHub::Provider::Simulator;
use ComputeHub::Service::Lifecycle;
use ComputeHub::Service::Resources;
use ComputeHub::Service::Work;
use ComputeHub::Test::Postgres;

plan skip_all => 'Set COMPUTEHUB_RUN_PG_TESTS=1 for an authorized isolated PostgreSQL target'
    unless ($ENV{COMPUTEHUB_RUN_PG_TESTS} // '') eq '1';
my $settings = ComputeHub::Test::Postgres::test_settings(\%ENV);

ComputeHub::Test::Postgres::with_schemas($settings, 1, sub ($schema) {
    my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    $pg->migrations->name('computehub')->from_file('migrations/schema.sql')->migrate;
    my $database = ComputeHub::Database->new(pg => $pg);
    my $lifecycle = ComputeHub::Service::Lifecycle->new(database => $database);
    my $work = ComputeHub::Service::Work->new(database => $database);
    my $provider = ComputeHub::Provider::Simulator->new(database => $database);
    is $work->diagnostics->{data}{workers}, undef, 'diagnostics leave an uninitialized queue untouched';
    local $ENV{API_TOKEN} = 'synthetic-minion-metrics-token';
    my $client = Test::Mojo->new(ComputeHub->new(mode => 'test', database => $database));
    my $auth = {Authorization => "Bearer $ENV{API_TOKEN}"};
    $client->get_ok('/metrics' => $auth)->status_is(200)
        ->content_like(qr/^computehub_lifecycle_worker_state\{state="uninitialized"\} 1$/m);
    is $pg->db->query("SELECT to_regclass('minion_workers')")->array->[0], undef,
        'a protected scrape against the real test database does not create Minion tables';
    my $node = ComputeHub::Service::Resources->new(database => $database)->register_node({
        name => 'minion-node', total => {vcpu => 2, memory_mib => 10, disk_mib => 10},
    })->{data}{id};
    my $accepted = $lifecycle->submit('provision', 'minion-once', undef, {
        node_id => $node, name => 'minion-vm', resources => {vcpu => 1, memory_mib => 1, disk_mib => 1},
    }, 'minion-test')->{data};
    my ($instance, $id) = @$accepted{qw(instance_id operation_id)};
    $client->get_ok('/metrics' => $auth)->status_is(200)
        ->content_like(qr/^computehub_lifecycle_pending_deliveries 1$/m);
    my $queue = ComputeHub::Lifecycle::Queue->from_database($database);
    my $before_crash = $work->claim_delivery->{data};
    my $lost_job = $queue->enqueue($id, $before_crash->{generation})->{job_id};
    ok $lost_job, 'Minion accepts a job durably before a lost dispatcher acknowledgement';

    $pg->db->query("UPDATE lifecycle_outbox SET due_at = clock_timestamp() - interval '1 second' WHERE operation_id = ?", $id);
    my $dispatcher = ComputeHub::Lifecycle::Dispatcher->new(
        work => $work, queue => ComputeHub::Lifecycle::Queue->from_database($database),
    );
    is $dispatcher->pass, {data => 1}, 'a restarted dispatcher reissues the durable intent';
    my $job = $pg->db->query('SELECT job_id FROM lifecycle_outbox WHERE operation_id = ?', $id)->array->[0];
    isnt $job, $lost_job, 'the replacement has a distinct Minion job ID';
    $pg->db->query("UPDATE lifecycle_outbox SET due_at = clock_timestamp() - interval '1 second' WHERE operation_id = ?", $id);
    $dispatcher->pass;
    is $pg->db->query('SELECT job_id FROM lifecycle_outbox WHERE operation_id = ?', $id)->array->[0], $job,
        'an intact queued job does not generate another delivery';

    my $worker_queue = ComputeHub::Lifecycle::Queue->from_database($database);
    $worker_queue->register(ComputeHub::Lifecycle::Worker->new(work => $work, provider => $provider));
    $worker_queue->minion->perform_jobs_in_foreground({queues => ['lifecycle']});
    my $completed = $lifecycle->get_operation($id)->{data};
    is [@$completed{qw(status attempts)}, $lifecycle->get_instance($instance)->{data}{state}],
        ['succeeded', 1, 'stopped'], 'only the current Minion job executes the provider';
    is $pg->db->query('SELECT count(*) FROM simulator_receipts WHERE operation_id = ?', $id)->array->[0], 1,
        'duplicate delivery records one effect';
    ok $work->diagnostics->{data}{workers}, 'diagnostics can read initialized Minion worker metadata';
    $client->get_ok('/metrics' => $auth)->status_is(200)
        ->content_like(qr/^computehub_lifecycle_pending_deliveries 0$/m);
});

done_testing;
