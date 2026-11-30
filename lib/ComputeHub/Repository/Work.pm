package ComputeHub::Repository::Work;
use v5.42;

sub operation ($db, $id) {
    return $db->query('SELECT * FROM lifecycle_operations WHERE id = ?', $id)->hash;
}

sub lock_operation ($db, $id) {
    return $db->query('SELECT * FROM lifecycle_operations WHERE id = ? FOR UPDATE', $id)->hash;
}

# Use the wall clock after lock acquisition. A transaction that waited for
# a lock must not validate a lease against its earlier start time.
sub live_fence ($db, $id, $fence) {
    return $db->query(<<'SQL', $id, $fence)->array;
SELECT 1 FROM lifecycle_operations
WHERE id = ? AND fence = ? AND status = 'running' AND worker_until > clock_timestamp()
SQL
}

# Pick the oldest expired operation whose node can be locked in this transaction.
# Instance and operation locks follow in the service, where the fence is rechecked.
sub expired_worker ($db) {
    return $db->query(<<'SQL')->hash;
SELECT o.id
FROM lifecycle_operations o JOIN instances i ON i.id = o.instance_id JOIN nodes n ON n.id = i.node_id
WHERE o.status = 'running' AND o.worker_until <= statement_timestamp()
ORDER BY o.worker_until, o.id LIMIT 1 FOR UPDATE OF n SKIP LOCKED
SQL
}

# Lock only the operation row. It serializes outbox changes, and SKIP LOCKED
# lets concurrent dispatchers look past work already being handled.
sub next_delivery ($db) {
    return $db->query(<<'SQL')->hash;
SELECT o.id
FROM lifecycle_outbox b JOIN lifecycle_operations o ON o.id = b.operation_id
WHERE b.state <> 'blocked' AND b.due_at <= statement_timestamp() AND o.status = 'pending'
ORDER BY b.due_at, o.id LIMIT 1 FOR UPDATE OF o SKIP LOCKED
SQL
}

sub delivery ($db, $id) {
    return $db->query(<<'SQL', $id)->hash;
SELECT state, job_id, deliveries, dispatch_token,
       CASE WHEN due_at <= clock_timestamp() THEN 1 ELSE 0 END AS due_now
FROM lifecycle_outbox WHERE operation_id = ?
SQL
}

sub advance_delivery ($db, $id, $code = undef) {
    return $db->query(<<'SQL', $code, $id)->hash->{generation};
UPDATE lifecycle_operations SET generation = generation + 1, error_code = ?, updated_at = clock_timestamp()
WHERE id = ? RETURNING generation
SQL
}

sub start_dispatch ($db, $id, $seconds) {
    return $db->query(<<'SQL', $seconds, $id)->hash->{dispatch_token};
UPDATE lifecycle_outbox
SET state = 'dispatching', dispatch_token = gen_random_uuid(), deliveries = deliveries + 1,
    due_at = clock_timestamp() + ?::int * interval '1 second', job_id = NULL
WHERE operation_id = ? RETURNING dispatch_token
SQL
}

sub schedule_probe ($db, $id, $seconds) {
    $db->query(<<'SQL', $seconds, $id);
UPDATE lifecycle_outbox SET due_at = clock_timestamp() + ?::int * interval '1 second' WHERE operation_id = ?
SQL
}

sub acknowledge ($db, $id, $job, $seconds) {
    $db->query(<<'SQL', $job, $seconds, $id);
UPDATE lifecycle_outbox SET state = 'queued', job_id = ?, dispatch_token = NULL,
    due_at = clock_timestamp() + ?::int * interval '1 second' WHERE operation_id = ?
SQL
}

sub ready_delivery ($db, $id, $count, $seconds = 0) {
    $db->query(<<'SQL', $count, $seconds, $id);
UPDATE lifecycle_outbox SET state = 'ready', deliveries = ?, dispatch_token = NULL, job_id = NULL,
    due_at = clock_timestamp() + ?::int * interval '1 second' WHERE operation_id = ?
SQL
}

sub block_delivery ($db, $id) {
    $db->query(<<'SQL', $id);
UPDATE lifecycle_outbox SET state = 'blocked', dispatch_token = NULL, job_id = NULL WHERE operation_id = ?
SQL
    $db->query(<<'SQL', $id);
UPDATE lifecycle_operations SET error_code = 'delivery_blocked', updated_at = clock_timestamp() WHERE id = ?
SQL
}

# The caller holds the operation lock. The lease, new fence and removal of
# the outbox intent must commit together to leave one durable recovery path.
sub claim_worker ($db, $id, $seconds) {
    my $row = $db->query(<<'SQL', $seconds, $id)->hash;
UPDATE lifecycle_operations
SET status = 'running', attempts = attempts + 1, fence = fence + 1, error_code = NULL,
    worker_until = clock_timestamp() + ?::int * interval '1 second', updated_at = clock_timestamp()
WHERE id = ? RETURNING id, instance_id, action, attempts, fence
SQL
    $db->query('DELETE FROM lifecycle_outbox WHERE operation_id = ?', $id);
    return $row;
}

sub retry_worker ($db, $id, $code) {
    $db->query(<<'SQL', $code, $id);
UPDATE lifecycle_operations SET status = 'pending', generation = generation + 1, error_code = ?,
    worker_until = NULL, updated_at = clock_timestamp() WHERE id = ?
SQL
}

sub finish_worker ($db, $id, $status, $code) {
    $db->query(<<'SQL', $status, $code, $id);
UPDATE lifecycle_operations SET status = ?, error_code = ?, worker_until = NULL,
    completed_at = clock_timestamp(), updated_at = clock_timestamp() WHERE id = ?
SQL
}

sub receipt ($db, $id) {
    return $db->query('SELECT state FROM simulator_receipts WHERE operation_id = ?', $id)->hash;
}

# Read diagnostic counts from a single transaction's snapshot. The CLI may
# also request a bounded sample of blocked operation IDs for recovery.
sub diagnostics ($db, $show_blocked_operations = 1) {
    my $data = $db->query(<<'SQL')->hash;
SELECT count(*) FILTER (WHERE state <> 'blocked')::integer AS pending_deliveries,
       count(*) FILTER (WHERE state = 'blocked')::integer AS blocked_deliveries,
       COALESCE(EXTRACT(epoch FROM now() - MIN(due_at) FILTER (
           WHERE state <> 'blocked' AND due_at <= now()))::integer, 0) AS oldest_due_seconds,
       (SELECT count(*)::integer FROM lifecycle_operations
        WHERE status = 'running' AND worker_until <= now()) AS expired_worker_leases
FROM lifecycle_outbox
SQL
    if ($show_blocked_operations) {
        $data->{blocked_operations} = $db->query(<<'SQL')->arrays->map(sub { $_->[0] })->to_array;
SELECT operation_id FROM lifecycle_outbox WHERE state = 'blocked' ORDER BY operation_id LIMIT 20
SQL
    }

    # Group unknown stored codes together so label cardinality stays bounded.
    $data->{operations} = $db->query(<<'SQL')->hashes->to_array;
SELECT action, status,
       CASE WHEN error_code IS NULL THEN 'none'
            WHEN error_code IN ('delivery_blocked', 'provider_temporarily_unavailable',
                                'provider_rejected', 'provider_outcome_unknown') THEN error_code
            ELSE 'other' END AS code,
       count(*) AS count
FROM lifecycle_operations
GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
SQL

    # Inspect Minion's tables directly. Instantiating its backend can migrate them.
    my ($has_workers, $has_jobs) = @{$db->query(<<'SQL')->array};
SELECT (to_regclass('minion_workers') IS NOT NULL)::int, (to_regclass('minion_jobs') IS NOT NULL)::int
SQL
    $data->{workers} = undef;
    $data->{jobs} = [];
    return $data unless $has_workers || $has_jobs;
    die "Incomplete Minion schema\n" unless $has_workers && $has_jobs;

    # Minion heartbeats every 300 seconds. Exactly 360 seconds is still recent.
    my $workers = $data->{workers} = $db->query(<<'SQL', 360)->hash;
SELECT count(*)::integer AS registered,
       count(*) FILTER (WHERE notified >= now() - ?::int * interval '1 second')::integer AS recent_heartbeats,
       to_char(max(notified) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS last_heartbeat_at
FROM minion_workers
WHERE status->'queues' @> '["lifecycle"]'::jsonb
SQL
    $workers->{stale_heartbeats} = $workers->{registered} - $workers->{recent_heartbeats};
    $workers->{state} = $workers->{recent_heartbeats} ? 'available' : $workers->{registered} ? 'unavailable' : 'absent';

    $data->{jobs} = $db->query(<<'SQL')->hashes->to_array;
SELECT state, count(*) AS count FROM minion_jobs WHERE queue = 'lifecycle'
GROUP BY state ORDER BY state
SQL
    return $data;
}

1;

=head1 NAME

ComputeHub::Repository::Work - SQL primitives for outbox and worker state

=head1 TRANSACTION CONTRACT

The work service supplies C<$db> and owns transaction boundaries. The
outbox mutation helpers rely on the operation row lock for atomicity
and validation in the caller.

=head2 operation($db, $id), lock_operation($db, $id), live_fence($db, $id, $fence)

Read or lock an operation row by UUID. After acquiring the required locks,
C<live_fence> returns a row only for the matching running attempt with an
unexpired lease.

=head2 expired_worker($db), next_delivery($db), delivery($db, $id)

Return a candidate operation UUID while locking its node for expired worker
recovery or its operation row for delivery. C<delivery> reads the outbox row
and reports whether it is due on the database clock. Any lookup may return
undef.

=head2 advance_delivery($db, $id, $code), start_dispatch($db, $id, $seconds)

Advance and return a generation with an optional error code, or start an
enqueue lease and return a fresh dispatch token. Starting dispatch counts
a potentially successful enqueue against the delivery budget.

=head2 schedule_probe($db, $id, $seconds), acknowledge($db, $id, $job, $seconds)

Move the probe deadline or record the acknowledged Minion job ID and its
first probe deadline, relative to the database clock.

=head2 ready_delivery($db, $id, $count, $seconds), block_delivery($db, $id)

Reset an outbox row to ready with the supplied count and optional delay,
or mark it blocked and record that reason on the pending operation.

=head2 claim_worker($db, $id, $seconds), retry_worker($db, $id, $code), finish_worker($db, $id, $status, $code)

Convert a handoff into a worker lease and return the worker claim, retire a
failed attempt for retry, or record terminal status and completion time.
The caller schedules a fresh intent or updates instance state and audit as
part of the same transaction.

=head2 receipt($db, $id), diagnostics($db, $show_blocked_operations)

Return a committed simulator receipt by operation UUID, or undef. Read
diagnostic counts and optionally a bounded sample of blocked operation IDs.
Use one repeatable-read transaction for a consistent diagnostics snapshot.

=cut
