package ComputeHub::Command::lifecycle_status;
use v5.42;
use Mojo::Base 'Mojolicious::Command';
use Mojo::JSON qw(to_json);

has description => 'Show lifecycle backlog and recent worker heartbeats';
has usage => "Usage: APPLICATION lifecycle_status\n";

sub run ($self, @args) {
    die "lifecycle_status does not take arguments.\n" if @args;
    my $result = eval { $self->app->lifecycle_work->diagnostics };
    die "Lifecycle diagnostics failed.\n" unless $result && $result->{data};
    say to_json($result->{data});
}

1;
