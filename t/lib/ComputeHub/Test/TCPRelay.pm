package ComputeHub::Test::TCPRelay;
use v5.42;

use Errno qw(EAGAIN EINTR EWOULDBLOCK);
use IO::Select;
use IO::Socket::INET;
use IO::Socket::IP;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(steady_time);
use POSIX qw(_exit WNOHANG);
use Socket qw(AF_UNIX NI_NUMERICHOST NI_NUMERICSERV PF_UNSPEC SOCK_DGRAM SOCK_STREAM SOL_SOCKET SO_LINGER
    getaddrinfo getnameinfo);
use Time::HiRes qw(usleep);

use constant BUFFER_LIMIT => 65_536;

sub preflight () {
    my $socket = _listener(0, 1);
    close $socket;
}

sub with_relay ($settings, $exercise) {
    die "Fault relay requires verified TLS\n" unless ($settings->{sslmode} // '') eq 'verify-full';
    my ($error, @addresses) = getaddrinfo($settings->{hostaddr} // $settings->{host}, $settings->{port},
        {socktype => SOCK_STREAM});
    die "Fault relay could not resolve its configured test target\n" if $error || !@addresses;
    my ($address_error, $host, $port) = getnameinfo($addresses[0]{addr}, NI_NUMERICHOST | NI_NUMERICSERV);
    die "Fault relay could not pin its configured test target\n" if $address_error;

    my $listener = _listener(0, 1);
    my $local_port = $listener->sockport;
    socketpair(my $parent, my $child, AF_UNIX, SOCK_DGRAM, PF_UNSPEC) or die "Fault relay IPC failed\n";
    my $pid = fork // die "Fault relay fork failed\n";
    if (!$pid) {
        close $parent;
        local $SIG{PIPE} = 'IGNORE';
        local $SIG{ALRM} = sub { _exit(124) };
        alarm 300;
        my $ok = eval { _serve($child, $listener, $local_port, $host, $port); 1 };
        _exit($ok ? 0 : 1);
    }
    close $child;
    close $listener;

    my $relay = bless {control => $parent, port => $local_port}, __PACKAGE__;
    my $ok = eval { $relay->status; $exercise->($relay); 1 };
    my $failure = $@;
    local $SIG{INT} = local $SIG{TERM} = 'IGNORE';
    close $parent;
    # The relay never forks. Its unreaped direct child identity cannot be reused.
    kill 'KILL', $pid;
    my $deadline = steady_time + 5;
    while (steady_time < $deadline) {
        my $reaped = waitpid($pid, WNOHANG);
        if ($reaped == $pid) {
            die $failure unless $ok;
            return;
        }
        die "Fault relay is no longer a direct child\n" if $reaped < 0 && $! != EINTR;
        usleep(20_000);
    }
    die "Fault relay did not exit before deadline\n";
}

sub port ($self) { $self->{port} }

sub status ($self) { $self->_request('status') }

sub mode ($self, $mode) {
    die "Unknown relay fault mode\n" unless $mode =~ /\A(?:forward|refuse|tls_stall|read_stall|reset_reply)\z/;
    return $self->_request($mode);
}

sub _request ($self, $command) {
    my $channel = $self->{control};
    local $SIG{PIPE} = 'IGNORE';
    my $sent = syswrite($channel, $command);
    die "Fault relay command failed\n" unless defined $sent && $sent == length $command;
    IO::Select->new($channel)->can_read(5) or die "Fault relay command deadline expired\n";
    my $read = sysread($channel, my $message, 256);
    die "Fault relay response failed\n" unless defined $read && $read > 0 && $read < 256;
    return decode_json($message);
}

sub _listener ($port, $accept) {
    my $socket = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Proto => 'tcp', ReuseAddr => 1)
        or die "Fault relay cannot reserve a loopback port\n";
    if ($accept) {
        $socket->listen(8) or die "Fault relay cannot listen on loopback\n";
    }
    $socket->blocking(0);
    return $socket;
}

sub _serve ($control, $listener, $local_port, $host, $port) {
    my $mode = 'forward';
    my ($sequence, %links, %events);
    while (1) {
        my ($reads, $writes) = (IO::Select->new($control), IO::Select->new);
        $reads->add($listener) unless $mode eq 'refuse';
        my (%readers, %writers);
        for my $link (values %links) {
            for my $side (qw(client upstream)) {
                my $socket = $link->{$side} or next;
                my $other = $side eq 'client' ? 'upstream' : 'client';
                my $fd = fileno $socket;
                unless (length($link->{buffer}{$other}) >= BUFFER_LIMIT - 8192
                    || ($side eq 'upstream' && $mode eq 'read_stall' && $link->{stalled})) {
                    $reads->add($socket);
                    $readers{$fd} = [$link, $side, $other];
                }
                if (length($link->{buffer}{$side}) && ($mode ne 'read_stall' || $side ne 'client')) {
                    $writes->add($socket);
                    $writers{$fd} = [$link, $side];
                }
            }
        }

        my ($readable, $writable) = IO::Select->select($reads, $writes, undef, 0.25);
        if (grep { $_ == $control } @{$readable // []}) {
            my $length = sysread($control, my $request, 64);
            return unless $length;
            if ($request ne 'status') {
                die "Unexpected relay command\n" unless $request =~ /\A(?:forward|refuse|tls_stall|read_stall|reset_reply)\z/;
                %events = (accepted => 0, tls_waiters => 0, stalled => 0, existing_stalled => 0, resets => 0);
                if ($request eq 'refuse' || $request eq 'tls_stall' || $mode eq 'tls_stall') {
                    _close_link(\%links, $_) for values %links;
                }
                if ($request eq 'refuse' && $mode ne 'refuse') {
                    close $listener;
                    $listener = _listener($local_port, 0);
                } elsif ($request ne 'refuse' && $mode eq 'refuse') {
                    $listener->listen(8) or die "Fault relay cannot restore loopback listener\n";
                }
                for my $link (values %links) {
                    $link->{existing} = 1;
                    $link->{stalled} = 0;
                    $link->{forwarded_request} = 0;
                }
                $mode = $request;
            }
            my $tls_active = grep { $_->{ssl_request_seen} } values %links;
            my $established_active = grep { $_->{existing} && $_->{stalled} } values %links;
            my $result = encode_json({mode => $mode, links => scalar(keys %links), %events,
                tls_active => $tls_active, established_active => $established_active});
            my $sent = syswrite($control, $result);
            return unless defined $sent && $sent == length $result;
            next;
        }

        for my $socket (@{$readable // []}) {
            if ($socket == $listener) {
                my $client = $listener->accept or next;
                if (keys(%links) >= 8) { close $client; next }
                my $upstream;
                if ($mode ne 'tls_stall') {
                    $upstream = IO::Socket::IP->new(PeerHost => $host, PeerPort => $port, Type => SOCK_STREAM, Timeout => 2);
                    unless ($upstream) { close $client; next }
                    $upstream->blocking(0);
                }
                $client->blocking(0);
                my $id = ++$sequence;
                $links{$id} = {id => $id, client => $client, upstream => $upstream, buffer => {client => '', upstream => ''}};
                ++$events{accepted};
                next;
            }
            next unless defined fileno $socket;
            my ($link, $side, $other) = @{$readers{fileno $socket}};
            my $length = sysread($socket, my $bytes, 8192);
            if (!defined $length || !$length) {
                next if !defined $length && ($! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK);
                _close_link(\%links, $link);
                next;
            }
            unless ($link->{$other}) {
                # The TLS negotiation fault accepts only PostgreSQL's SSLRequest and makes no upstream connection.
                unless ($link->{ssl_request_seen}) {
                    my $frame = $link->{ssl_request} .= substr($bytes, 0, 8);
                    if (length($frame) >= 8) {
                        substr($frame, 0, 8) eq pack('NN', 8, 80877103) or die "Unexpected PostgreSQL negotiation\n";
                        $link->{ssl_request_seen} = 1;
                        delete $link->{ssl_request};
                        ++$events{tls_waiters};
                    }
                }
                next;
            }
            if ($side eq 'upstream' && $mode eq 'reset_reply' && $link->{existing} && $link->{forwarded_request}) {
                setsockopt($link->{client}, SOL_SOCKET, SO_LINGER, pack('ii', 1, 0)) or die "Fault relay could not reset connection\n";
                ++$events{resets};
                _close_link(\%links, $link);
                next;
            }
            $link->{buffer}{$other} .= $bytes;
            if ($side eq 'upstream' && $mode eq 'read_stall' && (!$link->{existing} || $link->{forwarded_request})) {
                $link->{stalled} = 1;
                ++$events{stalled};
                ++$events{existing_stalled} if $link->{existing};
            }
        }
        for my $socket (@{$writable // []}) {
            next unless defined fileno $socket;
            my ($link, $side) = @{$writers{fileno $socket}};
            my $buffer = \$link->{buffer}{$side};
            my $written = syswrite($socket, $$buffer);
            if (!defined $written) {
                next if $! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK;
                _close_link(\%links, $link);
                next;
            }
            substr($$buffer, 0, $written, '');
            $link->{forwarded_request} = 1 if $written && $side eq 'upstream';
        }
    }
}

sub _close_link ($links, $link) {
    close $link->{client};
    close $link->{upstream} if $link->{upstream};
    delete $links->{$link->{id}};
}

1;
