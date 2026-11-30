package ComputeHub::Command::db_migrate;
use v5.42;
use Mojo::Base 'Mojolicious::Command';

has description => 'Apply the ComputeHub database migrations';
has usage => "Usage: APPLICATION db_migrate\n";

sub run ($self, @args) {
    die "db_migrate does not take arguments.\n" if @args;

    my $source = $self->app->home->child('migrations', 'schema.sql');
    unless (-e $source) {
        say 'No migrations are defined.';
        return;
    }

    die "Invalid migration source.\n" unless -f $source;
    die "Database migrations are disabled in test mode.\n" if $self->app->mode eq 'test';
    my $pg = $self->app->database->pg or die "Database configuration is required for migrations.\n";

    my $success = eval {
        $pg->migrations->name('computehub')->from_file($source)->migrate;
        1;
    };
    die "Database migration failed.\n" unless $success;
    say 'Database migrations are up to date.';
}

1;
