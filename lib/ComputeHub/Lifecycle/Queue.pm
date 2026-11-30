package ComputeHub::Lifecycle::Queue;
use v5.42;
use Mojo::Base -base;

use Mojo::Pg;

has 'minion';

sub from_database ($class, $database) {
    require Minion;
    my $domain = $database->pg or die "Database configuration is required.\n";
    # Minion configures its own automatic migrations. Keep that setting off the domain pool.
    my $pg = Mojo::Pg->new->dsn($domain->dsn)->username($domain->username)->password($domain->password)
        ->options({%{$domain->options}})->search_path($domain->search_path);
    $pg->on(connection => sub ($queue, $dbh) { $domain->emit(connection => $dbh) });
    return $class->new(minion => Minion->new(Pg => $pg));
}

sub enqueue ($self, $id, $generation) {
    # A failed checkout here proves the handoff never reached Minion.
    my $ready = eval { my $connection = $self->minion->backend->pg->db; !!$connection };
    return {rejected => 1} unless $ready;
    my $job = $self->minion->enqueue(computehub_lifecycle => [$id, $generation], {attempts => 1, queue => 'lifecycle'});
    return defined $job ? {job_id => $job} : {};
}

# Read the acknowledged handoff by ID. Compare dequeue and probe times on the
# queue database clock. Only a pending domain operation can use the synthetic
# stalled state to request guarded replacement.
sub job_state ($self, $id) {
    my $info = $self->minion->backend->list_jobs(0, 1, {ids => [$id]})->{jobs}[0] or return 'missing';
    return 'stalled' if $info->{state} eq 'active' && defined $info->{time} && defined $info->{started}
        && $info->{time} - $info->{started} > 60;
    return $info->{state};
}

sub register ($self, $handler) {
    $self->minion->add_task(computehub_lifecycle => sub ($job, @args) {
        return $job->fail({code => 'invalid_delivery'}) unless @args == 2
            && defined $args[0] && !ref $args[0] && $args[0] =~ /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
            && defined $args[1] && !ref $args[1] && $args[1] =~ /\A[1-9][0-9]{0,18}\z/;
        my $result = eval { $handler->perform(@args) };
        return $job->fail({code => $result ? $result->{error} : 'internal_error'}) if !$result || $result->{error};
        return $job->finish({});
    });
    return $self;
}

sub run_worker ($self, $jobs) {
    my $worker = $self->minion->worker;
    $worker->status->{queues} = ['lifecycle'];
    $worker->status->{jobs} = $jobs;
    $worker->run;
}

1;

=head1 NAME

ComputeHub::Lifecycle::Queue - Minion transport for durable lifecycle operations

=head1 METHODS

=head2 from_database($database)

Build a queue with a distinct Mojo::Pg pool using the domain connection
settings and connection hooks. Minion may apply its own migrations when it
uses the queue pool.

=head2 enqueue($id, $generation)

Submit a single-attempt job with the operation UUID and delivery generation.
Return C<{job_id => $id}> when Minion acknowledges, C<{rejected => 1}> only
when connection checkout fails before submission, or an empty hash when
Minion returns no ID. An enqueue exception propagates to the dispatcher.
The domain work service owns provider retries.

=head2 job_state($id)

Read the acknowledged job by its Minion ID. Return its state, C<missing> for
an absent job or C<stalled> for a job active for more than 60 seconds on the
queue database clock. Replacement still requires the guarded domain check.

=head2 register($handler)

Install the task on this queue and return the queue object. The handler's
C<perform> method receives the validated operation UUID and generation.
A stale delivery normally finishes in Minion without changing domain state.

=head2 run_worker($jobs)

Run a Minion worker listening only to the lifecycle queue with C<$jobs>
concurrent job slots. The call blocks for the worker's lifetime.

=cut
