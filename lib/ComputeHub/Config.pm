package ComputeHub::Config;
use v5.42;
use Socket qw(AF_INET6 inet_pton);

use constant EXAMPLE_HOST => 'postgresql-ACCOUNT.alwaysdata.net';

sub load ($env, $mode = _value($env, 'MOJO_MODE') // 'development') {
    my $settings = load_application($env, $mode);
    $settings->{database} = load_database($env, $mode);
    return $settings;
}

sub load_application ($env, $mode) {
    die "Invalid MOJO_MODE\n" unless $mode =~ /\A(?:development|test|production)\z/;

    my $secret = _value($env, 'MOJO_SECRET');
    my $token  = _value($env, 'API_TOKEN');
    if ($mode eq 'production') {
        die "Invalid MOJO_SECRET\n" unless defined $secret && $secret =~ /\A[!-~]{32,}\z/;
        die "Invalid API_TOKEN\n" unless defined $token && $token =~ /\A[!-~]{32,}\z/;
    }

    return {
        mode        => $mode,
        mojo_secret => $secret,
        api_token   => $token,
    };
}

sub load_database ($env, $mode) {
    return undef if $mode eq 'test';

    my $port = _value($env, 'DB_PORT') // '5432';
    die "Invalid DB_PORT\n" unless $port =~ /\A[0-9]{1,5}\z/ && $port >= 1 && $port <= 65535;

    my $sslmode = _value($env, 'DB_SSLMODE') // 'verify-full';
    die "Invalid DB_SSLMODE\n" unless $sslmode eq 'verify-full';

    my $host = _value($env, 'DB_HOST');
    my ($name, $username, $password, $ca_file) =
        map { _value($env, $_) } qw(DB_NAME DB_USER DB_PASSWORD DB_SSLROOTCERT);
    return undef unless (defined $host && $host ne EXAMPLE_HOST)
        || grep { defined } ($name, $username, $password, $ca_file);

    die "Invalid DB_HOST\n" unless defined $host && $host ne EXAMPLE_HOST && _valid_host($host);
    my %values = (DB_NAME => $name, DB_USER => $username, DB_PASSWORD => $password);
    for my $key (qw(DB_NAME DB_USER DB_PASSWORD)) {
        die "Invalid $key\n" unless defined $values{$key} && $values{$key} =~ /\S/
            && $values{$key} !~ /[[:cntrl:]]/;
    }
    die "Invalid DB_SSLROOTCERT\n" if defined $ca_file && ($ca_file !~ /\S/ || $ca_file =~ /[[:cntrl:]]/);

    return {
        host => $host, port => 0 + $port, name => $name, username => $username,
        password => $password, sslmode => $sslmode, sslrootcert => $ca_file,
    };
}

sub _valid_host ($host) {
    return defined inet_pton(AF_INET6, $host) if $host =~ /:/ && $host =~ /\A[0-9a-f:.]+\z/i;
    return 0 if length($host) > 253;
    my $label = qr/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/i;
    return $host =~ /\A$label(?:\.$label)*\.?\z/;
}

sub _value ($env, $name) {
    my $value = $env->{$name};
    return defined $value && length($value) ? $value : undef;
}

1;
