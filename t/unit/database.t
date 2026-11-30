use v5.42;
use Test2::V0;
use Time::HiRes qw(sleep);
use ComputeHub::Database;
use File::Temp qw(tempdir);
use IO::Select;
use Mojo::IOLoop;
use POSIX qw(_exit);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);

{
    package Local::ProbePg;
    use v5.42;
    use Mojo::Base -base;
    has 'on_query';
    sub db ($self) { $self }
    sub query ($self, $sql) {
        die 'Unexpected probe SQL' unless $sql eq 'SELECT 1';
        $self->on_query->();
        return $self;
    }
    sub array ($self) { [1] }
}

is ComputeHub::Database->new->ready_p->AWAIT_WAIT, 0, 'an unconfigured database is unavailable';

my $password = q{synthetic password with 'quotes' and ;};
my $pg = ComputeHub::Database->new(settings => {
    host => 'example.invalid', port => 5432, name => q{db';name}, username => 'test-role',
    password => $password, sslmode => 'verify-full', sslrootcert => q{/tmp/Example's CA;1.pem},
})->pg;
is $pg->dsn, q{dbi:Pg:host='example.invalid';port='5432';dbname='db\';name';sslmode='verify-full';gssencmode='disable';connect_timeout='2';sslrootcert='/tmp/Example\'s CA;1.pem'},
    'libpq settings are quoted and use verified TLS';
is $pg->username, 'test-role', 'username is a driver argument';
is $pg->password, $password, 'password is a separate driver argument';
ok !$pg->auto_migrate, 'database construction leaves automatic migrations disabled';

my $database = ComputeHub::Database->new(pg => Local::ProbePg->new(on_query => sub { }));
my $first = $database->ready_p;
ok $first == $database->ready_p, 'concurrent requests share the in-flight probe';
is $first->AWAIT_WAIT, 1, 'the subprocess runs the readiness query';

my $failed = ComputeHub::Database->new(pg => Local::ProbePg->new(on_query => sub { die "driver secret\n" }));
is $failed->ready_p->AWAIT_WAIT, 0, 'the subprocess returns a sanitized failure';

my $stalled = ComputeHub::Database->new(probe_timeout => 0.03,
    pg => Local::ProbePg->new(on_query => sub { sleep 1; }));
is $stalled->ready_p->AWAIT_WAIT, 0, 'the parent bounds a stalled probe';

subtest 'readiness preempts a scrape and waits for its child to exit' => sub {
    my $db = ComputeHub::Database->new(pg => Local::ProbePg->new(on_query => sub { }));
    my $scrape = $db->metrics_p(sub { sleep 5; return {pending_deliveries => 1} });
    my $ready;
    Mojo::IOLoop->next_tick(sub { $ready = $db->ready_p });
    is $scrape->AWAIT_WAIT, undef, 'readiness cancels the current scrape';
    is $db->metrics_p(sub { die "A contending scrape ran\n" })->AWAIT_WAIT, undef,
        'a second scrape cannot take the slot from readiness';
    is $ready->AWAIT_WAIT, 1, 'readiness completes after cancellation';
    is $db->metrics_p(sub { {pending_deliveries => 2} })->AWAIT_WAIT, {pending_deliveries => 2},
        'a later scrape can use the slot';
};

subtest 'a diagnostic closes inherited sockets and is bounded after worker loss' => sub {
    my $directory = tempdir(CLEANUP => 1);
    my ($started, $finished) = map { "$directory/$_" } qw(started finished);
    socketpair(my $application, my $client, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die 'socketpair failed';
    my $worker = fork // die 'fork failed';
    if (!$worker) {
        close $client;
        my $db = ComputeHub::Database->new(probe_timeout => 0.3, pg => Local::ProbePg->new(on_query => sub {
            open my $marker, '>', $started or _exit(2);
            close $marker;
            sleep 0.7;
            open $marker, '>', $finished or _exit(2);
            close $marker;
        }));
        $db->ready_p;
        # Simulate abrupt parent exit while the probe is inside the query.
        Mojo::IOLoop->recurring(0.01 => sub { _exit(0) if -e $started });
        Mojo::IOLoop->timer(1 => sub { _exit(1) });
        Mojo::IOLoop->start;
        _exit(1);
    }
    close $application;
    waitpid $worker, 0;
    is $?, 0, 'the HTTP worker exited after the probe started';
    my @readable = IO::Select->new($client)->can_read(0.15);
    ok @readable && $client->sysread(my $buffer, 1) == 0, 'the diagnostic does not hold an inherited client socket';
    sleep 0.8;
    ok !-e $finished, 'an orphaned diagnostic cannot outlive its deadline';
};

done_testing;
