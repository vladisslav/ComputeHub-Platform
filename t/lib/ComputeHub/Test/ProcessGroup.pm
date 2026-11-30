package ComputeHub::Test::ProcessGroup;
use v5.42;

use Errno qw(ESRCH);
use IO::Select;
use Mojo::Util qw(steady_time);
use POSIX qw(SIGKILL WIFEXITED WEXITSTATUS WIFSIGNALED WTERMSIG WNOHANG _exit setpgid);
use Socket qw(AF_UNIX SOCK_DGRAM PF_UNSPEC);
use Time::HiRes qw(usleep);

sub verify_available () {
    my $self = _processes()->{$$};
    die "Process fixture ownership cannot be inspected\n" unless $self && $self->{uid} == $> && $self->{group} == getpgrp(0);
}

sub with_group ($run, $observe, $lifetime = 150) {
    socketpair(my $parent, my $child, AF_UNIX, SOCK_DGRAM, PF_UNSPEC) or die "Process IPC failed\n";
    my $pid = fork // die "Process fixture fork failed\n";
    if (!$pid) {
        close $parent;
        local $SIG{ALRM} = sub { _exit(124) };
        alarm $lifetime;
        my $ok = eval {
            defined setpgid(0, 0) && getpgrp(0) == $$ or die "Process group setup failed\n";
            _send($child, "ready $$");
            _receive($child, 10) eq 'run' or die "Process fixture start failed\n";
            open STDOUT, '>', '/dev/null' or die "Process output setup failed\n";
            $run->($child);
            1;
        };
        _exit($ok ? 0 : 1);
    }
    close $child;

    my $group = bless {pid => $pid, channel => $parent, owner => $$}, __PACKAGE__;
    my $ok = eval {
        _receive($parent, 10) eq "ready $pid" or die "Unexpected process fixture identity\n";
        my @initial = $group->_verified_members;
        @initial == 1 or die "Fixture forked before group verification\n";
        $group->{verified} = 1;
        _send($parent, 'run');
        $observe->($group);
        1;
    };
    my $failure = $@;
    local $SIG{INT} = local $SIG{TERM} = 'IGNORE';
    $group->_cleanup;
    die $failure unless $ok;
}

sub checkpoint ($channel, $phase) {
    _send($channel, "$phase $$");
    # A failed controller must never let a paused job proceed past the checkpoint.
    IO::Select->new($channel)->can_read(45);
    _exit(125);
}

sub pid ($self) { $self->{pid} }

sub poll_exit ($self) {
    return $self->{status} if exists $self->{status};
    die "Only the fixture owner can reap its leader\n" unless $self->{owner} == $$;
    my $waited = waitpid($self->pid, WNOHANG);
    return undef if $waited == 0;
    die "Process fixture is no longer a direct child\n" unless $waited == $self->pid;
    return $self->{status} = $?;
}

sub crash_at ($self, $phase, $job, $inspect) {
    my $message = _receive($self->{channel}, 45);
    my ($reported) = $message =~ /\A\Q$phase\E ([1-9][0-9]*)\z/;
    die "Unexpected process checkpoint\n" unless defined $reported;
    my @members = sort { $a <=> $b } $self->_verified_members;
    my @expected = sort { $a <=> $b } ($self->pid, $job ? ($reported) : ());
    die "Checkpoint process ownership mismatch\n" unless ($job ? $reported != $self->pid : $reported == $self->pid)
        && join(',', @members) eq join(',', @expected);
    say STDERR "ComputeHub checkpoint $phase PGID " . $self->pid . " PIDs @members";
    $inspect->();
    my @current = sort { $a <=> $b } $self->_verified_members;
    die "Checkpoint process membership changed\n" if join(',', @members) ne join(',', @current);
    $self->_kill_group(@current);
    my $status = $self->_reap;
    die "Fixture did not exit from the intended SIGKILL\n" unless WIFSIGNALED($status) && WTERMSIG($status) == SIGKILL;
    $self->_verify_exit(@members);
}

sub wait_success ($self) {
    my $status = $self->_reap(45);
    $self->_verify_exit;
    die "Fixture exited unsuccessfully\n" unless WIFEXITED($status) && WEXITSTATUS($status) == 0;
}

sub _kill_group ($self, @members) {
    $self->{members} = \@members;
    kill 'KILL', -$self->pid or die "Could not stop the verified process group\n";
}

sub _cleanup ($self) {
    return $self->_verify_exit(@{$self->{members} // []}) if exists $self->{status};
    if (!$self->{verified}) {
        # An unreaped direct child PID cannot be reused.
        kill 'KILL', $self->pid;
        return $self->_reap;
    }

    my $waited = waitpid($self->pid, WNOHANG);
    if ($waited == $self->pid) {
        $self->{status} = $?;
        return $self->_verify_exit;
    }
    die "Process fixture is no longer a direct child\n" if $waited != 0;
    my @members = $self->_verified_members;
    $self->_kill_group(@members);
    $self->_reap;
    $self->_verify_exit(@members);
}

sub _reap ($self, $seconds = 10) {
    return $self->{status} if exists $self->{status};
    my $until = steady_time + $seconds;
    while (steady_time < $until) {
        my $waited = waitpid($self->pid, WNOHANG);
        return $self->{status} = $? if $waited == $self->pid;
        die "Process fixture is no longer a direct child\n" if $waited != 0;
        usleep(50_000);
    }
    die "Process fixture was not reaped before deadline\n";
}

sub _verify_exit ($self, @members) {
    my $until = steady_time + 10;
    while (steady_time < $until) {
        my $processes = _processes();
        my $still_exists = (grep { exists $processes->{$_} } @members)
            || (grep { $_->{group} == $self->pid } values %$processes);
        return if !$still_exists && !kill(0, -$self->pid) && $! == ESRCH;
        usleep(50_000);
    }
    die "Fixture group or a recorded descendant survived the deadline\n";
}

sub _verified_members ($self) {
    my $group = $self->pid;
    die "Unsafe fixture group identity\n" unless $self->{owner} == $$ && $group > 1 && $group != getpgrp(0);
    my $processes = _processes();
    my $leader = $processes->{$group};
    die "Fixture leader is outside its owned process group\n" unless $leader && $leader->{parent} == $$
        && $leader->{group} == $group && $leader->{uid} == $>;

    my @members = ($group);
    for (my $index = 0; $index < @members; ++$index) {
        my $parent = $members[$index];
        push @members, grep { $processes->{$_}{parent} == $parent } keys %$processes;
    }
    my %owned = map { ($_ => 1) } @members;
    die "Fixture descendant escaped its process group\n"
        if grep { $processes->{$_}{group} != $group || $processes->{$_}{uid} != $> } @members;
    die "Unrelated process in fixture group\n"
        if grep { $processes->{$_}{group} == $group && !$owned{$_} } keys %$processes;
    return @members;
}

sub _processes () {
    open my $ps, '-|', '/bin/ps', '-A', '-o', 'pid=', '-o', 'ppid=', '-o', 'pgid=', '-o', 'uid='
        or die "Process inspection failed\n";
    my %processes;
    while (my $line = <$ps>) {
        my ($pid, $parent, $group, $uid) = $line =~ /\A\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*\z/;
        die "Invalid process inspection output\n" unless defined $uid;
        $processes{$pid} = {parent => $parent, group => $group, uid => $uid};
    }
    close $ps or die "Process inspection failed\n";
    return \%processes;
}

sub _send ($channel, $message) {
    my $sent = syswrite($channel, $message);
    die "Process IPC send failed\n" unless defined $sent && $sent == length $message;
}

sub _receive ($channel, $seconds) {
    IO::Select->new($channel)->can_read($seconds) or die "Process IPC deadline expired\n";
    my $length = sysread($channel, my $message, 128);
    die "Process IPC receive failed\n" unless defined $length && $length > 0 && $length < 128;
    return $message;
}

1;
