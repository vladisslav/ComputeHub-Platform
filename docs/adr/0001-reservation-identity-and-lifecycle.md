# ADR 0001 — Reservation identity and lifecycle ownership

**Status** Accepted on 2026-11-26

## Context

ComputeHub needs to preserve allocation history and let clients reconcile a lost HTTP response. Released names should be available for future reservations. Provisioning and deletion will run asynchronously, so allocation must survive a pending or uncertain provider operation.

## Decision

- Resource Model exposes standalone reservations under `/v1/reservations`. The client supplies a UUID and an explicit node. The UUID remains bound to the original record after release. An exact replay of a held reservation returns that record. A replay with changed parameters or a released UUID returns 409. A lost creation response can be reconciled by reading the reservation by UUID.
- The database enforces name uniqueness per node among rows with `released_at IS NULL`. A different UUID may reuse a released name. The same predicate defines held capacity in node usage. Release sets `released_at` and the state together in a transaction using the shared node lock.
- Asynchronous Lifecycle will own provider-managed instances under `/v1/instances`. A single POST reserves capacity and records a provisioning operation. DELETE records a deletion operation. Both return 202 with an operation ID. The lifecycle service retains capacity while provisioning or deletion is pending or uncertain. It releases the allocation under the node lock only after the provider confirms removal or confirms that the instance does not exist.
- The reservations API remains for standalone holds. The lifecycle service must enforce ownership in the database write transaction before any transition or release. Reservation routes may release standalone holds only, including when presented with a known lifecycle-managed UUID. If a later feature permits claiming an existing hold, the ownership change and the start of the lifecycle must be atomic.

## Consequences

The UUID separates retry identity from a reusable display name. Retained records preserve identity and support future operation and audit references. Any future archival policy must preserve UUID non-reuse. Standalone reservations require a separate decision to become provisionable. The standard instance creation flow will use one request and apply [0002-durable-lifecycle-job-delivery.md](0002-durable-lifecycle-job-delivery.md).

Permanent name uniqueness would prevent reuse. A public reserve-then-provision flow would make every ordinary create client manage two separate calls. Dedicated standalone reservations preserve that capability for callers who need it.
