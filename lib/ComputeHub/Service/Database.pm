package ComputeHub::Service::Database;
use v5.42;
use Mojo::Base -base;
use Exporter 'import';
use Mojo::Util qw(steady_time);

our @EXPORT_OK = qw(fail);
our $observe_checkout;
use constant FAILURE => 'ComputeHub::Service::Database::Failure';

has 'database';
has statement_timeout_ms => 2000;
has lock_timeout_ms => 1000;

sub _transaction ($self, $writes, $work) {
    local $SIG{__WARN__} = sub { };
    my ($db, $dbh, $result);
    my $phase = 'connect';
    my $ok = eval {
        my $pg = $self->database->pg or fail('db_unavailable');
        $db = $observe_checkout && $pg->isa('Mojo::Pg') ? _observed_checkout($pg) : $pg->db;
        $dbh = $db->dbh;
        $phase = 'begin';
        $dbh->begin_work or die "Could not begin transaction\n";
        $phase = 'work';
        $db->query('SET TRANSACTION ISOLATION LEVEL READ COMMITTED');
        my $statement = _timeout_value($self->statement_timeout_ms);
        my $lock = _timeout_value($self->lock_timeout_ms);
        $db->query("SET LOCAL statement_timeout = $statement");
        $db->query("SET LOCAL lock_timeout = $lock");
        $result = $work->($db);
        $phase = 'commit';
        $dbh->commit or die "Could not commit transaction\n";
        1;
    };
    return $result if $ok;

    my $failure = $@;
    my $state = $dbh ? (eval { $dbh->state } // '') : '';
    my $server_state = $dbh ? (eval { $dbh->pg_error_field('state') } // '') : '';
    my $constraint = $dbh && ($state eq '23505' || $server_state eq '23505')
        ? (eval { $dbh->pg_error_field('constraint') } // '') : '';
    my $rolled_back = $phase eq 'work' && eval { $dbh->rollback && $dbh->{AutoCommit} };
    if ($db && !$rolled_back) {
        # Mojo::Pg must not cache the handle even if disconnect itself fails.
        $dbh->{private_mojo_no_reuse} = 1 if $dbh;
        eval { $db->disconnect };
    }

    return {error => $failure->{error}} if ref $failure eq FAILURE;
    return {error => _database_error($phase, $writes, $state, $server_state, $constraint)};
}

sub _observed_checkout ($pg) {
    # Mojo::Pg emits connection only on a new physical session. The measured
    # checkout includes TLS and setup on cold calls, and the pool ping on reuse.
    my $opened = 0;
    my $listener = $pg->on(connection => sub { $opened = 1 });
    my $started = steady_time;
    my $db = eval { $pg->db };
    my $failure = $@;
    my $duration = steady_time - $started;
    $pg->unsubscribe(connection => $listener);
    $observe_checkout->({checkout_seconds => $duration,
        checkout_state => !$db ? 'failed' : $opened ? 'connected' : 'reused',
        ($db ? (backend_pid => 0 + $db->pid) : ())});
    die $failure unless $db;
    return $db;
}

sub _database_error ($phase, $writes, $state, $server_state, $constraint) {
    $state = $server_state if length $server_state;
    my $unavailable = $state =~ /\A(?:08[A-Z0-9]{3}|57P0[1-3]|53300)\z/;
    if ($phase eq 'commit' && (!$server_state || $unavailable || $state eq '40003')) {
        return $writes ? 'write_outcome_unknown' : 'db_unavailable';
    }
    return 'db_busy' if $state =~ /\A(?:55P03|57014|40P01|40001)\z/;
    return 'db_unavailable' if $phase eq 'connect' || $unavailable;
    return 'name_conflict' if $state eq '23505'
        && ($constraint eq 'nodes_name_unique' || $constraint eq 'instances_held_node_name_unique');
    return 'internal_error';
}

sub _page ($self, $rows, $limit, $project) {
    my @visible = @$rows;
    my $next;
    if (@visible > $limit) {
        pop @visible;
        $next = $visible[-1]{id};
    }
    return {items => [map { $project->($_) } @visible], next_cursor => $next};
}

sub _timeout_value ($value) {
    die "Invalid resource transaction timeout\n" unless $value =~ /\A[1-9][0-9]{0,8}\z/;
    return $value;
}

sub fail ($code) {
    die bless {error => $code}, FAILURE;
}

1;

=head1 NAME

ComputeHub::Service::Database - transaction boundary for domain services

=head1 TRANSACTIONS

Each service call checks out a Mojo::Pg connection and runs its callback in
one READ COMMITTED transaction. Statement and lock timeouts are transaction
local and measured in milliseconds. The callback receives the checked-out
connection and returns the service result. A result is published only after
commit succeeds. Each repository called by the callback shares its transaction.

On failure, the service returns a sanitized C<{error => $code}>. If the
connection cannot be shown to have rolled back cleanly, it is discarded.
A connection failure during COMMIT can leave a write committed with no reply.
The caller gets C<write_outcome_unknown> and must reconcile using the identity
of the original request.

=head1 EXPORTED FUNCTION

=head2 fail($code)

Throw a domain failure to abort the current transaction. The service boundary
rolls back and returns the code in the error envelope.

=cut
