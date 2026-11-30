use v5.42;
use Mojo::File qw(tempdir);
use Test2::V0;
use ComputeHub;
use ComputeHub::Command::db_migrate;

{
    package Local::Migrations;
    use v5.42;
    use Mojo::Base -base;
    has calls => sub { [] };
    has 'failure';
    sub pg ($self) { $self }
    sub migrations ($self) { $self }
    sub name ($self, $name) {
        push @{$self->calls}, $name;
        return $self;
    }
    sub from_file ($self, $file) {
        push @{$self->calls}, $file->slurp;
        return $self;
    }
    sub migrate ($self) {
        die $self->failure if defined $self->failure;
        push @{$self->calls}, 'migrated';
        return $self;
    }
}

sub output_of ($command, @args) {
    my $output = '';
    open my $stdout, '>', \$output or die $!;
    local *STDOUT = $stdout;
    $command->run(@args);
    return $output;
}

local %ENV = (MOJO_MODE => 'development');
my $home = tempdir;
my $backend = Local::Migrations->new;
my $app = ComputeHub->new(home => $home, database => $backend);
my $command = ComputeHub::Command::db_migrate->new(app => $app);
is output_of($command), "No migrations are defined.\n", 'a missing source is a successful no-op';
is $backend->calls, [], 'a missing source leaves the migration backend unused';

{
    local $ENV{DB_HOST} = 'postgresql-partial.invalid';
    my $output;
    is dies {
        my $partial_app = ComputeHub->new(home => $home);
        $output = output_of(ComputeHub::Command::db_migrate->new(app => $partial_app));
    }, undef, 'an incomplete database does not abort startup';
    is $output, "No migrations are defined.\n", 'an incomplete database is irrelevant when the migration file is absent';
}

my $sql = "-- 1 up\nSELECT 1;\n";
$home->child('migrations')->make_path->child('schema.sql')->spurt($sql);
my $app_without_db = ComputeHub->new(home => $home);
my $unconfigured = ComputeHub::Command::db_migrate->new(app => $app_without_db);
is dies { $unconfigured->run }, "Database configuration is required for migrations.\n",
    'a migration with no development database fails closed';
{
    local $ENV{DB_HOST} = 'postgresql-partial.invalid';
    my $partial_app = ComputeHub->new(home => $home);
    my $partial_command = ComputeHub::Command::db_migrate->new(app => $partial_app);
    is dies { $partial_command->run }, "Invalid DB_NAME\n",
        'a migration with incomplete settings reports only the missing variable';
}
is dies { $command->app->mode('test'); $command->run }, "Database migrations are disabled in test mode.\n",
    'test mode cannot run migrations against the development database';
$command->app->mode('development');
is dies { $command->run('--test') }, "db_migrate does not take arguments.\n",
    'unknown arguments cannot redirect migrations to another database';
is $backend->calls, [], 'invalid arguments leave the backend unused';

is output_of($command), "Database migrations are up to date.\n", 'the command reports success';
is $backend->calls, ['computehub', $sql, 'migrated'], 'the command delegates the source to the migration backend';

$backend->failure("Connection failed with synthetic credentials.\n");
is dies { $command->run }, "Database migration failed.\n", 'migration failures omit credential and connection details';

done_testing;
