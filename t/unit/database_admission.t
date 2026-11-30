use v5.42;
use Test2::V0;
use POSIX qw(WIFSTOPPED WNOHANG WUNTRACED);
use ComputeHub::HTTP::DatabaseExecutor;
use Mojo::Promise;
use Mojo::Transaction::HTTP;
use Mojo::Util qw(steady_time);
use Time::HiRes qw(usleep);

unless (eval { require ComputeHub::HTTP::DatabaseAdmission; 1 }) {
    fail 'HTTP database admission is available';
    done_testing;
    exit;
}

{
    package Local::Executor;
    use v5.42;
    use Mojo::Base -base;
    has active => 0;
    has calls => sub { [] };
    sub available ($self) { !$self->active }
    sub cleanup_p ($self) { return undef }
    sub execute_p ($self, $service, $method, $args, $writes, $deadline) {
        $self->active(1);
        push @{$self->calls}, [$method, $writes, $deadline];
        return $self->{promise} = Mojo::Promise->new;
    }
    sub complete ($self, $result = {data => 'ok'}) {
        $self->active(0);
        $self->{promise}->resolve($result);
    }
    sub shutdown_p ($self) { return Mojo::Promise->resolve }
}

my @slots = map { Local::Executor->new } 1 .. 2;
my @events;
my $pool = ComputeHub::HTTP::DatabaseAdmission->new(executors => \@slots, timeout => 0.5,
    observe => sub ($tx, $event) { push @events, $event });
my $a = $pool->execute_p('service', 'first', [], 0);
my $b = $pool->execute_p('service', 'second', [], 0);
my $third_started = steady_time;
my $c = $pool->execute_p('service', 'queued', [], 1);
is $pool->execute_p('service', 'excess', [], 1)->AWAIT_WAIT, {error => 'db_busy'}, 'a fourth request is rejected';
is [map { scalar @{$_->calls} } @slots], [1, 1], 'two calls execute while the third waits';
$slots[1]->complete;
is $b->AWAIT_WAIT, {data => 'ok'}, 'completed slot releases';
is $slots[1]->calls->[1][0], 'queued', 'the oldest queued request takes the freed slot';
ok abs($slots[1]->calls->[1][2] - $third_started - 0.5) < 0.05, 'the queued call keeps its admission deadline';
$slots[1]->complete({error => 'write_outcome_unknown'});
is $c->AWAIT_WAIT, {error => 'write_outcome_unknown'}, 'a dispatched ambiguous write keeps its outcome';
$slots[0]->complete;
$a->AWAIT_WAIT;
ok scalar(grep { $_->{state} eq 'completed' && $_->{queue_seconds} > 0 } @events), 'queue delay is recorded separately';

$a = $pool->execute_p('service', 'hold1', [], 0);
$b = $pool->execute_p('service', 'hold2', [], 0);
my $tx = Mojo::Transaction::HTTP->new;
$c = $pool->execute_p('service', 'abandoned_write', [], 1, $tx);
$tx->closed;
is $c->AWAIT_WAIT, {error => 'db_busy'}, 'a disconnected queued request is removed without sending the write';
my $replacement = $pool->execute_p('service', 'replacement', [], 0);
$slots[0]->complete;
$a->AWAIT_WAIT;
is $slots[0]->calls->[-1][0], 'replacement', 'the waiting position is immediately reusable';
$slots[0]->complete;
$replacement->AWAIT_WAIT;
$c = $pool->execute_p('service', 'hold3', [], 0);
my $expired = $pool->execute_p('service', 'expired_write', [], 1);
is $expired->AWAIT_WAIT, {error => 'db_busy'}, 'the waiting deadline expires before dispatch';
is [map { $_->[0] } @{$slots[0]->calls}], [qw(first hold1 replacement hold3)], 'expired and abandoned writes never reach a child';
$slots[0]->complete;
$slots[1]->complete;
$c->AWAIT_WAIT;
$b->AWAIT_WAIT;
$pool->shutdown_p->AWAIT_WAIT;
is $pool->execute_p('service', 'closed', [], 0)->AWAIT_WAIT, {error => 'db_unavailable'}, 'shutdown closes both slots';

subtest 'a new arrival cannot overtake a waiter in the completion turn' => sub {
    my @executors = map { Local::Executor->new } 1 .. 2;
    my $admission = ComputeHub::HTTP::DatabaseAdmission->new(executors => \@executors);
    my $first = $admission->execute_p('service', 'first', [], 0);
    my $second = $admission->execute_p('service', 'second', [], 0);
    my $older = $admission->execute_p('service', 'older', [], 0);
    $executors[0]->complete;
    my $younger = $admission->execute_p('service', 'younger', [], 0);
    is $executors[0]->calls->[-1][0], 'older', 'the existing waiter takes the slot before its completion callback';
    $executors[0]->complete;
    $older->AWAIT_WAIT;
    is $executors[0]->calls->[-1][0], 'younger', 'the new arrival becomes the next waiter';
    $_->complete for @executors;
    $_->AWAIT_WAIT for $first, $second, $younger;
    $admission->shutdown_p->AWAIT_WAIT;
};

subtest 'a waiter resumes after both idle children are reaped' => sub {
    my @executors = map { ComputeHub::HTTP::DatabaseExecutor->new(work => sub ($service, $method, $args) {
        return {data => $$};
    }) } 1 .. 2;
    my $admission = ComputeHub::HTTP::DatabaseAdmission->new(executors => \@executors, timeout => 0.5);
    my @warm = map { $admission->execute_p('service', 'warm', [], 0) } 1 .. 2;
    my @old = map { $_->AWAIT_WAIT->{data} } @warm;
    isnt $old[0], $old[1], 'both slots have a distinct idle child';
    # A running child can exit on EOF before the parent's first waitpid.
    # Stop both children so socket close exercises asynchronous reaping.
    my $stopped = eval {
        die "Could not identify distinct idle children\n"
            unless grep({ defined($_) && $_ > 1 } @old) == @old && $old[0] != $old[1];
        die "Could not stop both idle children\n" unless kill('STOP', @old) == @old;
        my $stop_deadline = steady_time + 1;
        for my $pid (@old) {
            my $waited;
            while (($waited = waitpid($pid, WNOHANG | WUNTRACED)) == 0 && steady_time < $stop_deadline) {
                usleep(1_000);
            }
            die "Idle child did not stop\n"
                unless $waited == $pid && WIFSTOPPED(${^CHILD_ERROR_NATIVE});
        }
        1;
    };
    unless ($stopped) {
        my $error = $@;
        # Resume children still owned by this test if fixture cleanup stalls.
        kill 'CONT', grep { defined($_) && $_ > 1 && waitpid($_, WNOHANG) == 0 } @old;
        Mojo::Promise->race($admission->shutdown_p, Mojo::Promise->timer(1))->AWAIT_WAIT;
        die $error;
    }
    # Exercise the same cleanup path as EOF on an idle child socket.
    $_->_stop_child for @executors;
    ok !grep({ $_->available } @executors), 'both closed slots are waiting for reaping';
    my $result = $admission->execute_p('service', 'resume', [], 0)->AWAIT_WAIT;
    ok $result->{data} && !(grep { $_ == $result->{data} } @old),
        'the waiting request starts a fresh child without another arrival';
    $admission->shutdown_p->AWAIT_WAIT;
};

done_testing;
