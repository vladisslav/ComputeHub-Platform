package ComputeHub::Database;
use v5.42;
use Mojo::Base -base;

use ComputeHub::HTTP::DatabaseExecutor;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::Util qw(steady_time);

has 'settings';
has probe_timeout => 3;
use constant SCRAPE_TIMEOUT => 3;
use constant SCRAPE_REPLY_MARGIN => 0.05;
has pg => sub ($self) {
    return undef unless my $settings = $self->settings;
    my @parameters = (
        host => $settings->{host}, port => $settings->{port}, dbname => $settings->{name},
        sslmode => $settings->{sslmode}, gssencmode => 'disable', connect_timeout => 2,
    );
    push @parameters, sslrootcert => $settings->{sslrootcert} if defined $settings->{sslrootcert};

    my @parts;
    while (my ($key, $value) = splice @parameters, 0, 2) {
        $value =~ s/(['\\])/\\$1/g;
        push @parts, "$key='$value'";
    }
    return Mojo::Pg->new->dsn('dbi:Pg:' . join(';', @parts))
        ->username($settings->{username})->password($settings->{password});
};

# Promise for a successful database probe. Concurrent callers share the attempt.
# A readiness request cancels a scrape holding this HTTP worker's diagnostic slot.
sub ready_p ($self) {
    return $self->{readiness}{promise} if $self->{readiness};
    return Mojo::Promise->resolve(0) unless $self->pg;

    my $task = $self->{readiness} = $self->_diagnostic_task(steady_time + $self->probe_timeout, 0, sub ($pg) {
        return $pg->db->query('SELECT 1')->array->[0] == 1 ? 1 : 0;
    });
    if (my $active = $self->{diagnostic}) {
        # Wait for the scrape child to be reaped before opening a readiness connection.
        _cancel_diagnostic($active);
    } else {
        $self->_run_diagnostic($task);
    }
    return $task->{promise};
}

# Run the snapshot callback in the diagnostic child. The monotonic start time
# includes handler scheduling. The returned promise resolves to undef on failure.
sub metrics_p ($self, $read, $started = steady_time) {
    # Leave part of the request budget for child cancellation and HTTP rendering.
    my $deadline = $started + SCRAPE_TIMEOUT - SCRAPE_REPLY_MARGIN;
    return Mojo::Promise->resolve(undef) if $deadline <= steady_time;
    return Mojo::Promise->resolve(undef) if $self->{diagnostic} || $self->{readiness} || !$self->pg;
    my $task = $self->_diagnostic_task($deadline, undef, sub ($pg) { $read->() });
    $self->_run_diagnostic($task);
    return $task->{promise};
}

sub _diagnostic_task ($self, $deadline, $failure, $work) {
    my $promise = Mojo::Promise->new;
    my $task = {promise => $promise, deadline => $deadline, failure => $failure, work => $work};
    my $remaining = $deadline - steady_time;
    $task->{timer} = $promise->ioloop->timer($remaining > 0 ? $remaining : 0, sub { _cancel_diagnostic($task) });
    return $task;
}

sub _run_diagnostic ($self, $task) {
    $self->{diagnostic} = $task;
    my $remaining = $task->{deadline} - steady_time;
    return $self->_finish_diagnostic($task, undef) if $remaining <= 0;

    # Use the same fork boundary as service calls so an orphaned diagnostic
    # closes inherited HTTP sockets and still has a child-owned deadline.
    my $executor = $task->{executor} = ComputeHub::HTTP::DatabaseExecutor->new(timeout => $remaining,
        work => sub ($service, $operation, $args) {
            my $pg = $self->pg;
            # The diagnostic child must never run Mojo::Pg's optional migrations.
            $pg->auto_migrate(0) if $pg->isa('Mojo::Pg');
            return {data => $task->{work}->($pg)};
        },
    );
    $executor->execute_p('diagnostics', 'snapshot', [], 0)->then(sub ($result) {
        return $executor->shutdown_p->then(sub { $self->_finish_diagnostic($task, $result->{data}) });
    });
}

sub _finish_diagnostic ($self, $task, $result) {
    delete $task->{executor};
    my $promise = $task->{promise};
    $promise->ioloop->remove($task->{timer});
    delete $self->{diagnostic};
    delete $self->{readiness} if $self->{readiness} && $self->{readiness} == $task;
    $promise->resolve(steady_time >= $task->{deadline} ? $task->{failure} : $result // $task->{failure});
    if (my $readiness = $self->{readiness}) {
        if ($readiness->{cancelled}) {
            delete $self->{readiness};
        } else {
            $self->_run_diagnostic($readiness);
        }
    }
}

sub _cancel_diagnostic ($task) {
    return if $task->{cancelled};
    $task->{cancelled} = 1;
    $task->{executor}->shutdown if $task->{executor};
    $task->{promise}->resolve($task->{failure});
}

1;

=head1 NAME

ComputeHub::Database - connection configuration and HTTP diagnostics

=head1 METHODS

=head2 pg

Return the lazily configured Mojo::Pg pool, or undef without settings.
Constructing the pool does not check server readiness.

=head2 ready_p()

Return a promise resolving to 1 if the database probe succeeds within
C<probe_timeout>, otherwise 0. Concurrent readiness calls share a probe.
Readiness preempts a scrape and waits for its child to be reaped before
opening another diagnostic connection.

=head2 metrics_p($read, $started)

Execute the zero-argument snapshot callback in a diagnostic child.
C<$started> defaults to current monotonic time. It anchors the wall-clock
budget, including scheduling. The promise resolves to the snapshot or undef
if the slot is busy, the database is unavailable or the deadline is exceeded.

=cut
