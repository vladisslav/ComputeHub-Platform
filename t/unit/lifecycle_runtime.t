use v5.42;
use Test2::V0;
use ComputeHub::Lifecycle::Dispatcher;
use ComputeHub::Lifecycle::Queue;
use ComputeHub::Lifecycle::Worker;
use ComputeHub::Command::lifecycle_recover;
use ComputeHub::Service::Work;
use Mojo::Log;

{
    package Local::Work;
    use v5.42;
    use Mojo::Base -base;
    has deliveries => sub { [] };
    has acknowledgements => sub { [] };
    has lost_jobs => sub { [] };
    has recovery => sub { [] };
    has recoveries => sub { [] };
    has 'claim';
    has 'finished';
    sub recover_expired ($self) { return shift @{$self->recoveries} // {} }
    sub claim_delivery ($self) { return {data => shift @{$self->deliveries}} }
    sub acknowledge ($self, @args) { push @{$self->acknowledgements}, \@args; return {} }
    sub lost_delivery ($self, $ticket) { push @{$self->lost_jobs}, $ticket; return {} }
    sub claim_job ($self, $id, $generation) { return {data => $self->claim} }
    sub finish_job ($self, $claim, $result) { $self->finished([$claim, $result]); return {} }
    sub rearm ($self, $id) { push @{$self->recovery}, $id; return {} }
}

{
    package Local::Queue;
    use v5.42;
    use Mojo::Base -base;
    has responses => sub { [] };
    sub enqueue ($self, $operation, $generation) {
        return shift @{$self->responses} // die "a private queue error\n";
    }
    sub job_state ($self, $id) { return $id == 4 ? 'inactive' : 'missing' }
}

{
    package Local::Provider;
    use v5.42;
    use Mojo::Base -base;
    has calls => 0;
    sub apply ($self, $claim) {
        $self->calls($self->calls + 1);
        return {data => {kind => 'success', state => 'running'}};
    }
}

my $id = '5f1aa442-a99c-41bf-939e-fcd00a099508';
my $first = {kind => 'enqueue', id => $id, generation => 1};
my $second = {kind => 'enqueue', id => $id, generation => 2};
my $held = {kind => 'probe', id => $id, job_id => 4, generation => 3};
my $lost = {kind => 'probe', id => $id, job_id => 5, generation => 4};
my $work = Local::Work->new(deliveries => [$first, $second, $held, $lost]);
my $queue = Local::Queue->new(responses => [{job_id => 3}]);
my $dispatcher = ComputeHub::Lifecycle::Dispatcher->new(work => $work, queue => $queue);
is $dispatcher->pass, {data => 4}, 'dispatcher processes due intents';
is $work->acknowledgements, [[$first, {job_id => 3}]], 'only confirmed queue results acknowledge a handoff';
is $work->lost_jobs, [$lost], 'only a missing job is eligible for replacement';

my $busy = {error => 'db_busy'};
my $contended = Local::Work->new(deliveries => [$first, $second], recoveries => [$busy, $busy]);
my @events;
my $log = Mojo::Log->new(level => 'info')->unsubscribe('message');
$log->on(message => sub ($logger, $level, $event) { push @events, $event });
my $contended_dispatcher = ComputeHub::Lifecycle::Dispatcher->new(
    work => $contended, queue => Local::Queue->new(responses => [{job_id => 7}, {job_id => 8}]), log => $log,
);
is $contended_dispatcher->pass, {data => 2}, 'a contended recovery does not stop independent deliveries';
is $contended->acknowledgements, [[$first, {job_id => 7}], [$second, {job_id => 8}]],
    'both independent deliveries are acknowledged before retrying recovery';
is $contended_dispatcher->pass, $busy, 'an idle pass still reports that recovery was contended';
my $deferred_event = {event => 'lifecycle.worker_recovery_deferred', code => 'db_busy'};
is \@events, [$deferred_event, $deferred_event], 'each pass reports one deferred recovery';

my $broken = {error => 'db_unavailable'};
my $unavailable = Local::Work->new(deliveries => [$first], recoveries => [$broken]);
is ComputeHub::Lifecycle::Dispatcher->new(work => $unavailable, queue => Local::Queue->new)->pass,
    $broken, 'a database failure stops dispatch';

{
    package Local::Minion;
    use v5.42;
    use Mojo::Base -base;
    has available => 0;
    has submitted => 0;
    has job_rows => sub { [] };
    sub backend ($self) { $self }
    sub pg ($self) { $self }
    sub db ($self) { die "private connection error\n" unless $self->available; return 1 }
    sub enqueue ($self, @) { $self->submitted($self->submitted + 1); return 12 }
    sub list_jobs ($self, $offset, $limit, $filter) {
        return {jobs => [grep { $_->{id} == $filter->{ids}[0] } @{$self->job_rows}]};
    }
}

my $minion = Local::Minion->new;
my $adapter = ComputeHub::Lifecycle::Queue->new(minion => $minion);
is $adapter->enqueue($id, 1), {rejected => 1}, 'an unavailable queue before enqueue is a proven rejection';
is $minion->submitted, 0, 'proven rejection sends no job';
$minion->available(1);
is $adapter->enqueue($id, 1), {job_id => 12}, 'queue availability permits normal enqueue';

$minion->job_rows([
    {id => 4, state => 'inactive', time => 500, started => undef},
    {id => 5, state => 'active', time => 500, started => 440},
    {id => 6, state => 'active', time => 500, started => 439.9},
    {id => 7, state => 'active', time => 500, started => undef},
]);
is $adapter->job_state(4), 'inactive', 'an old queued job can remain in the backlog';
is $adapter->job_state(5), 'active', 'an active job at the visibility boundary keeps its handoff';
is $adapter->job_state(6), 'stalled', 'an active handoff past the pre-claim window can be replaced';
is $adapter->job_state(7), 'active', 'missing timing metadata does not prove a stall';
is $adapter->job_state(8), 'missing', 'an absent job remains eligible for recovery';

my @visible = map { {kind => 'probe', id => $id, job_id => $_, generation => 1} } 4 .. 6;
my $visibility = Local::Work->new(deliveries => \@visible);
my $visibility_dispatcher = ComputeHub::Lifecycle::Dispatcher->new(work => $visibility, queue => $adapter);
is $visibility_dispatcher->pass, {data => 3}, 'dispatcher inspects all due visibility probes';
is $visibility->lost_jobs, [{kind => 'probe', id => $id, job_id => 6, generation => 1}],
    'only the stalled active handoff enters guarded replacement';

my $provider = Local::Provider->new;
my $worker = ComputeHub::Lifecycle::Worker->new(work => $work, provider => $provider);
is $worker->perform($id, 1), {}, 'a stale delivery is acknowledged without a provider call';
is $provider->calls, 0, 'no provider calls before claim';
my $claim = {id => $id, fence => 1};
$work->claim($claim);
$worker->perform($id, 2);
is $work->finished, [$claim, {kind => 'success', state => 'running'}], 'provider result is finalized with the original fence';

{
    package Local::OperatorApp;
    use v5.42;
    use Mojo::Base -base;
    has 'lifecycle_work';
}
my $app = Local::OperatorApp->new(lifecycle_work => $work);
my $command = ComputeHub::Command::lifecycle_recover->new(app => $app);
like dies { $command->run('--operation', 'invalid') }, qr/valid operation UUID/, 'invalid identifiers stop before work';
is $work->recovery, [], 'invalid recovery does not change state';
my $output = '';
{
    open my $stream, '>', \$output or die $!;
    local *STDOUT = $stream;
    $command->run('--operation', $id);
}
is $work->recovery, [$id], 'operator recovery is scoped to one operation';
like $output, qr/rearmed/, 'operator receives confirmation of rearm';

{
    no warnings 'redefine';
    my ($status, $state);
    local *ComputeHub::Repository::Lifecycle::set_state = sub ($db, $instance, $next) { $state = $next };
    local *ComputeHub::Repository::Lifecycle::audit = sub (@) { };
    local *ComputeHub::Repository::Work::finish_worker = sub ($db, $operation, $next, $code) { $status = $next };
    for my $case (
        [start => 'stopped', 'permanent', 'stopped', 'stopped'],
        [stop => 'running', 'permanent', 'running', 'running'],
        [reboot => 'running', 'transient', 'running', 'running'],
        [start => 'stopped', 'permanent', 'released', 'error'],
        [provision => undef, 'permanent', 'running', 'error'],
        [provision => undef, 'unknown', 'released', 'error'],
        [delete => 'running', 'permanent', 'running', 'error'],
    ) {
        my ($action, $prior, $kind, $observed, $expected) = @$case;
        ($status, $state) = ();
        ComputeHub::Service::Work::_settle(undef, {
            id => $id, instance_id => $id, action => $action, prior_state => $prior, attempts => 3,
        }, {kind => $kind, observed => $observed});
        is [$status, $state], ['failed', $expected], "$action with $kind result and observed $observed finishes safely";
    }
}

done_testing;
