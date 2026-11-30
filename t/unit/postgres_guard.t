use v5.42;
use lib 't/lib';
use Test2::V0;
use ComputeHub::Test::Postgres;
use Mojo::Pg;

my %env = (
    DB_NAME => 'dev', DB_USER => 'dev_role',
    TEST_DB_HOST => 'isolated.invalid', TEST_DB_NAME => 'isolated',
    TEST_DB_USER => 'test_role', TEST_DB_PASSWORD => 'synthetic',
);
my $settings = ComputeHub::Test::Postgres::test_settings(\%env);
is $settings->{name}, 'isolated', 'dedicated database selected';
is $settings->{username}, 'test_role', 'dedicated role selected';
is $settings->{sslmode}, 'verify-full', 'TLS verification defaults to verify-full';
for my $key (qw(DB_NAME TEST_DB_HOST TEST_DB_NAME TEST_DB_USER TEST_DB_PASSWORD)) {
    my %missing = %env;
    delete $missing{$key};
    like dies { ComputeHub::Test::Postgres::test_settings(\%missing) }, qr/\AInvalid $key\n\z/,
        "requires $key before opening a connection";
}
is dies { ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_NAME => 'dev'}) },
    "Integration test configuration rejected. TEST_DB_NAME must differ from DB_NAME.\n",
    'reports the database key pair without its value';
my $shared_settings;
is dies { $shared_settings = ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_USER => 'dev_role'}) },
    undef, 'a distinct database can use the same login';
is $shared_settings && $shared_settings->{username}, 'dev_role', 'shared login is taken from explicit test settings';
my %no_demo_role = %env;
delete $no_demo_role{DB_USER};
ok lives { ComputeHub::Test::Postgres::test_settings(\%no_demo_role) },
    'development role is irrelevant to test configuration';
is dies { ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_NAME => 'dev', TEST_DB_USER => 'dev_role'}) },
    "Integration test configuration rejected. TEST_DB_NAME must differ from DB_NAME.\n",
    'shared login cannot make the development database a valid target';
like dies { ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_SSLMODE => 'disable'}) },
    qr/Invalid TEST_DB_SSLMODE/, 'rejects insecure SSL mode';
my $tunnel = ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_HOSTADDR => '127.0.0.1'});
like ComputeHub::Test::Postgres::pg_for($tunnel)->dsn, qr/host='isolated\.invalid'.*;hostaddr=127\.0\.0\.1\z/,
    'a loopback tunnel keeps the configured TLS name and pins the TCP address';
like dies { ComputeHub::Test::Postgres::test_settings({%env, TEST_DB_HOSTADDR => '192.0.2.1'}) },
    qr/Invalid TEST_DB_HOSTADDR/, 'a test tunnel can only pin a loopback address';

{
    package Local::Identity;
    sub query ($self, $sql) { $self }
    sub hash ($self) { $self }
    sub selectrow_hashref ($self, $sql) { $self }
    sub do ($self, $sql) { push @{$self->{applied}}, $sql; 1 }
}

my $schema = 'computehub_test_' . 'a' x 24;
my $identity = bless {
    database_name => 'isolated', role_name => 'test_role', schema_name => $schema,
}, 'Local::Identity';

my $admin_pg = ComputeHub::Test::Postgres::pg_for($settings);
is ref($admin_pg), 'Mojo::Pg', 'the test runner receives the PostgreSQL pool';
my $schema_pg = ComputeHub::Test::Postgres::pg_for($settings, $schema);
is ref($schema_pg), 'Mojo::Pg', 'schema-scoped callers also receive a pool';
if (ref($schema_pg) eq 'Mojo::Pg') {
    is $schema_pg->search_path, [$schema], 'every new connection is scoped to the test schema';
    ok lives { $schema_pg->emit(connection => $identity) }, 'the connection event accepts the verified identity';
    is $identity->{applied}, ["SET statement_timeout = '15s'", "SET lock_timeout = '5s'"],
        'the verified connection gets bounded statement and lock waits';
    my $wrong = bless {%$identity, schema_name => 'public', applied => []}, ref $identity;
    like dies { $schema_pg->emit(connection => $wrong) }, qr/identity mismatch/,
        'connection event fails closed for the wrong schema';
    is $wrong->{applied}, [], 'settings are applied only after identity verification';
}

{
    no warnings 'redefine';
    local *ComputeHub::Test::Postgres::pg_for = sub { die "synthetic private driver detail\n" };
    is dies { ComputeHub::Test::Postgres::with_schemas($settings, 1, sub { die 'unexpected test run' }) },
        "PostgreSQL integration failed during test database connection or identity verification.\n",
        'the runner reports the failure stage without driver details';
}

ok lives { ComputeHub::Test::Postgres::verify_target($identity, $settings, $schema) },
    'matching server-side database, role and schema pass';
for my $key (qw(database_name role_name schema_name)) {
    my $other = bless {%$identity, $key => 'other'}, ref $identity;
    like dies { ComputeHub::Test::Postgres::verify_target($other, $settings, $schema) },
        qr/identity mismatch/, "rejects the wrong $key";
}
like dies { ComputeHub::Test::Postgres::verify_target($identity, $settings, 'public') },
    qr/Invalid test schema/, 'rejects a shared schema name';

my $version = Mojo::Pg->new->migrations->from_file('migrations/schema.sql')->latest;
is $version, 2, 'the real SQL source supplies the lifecycle migration';

done_testing;
