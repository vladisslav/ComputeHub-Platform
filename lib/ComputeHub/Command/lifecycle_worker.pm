package ComputeHub::Command::lifecycle_worker;
use v5.42;
use Mojo::Base 'Mojolicious::Command';

use ComputeHub::Lifecycle::Queue;
use ComputeHub::Lifecycle::Worker;
use ComputeHub::Provider::Simulator;

has description => 'Run a Minion worker for simulated lifecycle operations';
has usage => "Usage: APPLICATION lifecycle_worker [--jobs 1|2]\n";

sub run ($self, @args) {
    die "Expected --jobs 1 or --jobs 2.\n"
        unless !@args || (@args == 2 && $args[0] eq '--jobs' && $args[1] =~ /\A[12]\z/);
    die "Only the simulator provider is supported.\n" unless ($ENV{COMPUTE_PROVIDER} // 'simulator') eq 'simulator';
    my $jobs = $args[1] // $ENV{WORKER_JOBS} // 2;
    die "WORKER_JOBS must be 1 or 2.\n" unless $jobs =~ /\A[12]\z/;
    my $app = $self->app;
    my $ok = eval {
        local $SIG{__WARN__} = sub { };
        my $queue = ComputeHub::Lifecycle::Queue->from_database($app->database);
        $queue->register(ComputeHub::Lifecycle::Worker->new(
            work => $app->lifecycle_work,
            provider => ComputeHub::Provider::Simulator->new(database => $app->database),
        ));
        $queue->run_worker(0 + $jobs);
        1;
    };
    die "Lifecycle worker failed. Check Minion and database configuration.\n" unless $ok;
}

1;
