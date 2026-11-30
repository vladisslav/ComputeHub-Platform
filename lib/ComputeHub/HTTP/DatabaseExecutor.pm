package ComputeHub::HTTP::DatabaseExecutor;
use v5.42;
use Mojo::Base -base;

use Errno qw(EINTR);
use IO::Select;
use Mojo::IOLoop;
use Mojo::IOLoop::Stream;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Promise;
use Mojo::Util qw(steady_time);
use POSIX qw(SIGALRM SIG_UNBLOCK WNOHANG _SC_OPEN_MAX);
use Scalar::Util qw(weaken);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use Time::HiRes qw(alarm);

has 'work';
has timeout => 3;

sub available ($self) {
    return !$self->{closed} && ($self->{owner} // $$) == $$ && !$self->{pending}
        && (!$self->{child} || $self->{child}{stream} || !$self->{child}{pid});
}

sub cleanup_p ($self) {
    return $self->{child} && $self->{child}{reaped};
}

sub execute_p ($self, $service, $method, $args, $writes, $deadline = undef) {
    $self->{owner} //= $$;
    return Mojo::Promise->resolve({error => 'db_unavailable'}) if $self->{closed} || $self->{owner} != $$;
    return Mojo::Promise->resolve({error => 'db_busy'}) if $self->{pending};

    my $child = $self->{child};
    if ($child && !$child->{stream}) {
        return Mojo::Promise->resolve({error => 'db_busy'}) unless _reap($child);
        undef $child;
        delete $self->{child};
    }

    $deadline //= steady_time() + $self->timeout;
    return Mojo::Promise->resolve({error => 'db_busy'}) if $deadline <= steady_time();
    my $request = eval { encode_json([$service, $method, $args, $deadline]) . "\n" };
    return Mojo::Promise->resolve({error => 'db_unavailable'}) unless defined $request;
    $child //= $self->_spawn;
    return Mojo::Promise->resolve({error => 'db_unavailable'}) unless $child;
    my $remaining = $deadline - steady_time();
    return Mojo::Promise->resolve({error => 'db_busy'}) unless $remaining > 0;

    my $promise = Mojo::Promise->new;
    my $stream = $child->{stream};
    $self->{pending} = {
        promise => $promise, writes => $writes, deadline => $deadline,
        end => $stream->bytes_written + length($request),
        timer => Mojo::IOLoop->timer($remaining => sub { $self->_stop_child }),
    };
    $stream->write($request);
    return $promise;
}

sub shutdown ($self) {
    return if ($self->{owner} // $$) != $$;
    $self->{closed} = 1;
    $self->_stop_child;
    return;
}

# Stop the executor and resolve after its child has relinquished the process slot.
sub shutdown_p ($self) {
    $self->shutdown;
    return $self->{child}{reaped} // Mojo::Promise->resolve if $self->{child};
    return Mojo::Promise->resolve;
}

sub DESTROY ($self) {
    $self->shutdown if $self->{child} && ${^GLOBAL_PHASE} ne 'DESTRUCT';
}

sub _spawn ($self) {
    return undef unless socketpair(my $parent_socket, my $child_socket, AF_UNIX, SOCK_STREAM, PF_UNSPEC);
    return undef unless defined $parent_socket->blocking(0);
    my $owner = $$;
    return undef unless defined(my $pid = fork);
    unless ($pid) {
        close $parent_socket;
        local $SIG{__WARN__} = sub { };
        $SIG{$_} = 'DEFAULT' for qw(ALRM CHLD HUP INT QUIT TERM);
        $SIG{PIPE} = 'IGNORE';
        # A fork inherits both signal handlers and the signal mask.
        POSIX::sigprocmask(SIG_UNBLOCK, POSIX::SigSet->new(SIGALRM)) or POSIX::_exit(0);
        eval { _run_child($child_socket, $owner, $self->work) };
        POSIX::_exit(0);
    }
    close $child_socket;

    my $stream = Mojo::IOLoop::Stream->new($parent_socket)->timeout(0);
    my $child = $self->{child} = {pid => $pid, stream => $stream};
    weaken $self;
    $stream->on(read => sub ($stream, $bytes) { $self->_read($bytes) if $self });
    $stream->on(error => sub { });
    $stream->on(close => sub ($stream) { $self->_stop_child if $self && $self->{child}{stream} });
    $stream->start;
    return $child;
}

sub _read ($self, $bytes) {
    my $pending = $self->{pending};
    return $self->_stop_child unless $pending && steady_time() < $pending->{deadline};
    $pending->{reply} .= $bytes;
    return unless index($pending->{reply}, "\n") >= 0;
    return $self->_stop_child unless $pending->{reply} =~ /\A([^\n]+)\n\z/;
    my $result = eval { decode_json($1) };
    return $self->_stop_child unless ref $result eq 'HASH';

    delete $self->{pending};
    Mojo::IOLoop->remove($pending->{timer});
    $pending->{promise}->resolve($result);
}

sub _stop_child ($self) {
    my $child = $self->{child} or return;
    my $stream = delete $child->{stream} or return;
    $stream->close;
    unless (_reap($child)) {
        kill 'KILL', $child->{pid};
        # Reaping may take another event loop turn. Keep the slot reserved until it succeeds.
        my $reaped = $child->{reaped} = Mojo::Promise->new;
        my $timer;
        $timer = Mojo::IOLoop->recurring(0.01 => sub {
            return unless _reap($child);
            Mojo::IOLoop->remove($timer);
            $reaped->resolve;
        });
    }

    my $pending = delete $self->{pending} or return;
    Mojo::IOLoop->remove($pending->{timer});
    # The child starts work only after it has received the complete request frame.
    my $unknown = $pending->{writes} && $stream->bytes_written >= $pending->{end};
    $pending->{promise}->resolve({error => $unknown ? 'write_outcome_unknown' : 'db_unavailable'});
}

sub _reap ($child) {
    return 1 unless my $pid = $child->{pid};
    my $status;
    do { $status = waitpid $pid, WNOHANG } while $status == -1 && $! == EINTR;
    return 0 unless $status;
    delete $child->{pid};
    return 1;
}

sub _run_child ($socket, $owner, $work) {
    _close_inherited_descriptors(fileno($socket));
    my $readable = IO::Select->new($socket);
    my $buffer = '';
    while (getppid() == $owner) {
        # A separate diagnostic child can briefly inherit the HTTP worker's IPC end.
        next unless $readable->can_read(1);
        my $length = $socket->sysread(my $bytes, 8192);
        next if !defined($length) && $! == EINTR;
        return unless $length;
        $buffer .= $bytes;
        next unless index($buffer, "\n") >= 0;
        return unless getppid() == $owner && $buffer =~ /\A([^\n]+)\n\z/;
        my ($service, $method, $args, $deadline) = @{decode_json($1)};
        my $remaining = $deadline - steady_time();
        return unless $remaining > 0;

        # The default signal action also terminates a blocking DBI call after parent loss.
        alarm($remaining);
        my $result = $work->($service, $method, $args);
        return unless ref $result eq 'HASH';
        my $reply = encode_json($result) . "\n";
        my $offset = 0;
        while ($offset < length $reply) {
            my $written = $socket->syswrite($reply, length($reply) - $offset, $offset);
            next if !defined($written) && $! == EINTR;
            return unless $written;
            $offset += $written;
        }
        alarm(0);
        $buffer = '';
    }
}

sub _close_inherited_descriptors ($keep) {
    # Close the HTTP worker's listeners, clients, and other IPC without running its reactor.
    my (@descriptors, $directory);
    if (opendir($directory, '/proc/self/fd') || opendir($directory, '/dev/fd')) {
        @descriptors = grep { /\A[0-9]+\z/ } readdir $directory;
        closedir $directory;
    }
    else {
        @descriptors = 3 .. POSIX::sysconf(_SC_OPEN_MAX) - 1;
    }
    POSIX::close($_) for grep { $_ >= 3 && $_ != $keep } @descriptors;
}

1;

=head1 NAME

ComputeHub::HTTP::DatabaseExecutor - Run synchronous database services outside the HTTP event loop

=head1 METHODS

=head2 new

    my $executor = ComputeHub::HTTP::DatabaseExecutor->new(work => $callback, timeout => 3);

C<work> is a synchronous callback receiving the service name, method name, and
array reference of validated arguments. It returns a service result hash reference
and can reuse child-local database state between calls. C<timeout> is a positive
wall-clock limit in seconds and defaults to three. Construction does not fork.

=head2 execute_p

    my $promise = $executor->execute_p($service, $method, $args, $writes, $deadline);

Return a promise resolving to the service result hash reference. The first call in
the executor starts its child. Each executor has one in-flight slot. An optional
absolute monotonic deadline preserves the remaining admission budget. A call
that arrives with no time left resolves to C<db_busy> before execution. Requests and
replies cross a private local socket as JSON. Only validated service arguments
and service results belong in that stream.

An unavailable child or a failed read resolves to C<{error =E<gt> 'db_unavailable'}>.
C<$writes> marks operations that can persist changes. If the complete request was
sent and the result is lost, a write resolves to C<write_outcome_unknown> and is
never replayed by the executor. A timed-out or failed child is killed and reaped
before another can start. Cleanup does not block the HTTP event loop.

=head2 available(), cleanup_p()

Check whether this executor can start a transaction, or obtain a promise for
child cleanup when replacement must wait for reaping.

=head2 shutdown

Stop accepting work, close the socket, and arrange for the HTTP event loop to
reap the child. An in-flight request uses the same outcome rules as other IPC
failures. Repeated calls have no further effect, and an inherited instance
cannot shut down another worker's child. On HTTP worker exit, the child detects
parent loss while idle and has a separate process deadline while executing.

=cut
