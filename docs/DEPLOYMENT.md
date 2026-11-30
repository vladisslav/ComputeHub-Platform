# Deploy ComputeHub

[Compose](../compose.yaml) runs three services from one image. Hypnotoad handles HTTP, the dispatcher delivers committed outbox intents, and Minion executes the simulator jobs. The services connect to PostgreSQL over verified TLS. The default manifest keeps HTTP on the container network.

## Release provenance

The published `v0.1.0` image targets `linux/amd64`. It was built from source commit `0cf2f651c99c03c983a6dfb82287cf583c9f699c`, and an anonymous pull verified this immutable digest.

```text
ghcr.io/vladisslav/computehub@sha256:938c887589d2ac30a150ceaf5612aa81b9c884d6f9ae7114067a0f28bd3d2785
```

The repository snapshot presents the application and its engineering evidence. The commit above identifies the source used to build the published image. A private deployment passed migration, privilege and full lifecycle checks against the pinned release. Public application HTTPS remains unverified. [Case study](CASE-STUDY.md)

## Configure the services

Use Docker Compose 2.30 or later for raw environment files. Create a local Compose interpolation file and set `COMPUTEHUB_RELEASE_INPUTS` to its path. Replace the file locations below with absolute paths on the Docker host.

```dotenv
COMPUTEHUB_RELEASE_IMAGE=ghcr.io/vladisslav/computehub@sha256:938c887589d2ac30a150ceaf5612aa81b9c884d6f9ae7114067a0f28bd3d2785
COMPUTEHUB_APP_ENV_FILE=/path/to/app-runtime.env
COMPUTEHUB_DISPATCHER_ENV_FILE=/path/to/dispatcher-runtime.env
COMPUTEHUB_WORKER_ENV_FILE=/path/to/worker-runtime.env
COMPUTEHUB_PG_CA_FILE=/path/to/postgres-ca.pem
```

Each runtime file uses literal `KEY=value` entries for its service's `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `MOJO_SECRET` and `API_TOKEN`. Provision independent strong values for the last two settings in each service. Production requires at least 32 printable characters without spaces. Restrict file access to the deployment operator and keep these files out of source, the build context and diagnostic output. The Compose manifest sets `DB_SSLMODE=verify-full` and mounts the public CA bundle read-only. Set `DB_HOST` to the PostgreSQL certificate hostname.

From the repository root, validate the configuration without printing runtime values and pull by digest.

```sh
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" config --quiet
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" pull
```

## Initialize the database

Use dedicated roles for the app, dispatcher and worker. A separate migrator owns schema changes. From the repository root with the [locked dependencies installed](DEMO.md#install-the-locked-dependencies), provide the migrator identity and database settings through the process environment. Set `DB_SSLMODE=verify-full` and point `DB_SSLROOTCERT` at the local trust anchor. Confirm the intended target before applying migrations.

```sh
perl -S carton exec -- perl script/compute_hub db_migrate
perl -S carton exec -- perl -Ilib -MComputeHub -MComputeHub::Lifecycle::Queue -e '
  my $queue = ComputeHub::Lifecycle::Queue->from_database(ComputeHub->new->database);
  $queue->minion->backend->pg->db->query("SELECT 1");
'
```

Verify both ledgers and the runtime privileges before startup. The published release was verified with domain version 2 and Minion version 25. The runtime roles can read the ledgers and have task-specific grants. The two background roles need column-scoped update permission on node availability for row locking. [Privilege verification](CASE-STUDY.md#separating-postgresql-privileges)

## Rehearse backup and restoration

Rehearse backup and restoration in a dedicated PostgreSQL environment. Record the source identity, database and queue schema versions, restoration target, restore duration and the time allowed for recovery. Protect the backup and confirm it is readable before relying on it. Confirm the source and restore targets before running either command.

The rehearsal used PostgreSQL 19 client tools, a read-only backup identity and a separate restore identity. The source was quiescent. The custom-format dump included both domain and Minion objects. Restore into an empty and independently identified test database, apply the target runtime grants separately, and compare schema versions and representative state before starting services. The following commands assume PostgreSQL service definitions you configure with verified TLS and private credentials. `COMPUTEHUB_BACKUP_FILE` names an archive file in a directory restricted to the deployment operator.

```sh
umask 077
PGOPTIONS='-c default_transaction_read_only=on' \
  pg_dump --dbname='service=computehub_backup_source' --format=custom \
    --no-owner --no-acl --file="$COMPUTEHUB_BACKUP_FILE"
pg_restore --dbname='service=computehub_restore_target' --single-transaction \
  --exit-on-error --no-owner --no-acl "$COMPUTEHUB_BACKUP_FILE"
```

The local fixture measured 0.36 s for the dump and 0.38 s for the restore command. A comparison of 310 schema, row and sequence records matched exactly. Authenticated provision, delete and replay succeeded on the restored database, and the source fingerprint stayed unchanged. These timings describe a small synthetic fixture. Establish a separate recovery budget for the deployment database.

## Start or upgrade the deployment

For an upgrade, record the current digest and migration versions. Keep a verified compatible rollback image locally. Drain or stop the dispatcher and workers before a schema change when mixed-version compatibility is unknown. Apply migrations explicitly and validate both ledgers before starting the new services.

```sh
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" up -d
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" ps
```

Check liveness and readiness from a trusted client on the private network. The manifest publishes no host ports. Run an authenticated resource read and protected metrics check, then verify a fresh dispatcher heartbeat and Minion registration. Use the lifecycle requests and expected results from the [walkthrough](DEMO.md#exercise-capacity-replay-and-lifecycle-settlement) against the private service URL with synthetic data on a target designated for smoke writes. Check the version and digest, operation settlement, stable replay and returned capacity. If exposing HTTP externally, validate TLS termination, request limits and logging that omits credentials, query strings and bodies. Test public access independently.

## Recover from a failed activation

If liveness fails, check service state and non-secret configuration before retrying. If liveness succeeds and readiness fails, check the configured PostgreSQL route, endpoint identity and trust chain. Use protected metrics and `lifecycle_status` to distinguish a stale dispatcher or worker from blocked delivery. The dispatcher logs `lifecycle.dispatcher_heartbeat` after a successful poll. Treat a heartbeat older than 120 seconds as stale. Minion's worker heartbeat cadence is 300 seconds, and a registration is stale after 360 seconds. An empty registry indicates an absent worker. Database unavailability leaves worker state unknown.

After restoring database connectivity, check that both background services are running. Restart a worker that exited and confirm that pending work settles under its original operation ID. For an operation in `delivery_blocked`, fix the delivery problem, then rearm the intended UUID from the dispatcher service.

```sh
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" exec dispatcher \
  perl script/compute_hub lifecycle_status
docker compose --env-file "$COMPUTEHUB_RELEASE_INPUTS" exec dispatcher \
  perl script/compute_hub lifecycle_recover --operation OPERATION_UUID
```

The recovery command preserves the operation ID and provider attempt count, invalidates older deliveries and audits the intervention. Confirm the operation status before retrying after an uncertain response.

During the isolated PostgreSQL pause, the authenticated metrics call returned 503 in 2.056 s and the separate readiness call returned 503 in 2.032 s. Readiness recovered after unpause. The same rehearsal verified that protected scrapes left stored state unchanged and that guarding recovery preserved the blocked operation ID and a single terminal outcome. These are local observations under the tested fault condition.

Reverting containers is safe only with a staged compatible image and a verified schema transition. Restore the previous compatible image reference and run the same smoke after the rollback. For a first release without a compatible predecessor, stop the affected services and remove ingress according to the rollout plan while preserving data. Recover the database separately when a schema change or data repair is needed.

The local offline switch to a second compatible staged build reached readiness and authenticated checks in 2.42 s without pulling or rebuilding an image. The schema and committed workload were preserved. The first-release safe stop measured 0.20 s from Hypnotoad `QUIT` to confirmed exit after the background services had drained. The test used two builds of the same release and no public ingress. It establishes the rehearsal mechanics for a first release. A later version transition requires a compatibility and recovery check for the exact versions involved.
