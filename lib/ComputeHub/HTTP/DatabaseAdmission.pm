package ComputeHub::HTTP::DatabaseAdmission;
use v5.42;
use Mojo::Base -base;

use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::Util qw(steady_time);
use Scalar::Util qw(weaken);

has 'executors';
has 'observe';
has timeout => 3;

sub execute_p ($self, $service, $method, $args, $writes, $tx = undef) {
    return Mojo::Promise->resolve({error => 'db_unavailable'}) if $self->{closed};
    my $now = steady_time;
    my $call = {args => [$service, $method, $args, $writes, $now + $self->timeout],
        started => $now, tx => $tx, promise => Mojo::Promise->new};
    weaken $call->{tx} if $tx;

    # Give the existing waiter priority, even if a slot's completion callback
    # has yet to run in this event loop turn.
    $self->_drain;
    if (my $executor = $self->_available) {
        $self->_dispatch($executor, $call);
    } elsif ($self->{waiting}) {
        $self->_settle($call, 'full', {error => 'db_busy'});
    } else {
        $self->{waiting} = $call;
        $call->{queued} = 1;
        weaken $self;
        $call->{timer} = Mojo::IOLoop->timer($self->timeout => sub { $self->_drop('expired') if $self });
        $call->{finish} = $tx->on(finish => sub { $self->_drop('abandoned') if $self }) if $tx;
        $self->_drain;
    }
    return $call->{promise};
}

sub shutdown_p ($self) {
    $self->{closed} = 1;
    $self->_drop('shutdown', 'db_unavailable');
    return Mojo::Promise->all(map { $_->shutdown_p } $self->executors->@*);
}

sub _available ($self) {
    return scalar((grep { $_->available } $self->executors->@*)[0]);
}

sub _take ($self) {
    my $call = delete $self->{waiting} or return;
    Mojo::IOLoop->remove($call->{timer});
    $call->{tx}->unsubscribe(finish => $call->{finish}) if $call->{tx} && $call->{finish};
    return $call;
}

sub _drop ($self, $state, $error = 'db_busy') {
    my $call = $self->_take or return;
    $self->_settle($call, $state, {error => $error});
}

sub _drain ($self) {
    return unless $self->{waiting} && !$self->{closed};
    return $self->_drop('expired') if steady_time >= $self->{waiting}{args}[4];
    if (my $executor = $self->_available) {
        return $self->_dispatch($executor, $self->_take);
    }

    # An idle child can exit without completing a call. Reaping must wake
    # the waiter even when no further HTTP traffic arrives.
    weaken $self;
    for my $executor ($self->executors->@*) {
        my $cleanup = $executor->cleanup_p or next;
        next if $self->{reaping}{$cleanup};
        $self->{reaping}{$cleanup} = 1;
        my $id = "$cleanup";
        $cleanup->then(sub {
            return unless $self;
            delete $self->{reaping}{$id};
            $self->_drain;
        });
    }
}

sub _dispatch ($self, $executor, $call) {
    $call->{queue_seconds} = steady_time - $call->{started};
    $executor->execute_p($call->{args}->@*)->then(sub ($result) {
        $self->_drain;
        $self->_settle($call, 'completed', $result);
    });
}

sub _settle ($self, $call, $state, $result) {
    my $timing = delete $result->{_database_timing} // {};
    $self->observe->($call->{tx}, {state => $state, operation => $call->{args}[1],
        queued => $call->{queued} // 0,
        queue_seconds => $call->{queue_seconds} // ($state eq 'full' ? 0 : steady_time - $call->{started}),
        %$timing}) if $self->observe;
    $call->{promise}->resolve($result);
}

1;

=head1 NAME

ComputeHub::HTTP::DatabaseAdmission - bounded per-HTTP-worker database scheduling

=head1 METHODS

=head2 execute_p($service, $method, $args, $writes, $tx)

Dispatch a validated service call to an available single-transaction executor.
The two executors share one FIFO waiting position. The three-second deadline
starts here and applies to both waiting and execution. The optional HTTP
transaction removes its waiting call on disconnect. Before dispatch, a full
queue, expiry or disconnect resolves to C<db_busy>. After dispatch, the
executor owns write-outcome classification.

=head2 shutdown_p()

Drop pending admission and resolve after both child executors shut down.

=cut
