# ADR-0005: Database per service, extracted by CDC, consistency by outbox and saga

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Data

## Context

The monolith gets ACID transactions for free. Decomposition takes that away, and "what replaces the
transaction?" decides whether we end up with microservices or with
[a distributed monolith](0001-strangler-fig-migration.md).

There is a hard capacity reason too. From
[architecture.md §3](../architecture.md#3-connections--the-constraint-that-actually-bites): at peak, one
service's pods alone would consume ~1,000 Postgres connections, the entire budget of a large primary. A
shared database does not survive the target load regardless of how anyone feels about coupling. And a
compliance reason: [ADR-0003](0003-pii-encryption.md) puts tier-2 and tier-3 PII behind a single owning
service, which is only true if no other service can reach the table.

## Decision

**One database per service. No service reads another service's tables — ever, including read-only,
including "just for a report."** Read-only cross-service access is the crack shared schemas grow from: it
creates an invisible contract on a table's shape, and the owning team discovers it by breaking production.

### Getting data out of the monolith: CDC, not a migration weekend

Debezium reads the Postgres WAL and publishes change events to MSK. During extraction the monolith remains
the writer and the new service builds its own store from the stream:

```
Monolith DB ──WAL──> Debezium ──> MSK ──> new service's DB
                                    └───> analytics, search
```

| Phase | Writer | Reader | Rollback |
|---|---|---|---|
| Shadow | Monolith | New service consumes CDC, serves nothing | Stop the consumer |
| Verify | Monolith | New service serves shadow reads, responses diffed against the monolith | Stop the consumer |
| Cutover | **New service** | Monolith consumes CDC *in reverse* for its remaining reads | Flip the route ([ADR-0001](0001-strangler-fig-migration.md)) |
| Complete | New service | — | Forward-only after the 2-week window |

The reverse-CDC step is what makes ADR-0001's rollback real: the monolith's own reads keep working after the
new service takes over writes, so rolling back is a route change rather than a data migration.

**CDC replication lag is a paged SLI with a 10-second budget.** A stalled Debezium connector is silent — the
system looks healthy and quietly serves stale data — and an unconsumed replication slot eventually fills the
primary's disk and takes down the monolith.

### Replacing the transaction

| Problem | Mechanism |
|---|---|
| Write to my DB **and** publish an event, atomically | **Transactional outbox.** Both writes in one local transaction; a relay publishes from the outbox table. Never a dual write to DB and broker |
| A business operation spanning services | **Saga with explicit compensations.** Orchestrated, not choreographed — a purchase flow in one state machine is debuggable; the same flow across six event handlers is not |
| A consumer sees the same event twice | **Idempotency keys**, per [ADR-0002](0002-service-communication.md). At-least-once delivery makes this mandatory |
| A join across two services' data | Denormalise into the reader via events, or compose at the API gateway. Never a cross-database query |
| Reporting across everything | A separate analytics store fed from the event stream. Never a report against a production replica |

**Compensation is not rollback**, and product needs to know that: a refund is a new transaction with its own
record, not the erasure of the payment. Every saga step needs a compensating action *and* a defined
behaviour when the compensation itself fails — a human queue, not a retry loop.

## Consequences

- **Some data is duplicated on purpose**, and consistency between copies is eventual. The gateway composes
  what the UI needs.
- **Referential integrity moves from the database to the application**, where it is weaker. We accept
  orphans and reconcile them with a scheduled job that reports, rather than pretending they cannot occur.
- **Debezium and the outbox relay become tier-0 infrastructure**, with the WAL slot as a genuinely dangerous
  failure mode. Monitoring is in [ADR-0006](0006-observability-at-scale.md).
- **Right to erasure now spans several stores.** Handled by crypto-shredding the ADR-0003 key rather than
  chasing rows, which is the main reason that design was chosen.
- **Per-service RDS instances cost more than one large one**, and the small ones are underutilised. That is
  the price of the connection budget and the PII boundary. A service with neither pressure stays in the
  monolith's database until it has one — ADR-0001 stage 4 permits this.

## Rejected alternatives

**Shared database, separate services.** Cheapest and most common, and the definition of the distributed
monolith: services deploy independently right up to the first schema change. It also fails the connection
arithmetic and makes the ADR-0003 PII boundary unenforceable, since every service's IAM role can read every
user's email. Rejected on all three grounds independently.

**Dual writes — write to the database, then publish to Kafka.** Ten minutes to implement, and not atomic:
the process can die between the two writes, and eventually will, leaving a permanently inconsistent
downstream with no way to detect it. The outbox costs one table and one relay to remove that class of bug.

**Two-phase commit / XA across services.** Real distributed transactions, rejected on availability: 2PC
blocks on the coordinator, so at 10,000 rps a coordinator stall is a platform-wide stall and ADR-0002's
composite-availability arithmetic gets worse. It also constrains every service to a compatible transaction
manager forever.

**Event sourcing everywhere.** Excellent audit trail and the right answer for the billing ledger, which is
why we use it there. Rejected as the default because it imposes projections, replay and schema evolution on
every team including simple CRUD ones, and ADR-0001 already asks a lot of them.

**Dump-and-load during a maintenance window instead of CDC.** Simpler, and honest about downtime. Rejected
because a subscription business sells continuously across 160+ countries
([A8](../architecture.md#1-assumptions), my assumption) — there is no 3am. It also has a single rollback
point, the risk profile ADR-0001 exists to avoid.
