package ComputeHub::Test::Postgres;
use v5.42;

use ComputeHub::Config;
use ComputeHub::Database;
use DBI ();
use Mojo::Util qw(steady_time md5_sum);

my $identity_sql = <<'SQL';
SELECT current_database() AS database_name, current_user AS role_name, current_schema() AS schema_name
SQL
my $schema_name = qr/\Acomputehub_test_[0-9a-f]{24}\z/;
my $sequence = 0;

sub test_settings ($env) {
    for my $key (qw(DB_NAME TEST_DB_HOST TEST_DB_NAME TEST_DB_USER TEST_DB_PASSWORD)) {
        my $value = $env->{$key};
        die "Invalid $key\n" unless defined $value && $value =~ /\S/ && $value !~ /[[:cntrl:]]/;
    }
    die "Integration test configuration rejected. TEST_DB_NAME must differ from DB_NAME.\n"
        if $env->{TEST_DB_NAME} eq $env->{DB_NAME};

    my %test = map { ("DB_$_", $env->{"TEST_DB_$_"}) }
        qw(HOST NAME USER PASSWORD PORT SSLMODE SSLROOTCERT);
    my $settings = eval { ComputeHub::Config::load_database(\%test, 'development') };
    unless ($settings) {
        my ($key) = $@ =~ /\AInvalid (DB_[A-Z]+)\n\z/;
        die defined $key ? "Invalid TEST_$key\n" : "Invalid test database settings\n";
    }
    if (defined(my $address = $env->{TEST_DB_HOSTADDR})) {
        die "Invalid TEST_DB_HOSTADDR\n" unless $address eq '127.0.0.1';
        $settings->{hostaddr} = $address;
    }
    return $settings;
}

sub verify_target ($db, $settings, $schema = undef) {
    _check_identity($db->query($identity_sql)->hash, $settings, $schema);
}

sub pg_for ($settings, $schema = undef) {
    _check_schema($schema) if defined $schema;
    my $pg = ComputeHub::Database->new(settings => $settings)->pg;
    if (defined $settings->{hostaddr}) {
        # libpq uses hostaddr for TCP and retains host for certificate verification.
        die "Invalid TEST_DB_HOSTADDR\n" unless $settings->{hostaddr} eq '127.0.0.1';
        $pg->dsn($pg->dsn . ';hostaddr=127.0.0.1');
    }
    $pg->search_path([$schema]) if defined $schema;
    $pg->on(connection => sub ($pg, $dbh) {
        _check_identity($dbh->selectrow_hashref($identity_sql), $settings, $schema);
        $dbh->do("SET statement_timeout = '15s'");
        $dbh->do("SET lock_timeout = '5s'");
    });
    return $pg;
}

sub with_schemas ($settings, $count, $run) {
    my @created;
    my $admin;
    my $result;
    my $phase = 'test database connection or identity verification';
    my $state;
    {
        local $SIG{INT} = local $SIG{TERM} = sub { die "Integration interrupted\n" };
        local $SIG{__WARN__} = sub { };
        $result = eval {
            $admin = pg_for($settings)->db;
            verify_target($admin, $settings);
            $phase = 'test schema creation';
            for (1 .. $count) {
                my $schema = 'computehub_test_' . substr(md5_sum(join ':', $$, steady_time, rand, ++$sequence), 0, 24);
                my $quoted = $admin->dbh->quote_identifier($schema);
                say STDERR "ComputeHub integration schema: $schema";
                $admin->query("CREATE SCHEMA $quoted");
                push @created, $schema;
            }
            $phase = 'migrations or resource checks';
            $run->(@created);
            1;
        };
        $state = $DBI::state unless $result;
    }

    my $cleanup_ok = 1;
    for my $schema (reverse @created) {
        local $SIG{__WARN__} = sub { };
        $cleanup_ok = 0 unless eval { _cleanup($admin, $settings, $schema); 1 };
    }
    die "Integration schema cleanup failed. Check the printed schema IDs.\n" unless $cleanup_ok;
    unless ($result) {
        my $detail = defined $state && $state =~ /\A[A-Z0-9]{5}\z/ && $state ne '00000'
            ? " (SQLSTATE $state)" : '';
        die "PostgreSQL integration failed during $phase$detail.\n";
    }
}

sub _cleanup ($admin, $settings, $schema) {
    _check_schema($schema);
    verify_target($admin, $settings);
    my $owned = $admin->query(
        'SELECT 1 FROM pg_catalog.pg_namespace n JOIN pg_catalog.pg_roles r ON r.oid = n.nspowner
         WHERE n.nspname = ? AND r.rolname = current_user',
        $schema,
    )->array;
    die "Integration schema ownership mismatch\n" unless $owned;

    # Drop only known tables, leaving unrelated objects and roles outside cleanup.
    for my $table (qw(minion_schedules minion_jobs minion_workers minion_locks
        simulator_receipts simulator_instances lifecycle_audit lifecycle_outbox
        lifecycle_requests lifecycle_operations instances nodes mojo_migrations)) {
        my $qualified = $admin->dbh->quote_identifier(undef, $schema, $table);
        $admin->query("DROP TABLE IF EXISTS $qualified");
    }
    my $quoted = $admin->dbh->quote_identifier($schema);
    $admin->query("DROP FUNCTION IF EXISTS $quoted.minion_jobs_notify_workers()");
    $admin->query("DROP FUNCTION IF EXISTS $quoted.minion_lock(text, integer, integer)");
    $admin->query("DROP TYPE IF EXISTS $quoted.minion_state");
    $admin->query("DROP SCHEMA $quoted");
}

sub _check_schema ($schema) {
    die "Invalid test schema\n" unless $schema =~ $schema_name;
}

sub _check_identity ($identity, $settings, $schema) {
    _check_schema($schema) if defined $schema;
    die "Integration target identity mismatch\n" unless $identity
        && ($identity->{database_name} // '') eq $settings->{name}
        && ($identity->{role_name} // '') eq $settings->{username}
        && (!defined $schema || ($identity->{schema_name} // '') eq $schema);
}

1;
