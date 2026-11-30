use v5.42;
use Test2::V0;
use ComputeHub::Service::Resources;

{
    package Local::ResourceDB;
    use v5.42;
    use Mojo::Base -base;
    has calls => sub { [] };
    has rows => sub { [] };
    has errors => sub { {} };
    has sqlstate => '';
    has server_state => '';
    has constraint => '';
    sub pg ($self) { $self }
    sub db ($self) { $self }
    sub dbh ($self) { $self }
    sub state ($self) { $self->sqlstate }
    sub pg_error_field ($self, $key) { $key eq 'state' ? $self->server_state : $self->constraint }
    sub disconnect ($self) { push @{$self->calls}, 'disconnect'; 1 }
    sub begin_work ($self) { $self->_record('BEGIN'); $self->{AutoCommit} = 0; 1 }
    sub commit ($self) { $self->_record('COMMIT'); $self->{AutoCommit} = 1; 1 }
    sub rollback ($self) { $self->_record('ROLLBACK'); $self->{AutoCommit} = 1; 1 }
    sub query ($self, $sql, @bind) {
        $self->_record($sql);
        return Local::ResourceRows->new(rows => $self->rows);
    }
    sub _record ($self, $action) {
        push @{$self->calls}, $action;
        if (my $error = $self->errors->{$action} // ($action =~ /\A(?:INSERT|WITH|SELECT)/ ? $self->errors->{DATA} : undef)) {
            $self->sqlstate($error->[0])->server_state($error->[1])->constraint($error->[2] // '');
            die "this synthetic driver detail must remain private\n";
        }
        return 1;
    }
}

{
    package Local::ResourceRows;
    use v5.42;
    use Mojo::Base -base;
    has 'rows';
    sub hash ($self) { $self->rows->[0] }
    sub hashes ($self) { $self }
    sub to_array ($self) { $self->rows }
}

my $id = 'd6c5892d-1a14-40e1-b401-ec459a336ab3';
my $row = {
    id => $id, name => 'test', availability => 'active', created_at => '2026-11-26T10:00:00Z',
    vcpu => 2147483647, memory_mib => 16384, disk_mib => 20480,
    allocated_vcpu => '2147483646', allocated_memory_mib => '4096', allocated_disk_mib => '20480',
};
my $db = Local::ResourceDB->new(rows => [$row]);
my $resource = ComputeHub::Service::Resources->new(database => $db);
my $page = $resource->list_nodes({limit => 2});
is $page->{data}{items}[0]{available}, {vcpu => 1, memory_mib => 12288, disk_mib => 0},
    'projected capacities use exact bounded integer values';
is scalar(grep { /\A(?:WITH|SELECT)/ } $db->calls->@*), 1, 'page usage needs one SELECT';
is [@{$db->calls}[0 .. 3]], [
    'BEGIN', 'SET TRANSACTION ISOLATION LEVEL READ COMMITTED',
    'SET LOCAL statement_timeout = 2000', 'SET LOCAL lock_timeout = 1000',
], 'timeouts are local to the resource transaction';
is $db->calls->[-1], 'COMMIT', 'successful read closes its transaction';

my $empty = Local::ResourceDB->new;
my $missing = ComputeHub::Service::Resources->new(database => $empty)->get_node($id);
is ref($missing), 'HASH', 'domain failures have the public service result type';
is $missing, {error => 'not_found'}, 'domain failures retain their public code';
is $empty->calls->[-1], 'ROLLBACK', 'not-found read closes its transaction';

my $draft_reservation = {
    id => $id, node_id => $id, name => 'vm', resources => {vcpu => 1, memory_mib => 2, disk_mib => 3},
};
my $held_db = Local::ResourceDB->new(rows => [{
    id => $id, node_id => $id, name => 'vm', kind => 'standalone', state => 'reserved', released_at => undef,
    created_at => '2026-11-26T10:00:00Z', vcpu => 1, memory_mib => 2, disk_mib => 3,
}]);
my $holder = ComputeHub::Service::Resources->new(database => $held_db);
is $holder->create_reservation($draft_reservation)->{created}, 0, 'existing reservation replays without inserting';
is $holder->create_reservation({%$draft_reservation, name => 'new-name'}),
    {error => 'reservation_id_conflict'}, 'changed request uses a plain service conflict result';
$held_db->rows->[0]{released_at} = '2026-11-26T10:01:00Z';
is $holder->create_reservation($draft_reservation), {error => 'reservation_released'},
    'released UUID uses the public conflict result';

my $draft = {name => 'test', total => {vcpu => 2, memory_mib => 4, disk_mib => 8}};
my @cases = (
    ['lock timeout', DATA => ['55P03', '55P03'], 'db_busy', 'ROLLBACK'],
    ['statement timeout', DATA => ['57014', '57014'], 'db_busy', 'ROLLBACK'],
    ['deadlock', DATA => ['40P01', '40P01'], 'db_busy', 'ROLLBACK'],
    ['known commit rejection', COMMIT => ['40001', '40001'], 'db_busy', 'disconnect'],
    ['commit transport error', COMMIT => ['08006', ''], 'write_outcome_unknown', 'disconnect'],
    ['unknown commit without a SQLSTATE', COMMIT => ['', ''], 'write_outcome_unknown', 'disconnect'],
    ['connection failure before commit', DATA => ['08006', ''], 'db_unavailable', 'ROLLBACK'],
    ['node name conflict', DATA => ['23505', '23505', 'nodes_name_unique'], 'name_conflict', 'ROLLBACK'],
    ['unexpected constraint', DATA => ['23505', '23505', 'unexpected_index'], 'internal_error', 'ROLLBACK'],
);
for my $case (@cases) {
    my ($label, $phase, $failure, $expected, $last) = @$case;
    my $broken = Local::ResourceDB->new(rows => [$row], errors => {$phase => $failure});
    is ComputeHub::Service::Resources->new(database => $broken)->register_node($draft),
        {error => $expected}, "$label reports a sanitized result";
    is $broken->calls->[-1], $last, "$label closes the transaction or disconnects";
}

my $rollback_error = Local::ResourceDB->new(errors => {
    DATA => ['57014', '57014'], ROLLBACK => ['08006', ''],
});
is ComputeHub::Service::Resources->new(database => $rollback_error)->register_node($draft),
    {error => 'db_busy'}, 'captures the server SQLSTATE before cleanup';
is $rollback_error->calls->[-1], 'disconnect', 'failed rollback discards the connection';
ok $rollback_error->{private_mojo_no_reuse}, 'a failed handle cannot be cached even if disconnect fails';

done_testing;
