use v5.42;
use Test2::V0;
use File::Temp qw(tempdir);
use IO::Select;
use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::Util qw(steady_time);
use POSIX qw(SIGALRM SIG_BLOCK WNOHANG);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use Time::HiRes qw(sleep);

unless (eval { require ComputeHub::HTTP::DatabaseExecutor; 1 }) {
    fail 'the HTTP database executor is available';
    diag $@;
    done_testing;
    exit;
}

subtest 'round trips reuse one child and reject overlapping work' => sub {
    my $executor = ComputeHub::HTTP::DatabaseExecutor->new(work => sub ($service, $method, $args) {
        state $calls = 0;
        sleep 0.08 if $method eq 'slow';
        return {data => [$$, ++$calls, $service, $method, @$args]};
    });

    my $first = $executor->execute_p('resources', 'slow', ["name\n\N{U+0410}", 42], 0);
    my $tick;
    Mojo::IOLoop->next_tick(sub { $tick = 1 });
    is $executor->execute_p('resources', 'overlap', [], 0)->AWAIT_WAIT,
        {error => 'db_busy'}, 'overlap is rejected before execution';

    my $result = $first->AWAIT_WAIT->{data};
    my $pid = $result->[0];
    isnt $pid, $$, 'work runs outside the HTTP worker';
    ok $tick, 'the HTTP worker can run event loop callbacks while work is in flight';
    is $result, [$pid, 1, 'resources', 'slow', "name\n\N{U+0410}", 42], 'request arguments survive IPC';
    is $executor->execute_p('lifecycle', 'next', [], 0)->AWAIT_WAIT,
        {data => [$pid, 2, 'lifecycle', 'next']}, 'the next call reuses the child and overlap was never queued';
};

subtest 'deadline and child loss produce sanitized outcomes' => sub {
    my $executor = ComputeHub::HTTP::DatabaseExecutor->new(timeout => 0.2, work => sub ($service, $method, $args) {
        if ($method eq 'stall') {
            # Suppress the child's own deadline so the parent must enforce its deadline independently.
            POSIX::sigprocmask(SIG_BLOCK, POSIX::SigSet->new(SIGALRM));
            sleep 2;
        }
        POSIX::_exit(0) if $method eq 'vanish';
        return [] if $method eq 'invalid_result';
        return {error => 'internal_error'} if $method eq 'known_error';
        return {data => $$};
    });

    my $old_pid = $executor->execute_p('resources', 'ping', [], 0)->AWAIT_WAIT->{data};
    my $started = steady_time();
    is $executor->execute_p('resources', 'stall', [], 0)->AWAIT_WAIT,
        {error => 'db_unavailable'}, 'a timed-out read is unavailable';
    ok steady_time() - $started < 1, 'the HTTP worker enforces its deadline when the child cannot handle signals';
    Mojo::Promise->timer(0.05)->AWAIT_WAIT;
    is waitpid($old_pid, WNOHANG), -1, 'the timed-out child was reaped';

    my $next_pid = $executor->execute_p('resources', 'ping', [], 0)->AWAIT_WAIT->{data};
    isnt $next_pid, $old_pid, 'the next call starts a replacement child';
    is $executor->execute_p('resources', 'vanish', [], 1)->AWAIT_WAIT,
        {error => 'write_outcome_unknown'}, 'a write with a lost response is ambiguous';
    Mojo::Promise->timer(0.05)->AWAIT_WAIT;
    is waitpid($next_pid, WNOHANG), -1, 'the replacement child was reaped after a lost reply';

    is $executor->execute_p('resources', 'known_error', [], 1)->AWAIT_WAIT,
        {error => 'internal_error'}, 'a returned internal error is preserved';
    is $executor->execute_p('resources', 'invalid_result', [], 1)->AWAIT_WAIT,
        {error => 'write_outcome_unknown'}, 'an invalid write response is ambiguous';
};

subtest 'the child drops inherited sockets and shuts down' => sub {
    socketpair(my $incoming, my $peer, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die 'socketpair failed';
    my $executor = ComputeHub::HTTP::DatabaseExecutor->new(work => sub ($service, $method, $args) {
        return {data => $$};
    });
    my $pid = $executor->execute_p('resources', 'ping', [], 0)->AWAIT_WAIT->{data};
    # A socketpair models a client waiting for EOF after the HTTP worker closes its own copy.
    close $incoming;
    my @readable = IO::Select->new($peer)->can_read(0.2);
    ok @readable && $peer->sysread(my $buffer, 1) == 0, 'inherited client socket does not prevent EOF';

    my $unsent = $executor->execute_p('resources', 'update', [], 1);
    $executor->shutdown;
    is $unsent->AWAIT_WAIT, {error => 'db_unavailable'}, 'shutdown before a write is sent is unavailable';
    Mojo::Promise->timer(0.05)->AWAIT_WAIT;
    is waitpid($pid, WNOHANG), -1, 'the child was reaped on shutdown';
    is $executor->execute_p('resources', 'ping', [], 0)->AWAIT_WAIT,
        {error => 'db_unavailable'}, 'shutdown prevents another child from being started';
};

subtest 'an absolute admission deadline wins over the executor default' => sub {
    my $executor = ComputeHub::HTTP::DatabaseExecutor->new(timeout => 1, work => sub ($service, $method, $args) {
        sleep 0.4;
        return {};
    });
    is $executor->execute_p('resources', 'write', [], 1, steady_time - 1)->AWAIT_WAIT,
        {error => 'db_busy'}, 'an expired admission stays outside the child';
    ok $executor->available, 'pre-dispatch expiry leaves the slot free';

    my $started = steady_time;
    is $executor->execute_p('resources', 'write', [], 1, $started + 0.15)->AWAIT_WAIT,
        {error => 'write_outcome_unknown'}, 'expiry after sending preserves the ambiguous write contract';
    ok steady_time - $started < 0.35, 'queued time is not restored to the executor budget';
    $executor->shutdown_p->AWAIT_WAIT;
};

subtest 'the child enforces the deadline after its HTTP worker exits' => sub {
    my $directory = tempdir(CLEANUP => 1);
    my $started = "$directory/started";
    my $finished = "$directory/finished";
    defined(my $worker = fork) or die 'fork failed';
    unless ($worker) {
        # The executor must restore alarm delivery and survive loss of the parent's timer.
        local $SIG{ALRM} = sub { };
        POSIX::sigprocmask(SIG_BLOCK, POSIX::SigSet->new(SIGALRM)) or POSIX::_exit(2);
        my $executor = ComputeHub::HTTP::DatabaseExecutor->new(timeout => 0.3, work => sub ($service, $method, $args) {
            open my $start_file, '>', $started or POSIX::_exit(2);
            close $start_file;
            sleep 0.7;
            open my $finish_file, '>', $finished or POSIX::_exit(2);
            close $finish_file;
            return {};
        });
        $executor->execute_p('resources', 'stall', [], 1);
        # Exit without cleanup only after work starts. The parent's deadline cannot fire after this point.
        Mojo::IOLoop->recurring(0.01 => sub { POSIX::_exit(0) if -e $started });
        Mojo::IOLoop->timer(1 => sub { POSIX::_exit(1) });
        Mojo::IOLoop->start;
        POSIX::_exit(1);
    }
    waitpid $worker, 0;
    is $?, 0, 'the HTTP worker exited while the operation was in flight';
    sleep 0.8;
    ok !-e $finished, 'the running orphan was terminated before the operation could finish';
};

done_testing;
