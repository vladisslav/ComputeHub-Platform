package ComputeHub::Command::lifecycle_dispatch;
use v5.42;
use Mojo::Base 'Mojolicious::Command';

use ComputeHub::Lifecycle::Dispatcher;
use ComputeHub::Lifecycle::Queue;

has description => 'Dispatch due lifecycle intents and recover expired work';
has usage => "Usage: APPLICATION lifecycle_dispatch [--once]\n";

sub run ($self, @args) {
    die "Expected no arguments or --once.\n" unless !@args || (@args == 1 && $args[0] eq '--once');
    my $app = $self->app;
    my $dispatcher = eval {
        ComputeHub::Lifecycle::Dispatcher->new(
            work => $app->lifecycle_work, log => $app->log,
            queue => ComputeHub::Lifecycle::Queue->from_database($app->database),
        );
    } or die "Could not initialize the lifecycle dispatcher. Check Minion and database configuration.\n";
    if (@args) {
        my $result = $dispatcher->pass;
        die "Lifecycle dispatch failed.\n" if $result->{error};
        say "Processed $result->{data} lifecycle intents.";
        return;
    }
    $dispatcher->run;
}

1;
