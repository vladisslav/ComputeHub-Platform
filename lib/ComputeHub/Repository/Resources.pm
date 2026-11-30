package ComputeHub::Repository::Resources;
use v5.42;

my $created = q{to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS created_at};
my $released = q{to_char(released_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS released_at};
my $node_fields = "id, name, availability, vcpu, memory_mib, disk_mib, $created";
my $reservation_fields = "id, node_id, name, kind, state, vcpu, memory_mib, disk_mib, $created, $released";

# Both record kinds share this held-capacity predicate. The lateral aggregate
# lets node details and paginated totals use the same statement snapshot.
my $usage = <<'SQL';
LEFT JOIN LATERAL (
    SELECT COALESCE(SUM(i.vcpu::numeric), 0) AS allocated_vcpu,
           COALESCE(SUM(i.memory_mib::numeric), 0) AS allocated_memory_mib,
           COALESCE(SUM(i.disk_mib::numeric), 0) AS allocated_disk_mib
    FROM instances i
    WHERE i.node_id = n.id AND i.released_at IS NULL
) a ON true
SQL

sub register_node ($db, $name, $total) {
    my $sql = <<SQL;
INSERT INTO nodes (name, vcpu, memory_mib, disk_mib)
VALUES (?, ?, ?, ?)
RETURNING $node_fields
SQL
    return $db->query($sql, $name, @$total{qw(vcpu memory_mib disk_mib)})->hash;
}

sub list_nodes ($db, $limit, $after) {
    my $where = defined $after ? 'WHERE id > ?' : '';
    my @args = defined $after ? ($after, $limit) : ($limit);
    my $sql = <<SQL;
WITH page AS (
    SELECT * FROM nodes $where ORDER BY id LIMIT ?
)
SELECT $node_fields, a.* FROM page n $usage
ORDER BY n.id
SQL
    return $db->query($sql, @args)->hashes->to_array;
}

sub get_node ($db, $id) {
    my $sql = "SELECT $node_fields, a.* FROM nodes n $usage WHERE n.id = ?";
    return $db->query($sql, $id)->hash;
}

sub lock_node ($db, $id) {
    return $db->query('SELECT availability FROM nodes WHERE id = ? FOR UPDATE', $id)->hash;
}

sub set_availability ($db, $id, $availability) {
    $db->query('UPDATE nodes SET availability = ? WHERE id = ?', $availability, $id);
}

# Call after locking the node in the same transaction. A separate statement
# gets a fresh READ COMMITTED snapshot after any competing writer commits.
sub fits ($db, $node_id, $resources) {
    my $sql = <<SQL;
SELECT CASE WHEN ?::numeric <= n.vcpu::numeric - a.allocated_vcpu
             AND ?::numeric <= n.memory_mib::numeric - a.allocated_memory_mib
             AND ?::numeric <= n.disk_mib::numeric - a.allocated_disk_mib
            THEN 1 ELSE 0 END AS fits
FROM nodes n $usage WHERE n.id = ?
SQL
    return $db->query($sql, @$resources{qw(vcpu memory_mib disk_mib)}, $node_id)->hash->{fits};
}

sub list_reservations ($db, $limit, $filters, $kind = 'standalone') {
    my @conditions = ('kind = ?');
    my @args = ($kind);
    for my $field (qw(node_id name after)) {
        next unless defined $filters->{$field};
        push @conditions, $field eq 'after' ? 'id > ?' : "$field = ?";
        push @args, $filters->{$field};
    }
    my $where = join ' AND ', @conditions;
    my $sql = "SELECT $reservation_fields FROM instances WHERE $where ORDER BY id LIMIT ?";
    return $db->query($sql, @args, $limit)->hashes->to_array;
}

sub get_reservation ($db, $id) {
    return $db->query("SELECT $reservation_fields FROM instances WHERE id = ?", $id)->hash;
}

sub held_name ($db, $node_id, $name) {
    return $db->query('SELECT 1 FROM instances WHERE node_id = ? AND name = ? AND released_at IS NULL',
        $node_id, $name)->hash;
}

sub create_reservation ($db, $input) {
    my $sql = <<SQL;
INSERT INTO instances (id, node_id, name, vcpu, memory_mib, disk_mib)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT (id) DO NOTHING
RETURNING $reservation_fields
SQL
    return $db->query($sql, @$input{qw(id node_id name)}, @{$input->{resources}}{qw(vcpu memory_mib disk_mib)})->hash;
}

sub release_reservation ($db, $id) {
    $db->query(q{UPDATE instances SET state = 'released', released_at = now()
        WHERE id = ? AND kind = 'standalone' AND released_at IS NULL}, $id);
}

sub reservation_view ($row) {
    my %view = map { ($_ => $row->{$_}) } qw(id node_id name state created_at released_at);
    $view{resources} = {map { ($_ => 0 + $row->{$_}) } qw(vcpu memory_mib disk_mib)};
    return \%view;
}

1;

=head1 NAME

ComputeHub::Repository::Resources - node and allocation SQL

=head1 TRANSACTION CONTRACT

Methods taking C<$db> use the caller's Mojo::Pg connection. Changes to node
availability or held capacity must be serialized on the node row.

=head2 register_node($db, $name, $total), set_availability($db, $id, $availability)

Insert and return a node row with the supplied capacity, or update the
admission state of an already locked node.

=head2 list_nodes($db, $limit, $after), get_node($db, $id)

Return UUID-ordered node rows past the optional cursor, or one node row
by UUID. Both include the aggregate held capacity.

=head2 lock_node($db, $id), fits($db, $node_id, $resources)

Lock the node and return its availability row, or undef if absent. After
acquiring the lock, call C<fits> to check all dimensions using the current
held-capacity aggregate.

=head2 list_reservations($db, $limit, $filters, $kind), get_reservation($db, $id)

Return ordered reservation rows with optional C<node_id>, C<name> and
C<after> filters, or fetch one row by UUID. The list defaults to standalone
rows. The caller checks ownership on a single-row lookup.

=head2 held_name($db, $node_id, $name)

Return a row if either type of allocation currently holds the name on
the node, or undef.

=head2 create_reservation($db, $input), release_reservation($db, $id)

Insert a standalone allocation and return its row, or undef on UUID
conflict. Release marks an existing held standalone row released.
Both require the node lock.

=head2 reservation_view($row)

Project a repository row into the API view, with numeric resource counts.

=cut
