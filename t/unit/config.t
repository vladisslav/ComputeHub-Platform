use v5.42;
use Test2::V0;
use ComputeHub::Config;

my %database = (
    DB_HOST     => 'postgresql-example.invalid',
    DB_NAME     => 'compute_example',
    DB_USER     => 'example_role',
    DB_PASSWORD => 'synthetic database secret',
);

is ComputeHub::Config::load({}), hash {
    field mode => 'development';
    field database => undef;
    etc;
}, 'development starts with no database';

is ComputeHub::Config::load({
    DB_HOST => 'postgresql-ACCOUNT.alwaysdata.net', DB_PORT => '5432',
    DB_SSLMODE => 'verify-full', DB_NAME => '', DB_USER => '', DB_PASSWORD => '',
})->{database}, undef, 'unchanged example settings leave the database disabled';

is ComputeHub::Config::load({
    TEST_DB_HOST => $database{DB_HOST}, TEST_DB_NAME => 'compute_test',
    TEST_DB_USER => $database{DB_USER}, TEST_DB_PASSWORD => 'synthetic test secret',
})->{database}, undef, 'the application never uses test credentials';

is ComputeHub::Config::load({%database, MOJO_MODE => 'test'})->{database}, undef,
    'test mode does not fall back to the development database';

is ComputeHub::Config::load({%database, DB_SSLROOTCERT => '/tmp/example CA.pem'})->{database}, {
    host => $database{DB_HOST}, port => 5432, name => $database{DB_NAME},
    username => $database{DB_USER}, password => $database{DB_PASSWORD},
    sslmode => 'verify-full', sslrootcert => '/tmp/example CA.pem',
}, 'complete settings default to TLS with hostname verification';

like dies { ComputeHub::Config::load({ DB_HOST => $database{DB_HOST} }) },
    qr/DB_NAME/, 'partial configuration identifies the missing variable';

for my $port ('0', '65536', '1234;node', '42\n') {
    my $error = dies { ComputeHub::Config::load({%database, DB_PORT => $port}) };
    is $error, "Invalid DB_PORT\n", 'an invalid port is reported without its value';
}

like dies { ComputeHub::Config::load({%database, DB_SSLMODE => 'require'}) },
    qr/DB_SSLMODE/, 'remote connections require hostname verification';

for my $host ('/tmp/socket', 'example.invalid,second.invalid', 'postgresql://example.invalid') {
    is dies { ComputeHub::Config::load({%database, DB_HOST => $host}) },
        "Invalid DB_HOST\n", 'only a single host is accepted';
}

is dies { ComputeHub::Config::load({%database, DB_HOST => 'postgresql-ACCOUNT.alwaysdata.net'}) },
    "Invalid DB_HOST\n", 'the example hostname is rejected with real settings';

is dies { ComputeHub::Config::load({MOJO_MODE => 'production'}) },
    "Invalid MOJO_SECRET\n", 'production requires a signing secret';
is dies { ComputeHub::Config::load({MOJO_MODE => 'production', MOJO_SECRET => 'short-secret'}) },
    "Invalid MOJO_SECRET\n", 'production rejects a short secret without exposing it';
is dies { ComputeHub::Config::load({MOJO_MODE => 'production', MOJO_SECRET => 'a' x 40}) },
    "Invalid API_TOKEN\n", 'production requires an API token';

is ComputeHub::Config::load({MOJO_MODE => 'production', MOJO_SECRET => 'a' x 40, API_TOKEN => 'b' x 40}),
    hash { field mode => 'production'; field database => undef; etc; },
    'production can start with credentials for the app and no database';

done_testing;
