# ADR 0002 — Durable delivery of lifecycle jobs

**Status** Accepted on 2026-11-26

## Context

Asynchronous Lifecycle will commit reservations and operation state in PostgreSQL and run provider work through Minion. A process crash between a domain commit and enqueue can strand an accepted operation.

## Decision

- Record operation state, any allocation change, and a durable dispatch intent in the same PostgreSQL transaction. Return 202 only after that transaction commits.
- Implement a Transactional Outbox in Asynchronous Lifecycle, or demonstrate an equivalent guarantee. An alternative such as transactional enqueue must prove that enqueue and domain changes commit or roll back together on the actual transaction. Sharing a PostgreSQL database or DSN alone does not establish this property.
- Retry dispatch until Minion accepts the job durably. Recover pending or abandoned dispatch work after a restart. A crash after enqueue and before dispatch acknowledgement may lead to duplicate delivery. Key work by operation ID and make state transitions and provider effects idempotent or explicitly reconcilable.
- Acceptance for Asynchronous Lifecycle must cover a crash after the domain commit and before enqueue, a crash after enqueue and before acknowledgement, rollback, and duplicate delivery. Recovery must leave a visible, actionable operation state.

## Consequences

Job delivery and recovery become testable invariants of Asynchronous Lifecycle. Resource Model delivers the allocation model and standalone reservation API. The dispatcher, Minion integration, and API-level idempotency keys belong to the later stage.
