package ComputeHub::Repository::Lifecycle;
use v5.42;

# The deferred operation FK permits claiming the unique key before allocation.
# Commit still requires the operation referenced by the winning key to exist.
sub claim_key ($db, $key_hash, $fingerprint) {
    return $db->query(<<'SQL', $key_hash, $fingerprint)->hash;
INSERT INTO lifecycle_requests (key_hash, fingerprint, operation_id)
VALUES (?, ?, gen_random_uuid())
ON CONFLICT (key_hash) DO NOTHING
RETURNING operation_id
SQL
}

sub accepted_request ($db, $key_hash) {
    return $db->query(<<'SQL', $key_hash)->hash;
SELECT r.fingerprint, o.id AS operation_id, o.instance_id
FROM lifecycle_requests r JOIN lifecycle_operations o ON o.id = r.operation_id
WHERE r.key_hash = ?
SQL
}

sub provision ($db, $input) {
    return $db->query(<<'SQL', @$input{qw(node_id name)}, @{$input->{resources}}{qw(vcpu memory_mib disk_mib)})->hash->{id};
INSERT INTO instances (id, node_id, name, vcpu, memory_mib, disk_mib, kind, state)
VALUES (gen_random_uuid(), ?, ?, ?, ?, ?, 'managed', 'provisioning')
RETURNING id
SQL
}

sub lock_instance ($db, $id) {
    return $db->query("SELECT id, node_id, state FROM instances WHERE id = ? AND kind = 'managed' FOR UPDATE", $id)->hash;
}

sub in_progress ($db, $id) {
    return $db->query("SELECT id FROM lifecycle_operations WHERE instance_id = ? AND status IN ('pending', 'running')",
        $id)->hash;
}

sub set_state ($db, $id, $state) {
    $db->query(<<'SQL', $state, $state, $id);
UPDATE instances SET state = ?, released_at = CASE WHEN ? = 'released' THEN clock_timestamp() ELSE NULL END
WHERE id = ? AND kind = 'managed'
SQL
}

sub create_operation ($db, $operation, $id, $action, $prior, $request_id) {
    $db->query(<<'SQL', $operation, $id, $action, $prior, $request_id);
INSERT INTO lifecycle_operations (id, instance_id, action, prior_state, request_id)
VALUES (?, ?, ?, ?, ?)
SQL
}

sub schedule ($db, $operation, $delay_seconds = 0) {
    $db->query(<<'SQL', $operation, $delay_seconds);
INSERT INTO lifecycle_outbox (operation_id, due_at)
VALUES (?, clock_timestamp() + ? * interval '1 second')
SQL
}

sub audit ($db, $operation, $event, $code = undef) {
    $db->query('INSERT INTO lifecycle_audit (operation_id, event, code) VALUES (?, ?, ?)', $operation, $event, $code);
}

sub operation_view ($db, $id) {
    return $db->query(<<'SQL', $id)->hash;
SELECT id, instance_id, action, status, attempts, error_code,
       to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS created_at,
       to_char(updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS updated_at,
       to_char(completed_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS completed_at
FROM lifecycle_operations WHERE id = ?
SQL
}

1;

=head1 NAME

ComputeHub::Repository::Lifecycle - SQL helpers for lifecycle acceptance

=head1 TRANSACTION CONTRACT

Every method receives the caller's Mojo::Pg connection as C<$db>. The
service owns commit, rollback and lock ordering.

=head2 claim_key($db, $key_hash, $fingerprint), accepted_request($db, $key_hash)

Reserve an operation UUID for a hashed key or read its accepted request.
The insert returns the UUID in a row, or undef when another request owns
the key. A lookup returns the fingerprint and the accepted operation and
instance UUIDs, or undef.

=head2 provision($db, $input), lock_instance($db, $id), in_progress($db, $id)

Insert a managed allocation and return its UUID, lock and return a managed
instance row, or find its pending or running operation. Provision requires
the caller to have locked the node and checked capacity.

=head2 set_state($db, $id, $state)

Update a managed instance and keep its release timestamp consistent with
its state. Callers releasing capacity must hold the node lock.

=head2 create_operation($db, $operation, $id, $action, $prior, $request_id)

Insert the pending operation for the instance UUID C<$id>, with its prior
state for recovery and its request ID for correlation.

=head2 schedule($db, $operation, $delay_seconds), audit($db, $operation, $event, $code)

Insert a due outbox intent or an audit event in the caller's transaction.
Delay defaults to zero seconds and the audit code defaults to undef.

=head2 operation_view($db, $id)

Return the public operation row for the given UUID, or undef.

=cut
