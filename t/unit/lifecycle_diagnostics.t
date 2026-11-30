use v5.42;
use Test2::V0;
use Mojo::Collection;
use ComputeHub::Database;
use ComputeHub::Service::Work;

{
    package Local::DiagnosticsPg;
    use v5.42;
    use Mojo::Base -base;
    has initialized => 0;
    has workers => sub { [] };
    has checkouts => 0;
    has read_only => 0;
    has connected => 1;

    sub db ($self) {
        die "Private driver detail\n" unless $self->connected;
        $self->checkouts($self->checkouts + 1);
        return $self;
    }
    sub dbh ($self) { $self }
    sub begin_work ($self) { $self->read_only(0); return 1 }
    sub commit ($self) { 1 }
    sub rollback ($self) { 1 }
    sub disconnect ($self) { 1 }

    sub query ($self, $sql, @args) {
        if ($sql =~ /\ASET TRANSACTION .*READ ONLY/) {
            $self->read_only(1);
            return;
        }
        return if $sql =~ /\ASET /;
        die "Unexpected diagnostic write or missing read-only transaction\n" unless $self->read_only && $sql =~ /\ASELECT /;
        my $result;
        if ($sql =~ /FROM lifecycle_outbox/ && $sql =~ /oldest_due_seconds/) {
            $result = {pending_deliveries => 2, blocked_deliveries => 1, oldest_due_seconds => 7, expired_worker_leases => 0};
        } elsif ($sql =~ /SELECT operation_id FROM lifecycle_outbox/) {
            $result = [['blocked-operation']];
        } elsif ($sql =~ /FROM lifecycle_operations/ && $sql =~ /GROUP BY/) {
            $result = [{action => 'provision', status => 'pending', code => 'none', count => 2}];
        } elsif ($sql =~ /to_regclass/) {
            $result = [($self->initialized) x 2];
        } elsif ($self->initialized && $sql =~ /FROM minion_workers/) {
            die "Unexpected registration predicate\n" unless @args == 1 && $args[0] == 360
                && $sql =~ /notified\s*>=\s*now\(\)\s*-\s*\?::int/ && $sql =~ /status\s*->\s*'queues'\s*\@>\s*'\["lifecycle"\]'/;
            my @lifecycle = grep { grep { $_ eq 'lifecycle' } @{$_->{queues}} } @{$self->workers};
            my @recent = grep { $_->{age} <= $args[0] } @lifecycle;
            $result = {registered => scalar @lifecycle, recent_heartbeats => scalar @recent, last_heartbeat_at => undef};
        } elsif ($self->initialized && $sql =~ /FROM minion_jobs/ && $sql =~ /queue\s*=\s*'lifecycle'/) {
            $result = [{state => 'finished', count => 1}];
        } else {
            die "Unexpected diagnostic query\n";
        }
        return Local::DiagnosticsResult->new(result => $result);
    }
}

{
    package Local::DiagnosticsResult;
    use v5.42;
    use Mojo::Base -base;
    has 'result';
    sub hash ($self) { $self->result }
    sub array ($self) { $self->result }
    sub hashes ($self) { Mojo::Collection->new(@{$self->result}) }
    sub arrays ($self) { Mojo::Collection->new(@{$self->result}) }
}

my $pg = Local::DiagnosticsPg->new;
my $database = ComputeHub::Database->new(pg => $pg);
my $work = ComputeHub::Service::Work->new(database => $database);
my $status = $work->diagnostics->{data};
is $status->{workers}, undef, 'missing Minion tables do not trigger queue initialization';
is $status->{blocked_operations}, ['blocked-operation'], 'the operator command can list individual blocked operations';
is $pg->checkouts, 1, 'all diagnostic queries share one checkout';

$pg->initialized(1);
$pg->workers([{queues => ['default'], age => 1}]);
is $work->diagnostics->{data}{workers}{state}, 'absent', 'registrations for another queue do not count';

my $old = {queues => ['lifecycle'], age => 360.001};
$pg->workers([$old]);
my $workers = $work->diagnostics->{data}{workers};
is [@$workers{qw(state registered recent_heartbeats stale_heartbeats)}], ['unavailable', 1, 0, 1],
    'an age greater than 360 seconds is stale';

$pg->workers([$old, {queues => ['default', 'lifecycle'], age => 360}]);
$workers = $work->diagnostics->{data}{workers};
is [@$workers{qw(state registered recent_heartbeats stale_heartbeats)}], ['available', 2, 1, 1],
    'a worker registered for lifecycle remains recent at exactly 360 seconds';

my $scrape = $work->metrics_p->AWAIT_WAIT;
ref_ok $scrape, 'HASH', 'a successful read-only transaction produces a snapshot';
ok !exists $scrape->{blocked_operations}, 'scrapes leave blocked operation IDs out of the snapshot';
is $scrape->{operations}, [{action => 'provision', status => 'pending', code => 'none', count => 2}],
    'operation counts come from the durable domain data';
is $scrape->{jobs}, [{state => 'finished', count => 1}], 'queue outcome counts use initialized Minion data';
$pg->connected(0);
is $work->metrics_p->AWAIT_WAIT, undef, 'database errors produce an unavailable snapshot';

done_testing;
