package ComputeHub::Test::PostgresLoad;
use v5.42;

use ComputeHub::Test::Postgres;
use Fcntl qw(O_APPEND O_CREAT O_WRONLY);
use List::Util qw(max);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::UserAgent;
use Mojo::Util qw(steady_time);
use POSIX qw(ceil);
use Time::HiRes qw(usleep);

use constant CLIENT_DEADLINE => 5;
use constant SAMPLE_DELAY => 1;
use constant WORKLOAD_SESSION_BUDGET => 19;
use constant AGGREGATE_SESSION_BUDGET => 24;

# Add a run-specific tag after the guard has verified the TLS target and schema.
# The Minion pool inherits this callback through Lifecycle::Queue.
sub tagged_pg ($settings, $schema, $label) {
    my $pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
    my $name = "$schema-$label";
    $pg->on(connection => sub ($pg, $dbh) {
        $dbh->selectrow_array("SELECT set_config('application_name', ?, false)", undef, $name);
    });
    return $pg;
}

# Sample in a separate process so waiting for PostgreSQL cannot delay HTTP starts.
# Count every same-role client session, including connections to other databases.
sub sample_sessions ($settings, $schema, $file) {
    my $db = tagged_pg($settings, $schema, 'sampler')->db;
    my $requested;
    local $SIG{USR1} = sub { $requested = 1 };
    while (1) {
        my $trigger = $requested ? 'on_demand' : 'periodic';
        $requested = 0;
        my $at = steady_time();
        my $sample = $db->query(<<'SQL', "$schema-", "$schema-sampler")->hash;
SELECT count(*)::int AS aggregate,
       count(*) FILTER (WHERE starts_with(application_name, ?) AND application_name <> ?)::int AS workload,
       count(*) FILTER (WHERE pid = pg_backend_pid())::int AS sampler,
       count(*) FILTER (WHERE datname = current_database())::int AS target_database
FROM pg_catalog.pg_stat_activity
WHERE usename = current_user AND backend_type = 'client backend'
SQL
        append_record($file, {at => $at, trigger => $trigger, %$sample});
        usleep(SAMPLE_DELAY * 1_000_000) unless $requested;
    }
}

# The role and server settings are observable from PostgreSQL. The separate
# provider cap must be confirmed outside this harness.
sub session_limits ($db) {
    return $db->query(<<'SQL')->hash;
SELECT nullif(rolconnlimit, -1) AS role_limit,
       current_setting('max_connections')::int AS server_limit
FROM pg_catalog.pg_roles WHERE rolname = current_user
SQL
}

# Write each small JSON record in a single append so independent workers can
# report their timings without sharing buffers or holding a database lock.
sub append_record ($file, $row) {
    sysopen(my $output, $file, O_WRONLY | O_CREAT | O_APPEND, 0600) or die "Measurement output could not be opened\n";
    my $bytes = encode_json($row) . "\n";
    my $written = syswrite($output, $bytes);
    die "Measurement record could not be written\n" unless defined $written && $written == length $bytes;
    close $output or die "Measurement output could not be closed\n";
}

# An active sampler may be appending the final line while the controller reads.
sub records ($file) {
    return [] unless -e $file;
    open my $input, '<', $file or die "Measurement output could not be opened\n";
    my @rows;
    while (my $line = <$input>) {
        last unless $line =~ /\n\z/;
        my $row = eval { decode_json($line) };
        die "Invalid measurement record\n" unless ref $row eq 'HASH';
        push @rows, $row;
    }
    close $input or die "Measurement output could not be closed\n";
    return \@rows;
}

# Wait for an observable process or database barrier without extending its deadline.
sub await_condition ($name, $budget, $check) {
    my $deadline = steady_time() + $budget;
    while (steady_time() < $deadline) {
        my $result = $check->();
        return $result if $result;
        usleep(100_000);
    }
    die "Timed out waiting for $name\n";
}

# Schedule attempts at fixed offsets. If the in-flight cap is reached, report
# the unsent attempt as a failure rather than queueing work past its time slot.
# A zero interval starts the entire contention burst at once.
sub http_phase ($port, $token, $requests, $interval, $limit) {
    my $ua = Mojo::UserAgent->new(request_timeout => CLIENT_DEADLINE, connect_timeout => CLIENT_DEADLINE,
        inactivity_timeout => CLIENT_DEADLINE, max_connections => 0);
    my $loop = Mojo::IOLoop->singleton;
    my $started = steady_time();
    my $duration = @$requests * $interval;
    my $schedule_open = $duration > 0;
    my ($in_flight, $peak) = (0, 0);
    my @rows;
    my $record = sub ($row) {
        push @rows, $row;
        $loop->stop if !$schedule_open && @rows == @$requests;
    };
    for my $index (0 .. $#$requests) {
        my $request = $requests->[$index];
        $loop->timer($interval * $index => sub {
            if ($interval && steady_time() - $started >= ($index + 1) * $interval) {
                return $record->({request => $request, outcome => 'missed_start'});
            }
            return $record->({request => $request, outcome => 'client_limit'}) if $in_flight >= $limit;
            $peak = max($peak, ++$in_flight);
            my $sent = steady_time();
            my %headers = (Authorization => "Bearer $token", Connection => 'close');
            $headers{'Idempotency-Key'} = $request->{key} if defined $request->{key};
            my @body = exists $request->{body} ? (json => $request->{body}) : ();
            my $tx = $ua->build_tx($request->{method}, "http://127.0.0.1:$port$request->{path}", \%headers, @body);
            $ua->start($tx => sub ($ua, $response) {
                --$in_flight;
                my $elapsed = steady_time() - $sent;
                my $code = $response->res->code;
                my $error = $response->error;
                my $outcome = 'response';
                if (!defined($code) || ($error && !$error->{code})) {
                    $outcome = ($error->{message} // '') =~ /timeout/i ? 'timeout' : 'transport';
                }
                $elapsed = max($elapsed, CLIENT_DEADLINE) if $outcome eq 'timeout';
                my $body = defined $code ? eval { $response->res->json } : undef;
                $record->({request => $request, outcome => $outcome, seconds => $elapsed, status => $code,
                    request_id => $response->res->headers->header('X-Request-ID'), body => $body});
            });
        });
    }
    if ($schedule_open) {
        $loop->timer($duration => sub {
            $schedule_open = 0;
            $loop->stop if @rows == @$requests;
        });
    }
    if (@$requests) {
        my $watchdog = $loop->timer($duration + CLIENT_DEADLINE + 1 => sub { $loop->stop });
        $loop->start;
        $loop->remove($watchdog);
        die "HTTP fixture did not finish on time\n" unless @rows == @$requests && !$schedule_open;
    }
    return {started => $started, seconds => steady_time() - $started, peak => $peak, rows => \@rows};
}

# Report nearest-rank percentiles for completed samples only. Summaries preserve
# all attempts in the denominator and retain timeout lower bounds separately.
sub distribution ($values) {
    my @sorted = sort { $a <=> $b } @$values;
    return {samples => 0} unless @sorted;
    return {samples => scalar @sorted, max => 0 + $sorted[-1], p50 => 0 + $sorted[ceil(@sorted * 0.5) - 1],
        p95 => 0 + $sorted[ceil(@sorted * 0.95) - 1], p99 => 0 + $sorted[ceil(@sorted * 0.99) - 1],
        p99_descriptive_only => @sorted < 100 ? 1 : 0};
}

sub summarizes ($rows) {
    my (%status, %outcome, %errors);
    my (@completed, @elapsed);
    my $good = 0;
    for my $row (@$rows) {
        ++$outcome{$row->{outcome}};
        push @elapsed, $row->{seconds} if defined $row->{seconds};
        next unless $row->{outcome} eq 'response';
        ++$status{$row->{status}};
        my $code = error_code($row);
        ++$errors{$code} if defined $code;
        push @completed, $row->{seconds};
        ++$good if $row->{status} == $row->{request}{expected} && $row->{seconds} <= $row->{request}{target};
    }
    return {attempts => scalar @$rows, within_target => $good, statuses => \%status, outcomes => \%outcome, error_codes => \%errors,
        completed_seconds => distribution(\@completed), max_attempt_seconds => @elapsed ? max(@elapsed) : undef,
        timeout_lower_bound_seconds => CLIENT_DEADLINE};
}

# Return a sanitized error code for aggregation without retaining response text.
sub error_code ($row) {
    my $body = $row->{body};
    return undef unless ref $body eq 'HASH' && ref $body->{error} eq 'HASH';
    my $code = $body->{error}{code};
    return defined $code && !ref $code && $code =~ /\A[a-z_]{1,70}\z/ ? $code : undef;
}

1;
