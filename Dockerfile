# The same Perl ABI is required to compile and load DBD::Pg.
FROM docker.io/library/perl:5.42.3-slim-trixie@sha256:edd5c4253256b00e81992d3209e79da4d24db3d10011e556885799082a82002a AS runtime-base

RUN set -eu; \
    rm -f /etc/apt/sources.list.d/debian.sources; \
    printf '%s\n' \
        'Types: deb' \
        'URIs: https://snapshot.debian.org/archive/debian/20261128T090000Z/' \
        'Suites: trixie trixie-updates' \
        'Components: main' \
        'Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg' \
        'Check-Valid-Until: no' \
        '' \
        'Types: deb' \
        'URIs: https://snapshot.debian.org/archive/debian-security/20261128T090000Z/' \
        'Suites: trixie-security' \
        'Components: main' \
        'Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg' \
        'Check-Valid-Until: no' \
        > /etc/apt/sources.list.d/snapshot.sources; \
    apt-get -o APT::Update::Error-Mode=any update; \
    apt-cache policy libpq5 libpq-dev libzstd1; \
    apt-get install --yes --no-install-recommends \
        libpq5=17.12-0+deb13u1 libzstd1=1.5.7+dfsg-1+deb13u1; \
    rm -rf /var/lib/apt/lists/*; \
    test "$(dpkg-query -W -f='${Version}' libpq5)" = '17.12-0+deb13u1'; \
    test "$(dpkg-query -W -f='${Version}' libzstd1)" = '1.5.7+dfsg-1+deb13u1'; \
    test -s /etc/ssl/certs/ca-certificates.crt; \
    perl -MConfig -e 'die "Expected non-threaded Perl 5.42.3\n" if $^V != v5.42.3 || $Config{useithreads}'

FROM runtime-base AS build-tools

WORKDIR /opt/compute-hub
RUN set -eu; \
    apt-get -o APT::Update::Error-Mode=any update; \
    apt-get install --yes --no-install-recommends curl gcc libc6-dev make libpq-dev=17.12-0+deb13u1; \
    rm -rf /var/lib/apt/lists/*; \
    test "$(dpkg-query -W -f='${Version}' libpq-dev)" = '17.12-0+deb13u1'; \
    test "$(dpkg-query -W -f='${Version}' libpq5)" = '17.12-0+deb13u1'; \
    pg_config --version; \
    dpkg-query -W -f='${binary:Package}=${Version}\n' | LC_ALL=C sort; \
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --retry 3 --max-time 60 \
        --output /tmp/Carton-v1.0.35.tar.gz \
        https://cpan.metacpan.org/authors/id/M/MI/MIYAGAWA/Carton-v1.0.35.tar.gz; \
    printf '%s  %s\n' 9c4558ca97cd08b69fdfb52b28c3ddc2043ef52f0627b90e53d05a4087344175 \
        /tmp/Carton-v1.0.35.tar.gz | sha256sum --check; \
    perl -S cpanm --notest --mirror-only --mirror https://cpan.metacpan.org/ /tmp/Carton-v1.0.35.tar.gz; \
    test "$(perl -S carton --version)" = 'carton v1.0.35'; \
    rm /tmp/Carton-v1.0.35.tar.gz

FROM build-tools AS locked-archives
COPY cpanfile cpanfile.snapshot ./
# Fetch the exact archives over HTTPS before installing with networking disabled.
# Carton 1.0.35 otherwise keeps HTTP fallbacks even when given a HTTPS mirror.
RUN set -eu; \
    printf '%s  %s\n' 4b59e2116b956ff9880d9cf34ee432a7f877df13324baecbc0b159b41df56fb0 \
        cpanfile.snapshot | sha256sum --check; \
    perl -S carton list --distfile > /tmp/compute-hub-locked-archives; \
    test "$(wc -l < /tmp/compute-hub-locked-archives)" -eq 66; \
    xargs -P 8 -n 1 sh -ec 'curl --fail --silent --show-error --location \
        --proto "=https" --proto-redir "=https" --retry 3 --max-time 60 --create-dirs \
        --output "vendor/cache/authors/id/$1" "https://cpan.metacpan.org/authors/id/$1"' sh \
        < /tmp/compute-hub-locked-archives; \
    printf '%s\n' 'Staged 66 locked CPAN archives over HTTPS'

FROM locked-archives AS runtime-deps
# Carton v1.0.35 installs direct test-phase requirements even in deployment
# mode. Keep one snapshot and derive the runtime input with Carton's parser.
RUN --network=none set -eu; \
    mkdir /tmp/runtime-cpan; \
    perl -MModule::CPANfile -e 'my $spec = Module::CPANfile->load("cpanfile")->prereq_specs; \
        Module::CPANfile->from_prereqs({runtime => $spec->{runtime}})->save($ARGV[0]);' /tmp/runtime-cpan/cpanfile; \
    cp cpanfile.snapshot /tmp/runtime-cpan/; \
    perl -S carton install --deployment --cached \
        --cpanfile /tmp/runtime-cpan/cpanfile --path /opt/compute-hub/local

# Verification extends the locked runtime tree in its own stage, so test
# tooling is installed with the same resolver and never enters the release.
FROM runtime-deps AS verification
RUN --network=none perl -S carton install --deployment --cached
COPY lib/ lib/
COPY migrations/schema.sql migrations/
COPY script/compute_hub script/compute_hub_hypnotoad script/test_postgres_ci script/
COPY t/unit/ t/unit/
COPY t/http/ t/http/
COPY t/lib/ t/lib/
CMD ["perl", "-S", "carton", "exec", "--", "prove", "-lr", "t/unit", "t/http"]

FROM runtime-base AS runtime

WORKDIR /opt/compute-hub
# The pinned Perl base ships C headers and CPAN tools for building XS modules.
# Keep the shared libraries that Perl and DBD::Pg load at runtime.
RUN set -eu; \
    groupadd --gid 10001 computehub; \
    useradd --uid 10001 --gid 10001 --no-create-home --no-log-init \
        --home-dir /tmp --shell /usr/sbin/nologin computehub; \
    apt-get purge --yes curl make libc6-dev libc-dev-bin libcrypt-dev libssl-dev \
        linux-libc-dev rpcsvc-proto zlib1g-dev; \
    perl_core="$(perl -MConfig -e 'print "$Config{archlib}/CORE"')"; \
    rm -f "$perl_core"/*.h "$perl_core/libperl.a" \
        /usr/local/bin/cpan /usr/local/bin/cpanm /usr/local/bin/cpm

COPY --from=runtime-deps /opt/compute-hub/local/lib/perl5/ local/lib/perl5/
COPY --from=runtime-deps /opt/compute-hub/local/bin/hypnotoad local/bin/hypnotoad
COPY lib/ lib/
COPY migrations/schema.sql migrations/
COPY script/compute_hub script/compute_hub_hypnotoad script/

ENV PERL5LIB=/opt/compute-hub/local/lib/perl5 MOJO_MODE=production
USER 10001:10001
CMD ["perl", "/opt/compute-hub/local/bin/hypnotoad", "-f", "script/compute_hub_hypnotoad"]
