# ComputeHub architecture

![HTTP admission, PostgreSQL domain state, dispatcher and Minion worker](diagrams/architecture.svg)

## HTTP and PostgreSQL

Mojolicious exposes liveness and PostgreSQL readiness separately. Each HTTP worker validates resource and lifecycle requests and routes them to two lazily started DBI children with one FIFO waiting position. Each child runs one transaction at a time and reuses its own PostgreSQL connection across calls. Service arguments and results cross private local socket pairs, leaving the HTTP event loop available for health checks and other requests. Repositories issue parameterized SQL.

The migration entry point applies versioned SQL explicitly. The resource model stores nodes and standalone reservations in PostgreSQL. Creation and release share a node row lock with availability changes. Creation acquires the lock in a READ COMMITTED transaction, reads the allocated totals in a separate statement, and inserts only when all three capacity dimensions fit. Following lock acquisition, the next statement sees the preceding transaction's committed changes. The database identifies reservations by client-supplied UUID and enforces uniqueness of held names within a node by a partial index.

Node detail and lists compute current usage from records with a null release timestamp. The node page and its usage are read by one data SELECT. Release preserves history and frees capacity in the same transaction. A write with an uncertain commit outcome directs the client to read the resource before retrying.

Resource transactions set a two-second statement timeout and a one-second lock timeout locally. A single three-second monotonic deadline applies from admission through result delivery. A full queue or expiry before dispatch returns `db_busy`. A disconnected client loses its waiting position before execution. A dispatched write with an unknown result returns `write_outcome_unknown` and follows the existing reconciliation path. An executor reaps a terminated child before replacing it. Readiness and `/metrics` share a separate bounded diagnostic slot with priority for readiness.

Protected `/metrics` issues a read-only PostgreSQL snapshot with a three-second handler budget. HTTP completion events use normalized route templates, status, duration and PID. Measurement runs merge the events across worker generations and compare them with separate client-side timeout counts. The `http.database` event records admission state, queue wait, cold connection or warm checkout, and execution excluding checkout. Executor and backend PIDs allow reuse to be checked across requests. One measurement placed PostgreSQL on a remote VPS and connected local application workers through SSH. A separate measurement used a co-located VPS fixture. [Case study](CASE-STUDY.md#co-located-vps-verification)

## Asynchronous lifecycle

![Instance lifecycle from provisioning through release](diagrams/instance-lifecycle.svg)

Standalone reservations and managed instances share allocation accounting. The API checks their ownership, and standalone routes cannot change managed allocations. The lifecycle API writes the instance transition, operation, idempotency record, audit event, and outbox intent in one transaction. A partial unique index permits one active operation per instance.

![Durable handoff from the outbox to Minion and fenced worker execution](diagrams/outbox-minion.svg)

The dispatcher advances a delivery generation when it replaces a handoff. Only the current generation can claim a worker lease. PostgreSQL is authoritative for the operation and its provider attempts. Minion provides queue delivery with a single attempt per job. A visibility probe may replace an acknowledged job active for more than 60 seconds with no committed domain claim. The existing generation and job checks arbitrate a late claim. The application retries provider work through durable outbox intents. After three potentially successful handoffs while awaiting a claim, unresolved delivery can be blocked and recovered with the guarded operator command.

The worker carries a fencing token from its claim. The simulator takes the operation lock and validates the token and lease before applying an effect. It stores the simulated state and receipt in the same PostgreSQL transaction. A later worker can reconcile the receipt after a crash. Domain finalization checks the current fence and uses the node, instance, and operation lock order. An uncertain deletion keeps capacity allocated.

### Worker lease and future real providers

The fixed 30-second worker lease fits the simulator's short database operations. PostgreSQL time determines expiry. A worker can remain alive after expiry or lose its database connection during a provider call. A new claimant can recover a durable simulator receipt, and the simulator can fence stale work inside PostgreSQL.

A real provider may complete a previously accepted request after the worker loses its lease. Before integrating one, add renewal that updates an unexpired lease only while the operation is running under the same fencing token. Renew well before expiry, for example at one third of the lease duration. Bound each renewal and the total operation deadline. Failed renewal stops new provider actions and finalization for the old claimant.

Use a stable operation ID as the provider's idempotency key. Use provider-side fencing where supported. Reconcile the provider's recorded operation and actual instance state after a timeout, crash, or lost lease before repeating a side effect or releasing capacity. Verify these rules with delayed responses, a paused stale worker, renewal failures, and a provider effect that completed after the last acknowledged heartbeat.

- [0001-reservation-identity-and-lifecycle.md](adr/0001-reservation-identity-and-lifecycle.md)
- [0002-durable-lifecycle-job-delivery.md](adr/0002-durable-lifecycle-job-delivery.md)
- [0003-postgresql-connection-budget.md](adr/0003-postgresql-connection-budget.md)

## Deployment topology

Compose runs Hypnotoad, the outbox dispatcher and the Minion worker as separate services built from one image. Each service uses a dedicated PostgreSQL role and verifies the server certificate and hostname. A separate migration identity prepares the application and Minion schemas before service startup. The checked-in Compose manifest keeps HTTP on the container network. The local demo binds HTTP to loopback and uses a disposable database. [Deployment](DEPLOYMENT.md) · [Demo](DEMO.md)

## Verification environment

GitHub Actions uses the Carton snapshot to install the same application and verification distributions in two jobs. Unit and HTTP tests run independently of PostgreSQL. The PostgreSQL job starts a digest-pinned container bound to runner loopback, generates a per-run CA for `localhost`, and gives the test login access to a disposable database. Before migrations it verifies `verify-full` and rejects the wrong hostname and an unrelated CA. Guarded test helpers create and clean up generated schemas. The fixture checks for leftover schemas and public application tables before removing the container.

Required PostgreSQL integration runs validate TAP and require executed checks in each file. Process, fault, load, and reload drills retain their separate opt-ins. Each job reports advisory application coverage for the data it collected and identifies missing modules and unobserved subprocess paths.

## Source map

| Follow | Entry points in the checkout |
|---|---|
| HTTP and guarded admission | `lib/ComputeHub.pm`, `lib/ComputeHub/HTTP/DatabaseAdmission.pm`, `lib/ComputeHub/HTTP/DatabaseExecutor.pm` |
| Resource consistency | `lib/ComputeHub/Service/Resources.pm`, `lib/ComputeHub/Repository/Resources.pm`, `migrations/schema.sql` |
| Lifecycle delivery and recovery | `lib/ComputeHub/Lifecycle/Dispatcher.pm`, `lib/ComputeHub/Lifecycle/Worker.pm`, `lib/ComputeHub/Provider/Simulator.pm` |
| Browser simulation and Live REST | `console/src/simulation.ts`, `console/src/scenarios.ts`, `console/src/rest.ts`, `console/server/proxy.ts` |

[Console guide](CONSOLE.md) · [OpenAPI contract](openapi.yaml) · [Reproduce the checks](TESTING.md)
