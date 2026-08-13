# ADR-0002: Synchronous gRPC on the request path, MSK event backbone everywhere else

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform

## Context

After decomposition, one edge request becomes ~2.5 internal calls
([architecture.md A3](../architecture.md#1-assumptions)) — roughly 25,000 internal rps at
the 10,000 rps design point. How services talk to each other stops being a style question
at that volume and becomes an availability and latency question.

Two pieces of arithmetic decide this ADR.

**Availability multiplies down a synchronous chain.** Each service at 99.9% gives:

| Sync hops in one request | Composite availability | Downtime/month |
|---|---|---|
| 1 | 99.9% | 43 min |
| 3 | 99.7% | 2.2 hr |
| 5 | 99.5% | 3.6 hr |

Every synchronous dependency added to the request path spends availability that the
business cannot get back by making any single service better.

**Retries amplify geometrically.** Three hops each retrying 3x puts `3³ = 27x` load on the
deepest service at exactly the moment it is already failing. This is how a slow database
becomes a total outage.

## Decision

**Synchronous gRPC** for calls the user's request cannot proceed without — authentication,
entitlement checks, the read that renders the page.

**Asynchronous events over MSK** for everything else: entitlement propagation after a
purchase, email and push, analytics, search indexing, cross-service denormalisation, and
every write that another service merely needs to *know about* rather than *approve*.

The rule I would enforce in review: **if the caller does not use the response to build the
response it returns, the call is asynchronous.**

### Budgets and guardrails

| Control | Value | Why |
|---|---|---|
| p99 user-facing latency budget | 200 ms | Consumer funnel; conversion degrades measurably past this |
| Max sync hops per request | **3** | Holds composite availability at 99.7% and leaves ~50 ms per hop |
| Retries | 1 retry, jittered exponential backoff, **budget-capped at 10% of requests** | Caps amplification at 1.1x instead of 27x |
| Circuit breaker | Open at 50% error rate over 10 s | Sheds load from a failing dependency rather than queueing on it |
| Timeouts | Set per call, always shorter than the caller's remaining budget | An unset timeout is an unbounded outage |
| Idempotency | Key on every mutating endpoint and every consumer | Retries and at-least-once delivery both require it |

Event delivery is **at-least-once**, not exactly-once. Exactly-once across a network is a
marketing claim; consumers get idempotency keys and dedupe, and we write that in the
consumer contract so nobody assumes otherwise.

## Consequences

- **Eventual consistency becomes a product decision, not just a technical one.** "Purchase
  confirmed, entitlement active in ~2 s" needs product sign-off and UI that tolerates the
  gap. Where the business cannot tolerate it — the paywall check immediately after payment
  — that specific path stays synchronous, and it is one of the 3 hops.
- **MSK is now a tier-0 dependency** with its own failure modes: consumer lag, partition
  skew, rebalance storms. Consumer lag becomes a paged SLI in
  [ADR-0006](0006-observability-at-scale.md).
- **Debugging gets harder.** A request that half-completes asynchronously is invisible
  without trace context propagated through message headers. That propagation is mandatory,
  not optional.
- **gRPC costs the team something**: protobuf schemas, a schema registry, and generated
  clients in CI. Worth it at 25,000 internal rps; not worth it at 100.

## Rejected alternatives

**REST/JSON for internal calls.** Simplest, and correct at low volume. Rejected at this
scale on measurable cost: JSON encode/decode is roughly 5–10x the CPU of protobuf, and at
25,000 internal rps that difference is whole nodes of the fleet in §2 spent on serialising
strings. It also gives no schema enforcement, so a field rename becomes a runtime failure
in a service owned by another team.

**Fully event-driven, no synchronous calls.** Rejected for the payment and entitlement
path. "Did this user pay?" cannot be eventually consistent at the paywall without either
letting non-payers through or blocking payers, and both cost real money. Event-driven also
makes the simple case — read a value, render it — require a materialised view per consumer,
which is a large permanent tax to avoid a small transient one.

**Kafka (MSK) vs SQS/SNS.** SQS is cheaper, simpler and needs no capacity planning, and for
point-to-point work queues it is the better tool — we still use it for retries and
dead-letter handling. MSK wins as the *backbone* because of replay: the migration in
[ADR-0001](0001-strangler-fig-migration.md) depends on new services rebuilding their state
from the event log, and on CDC from the monolith
([ADR-0005](0005-data-ownership.md)). A queue you cannot rewind cannot bootstrap a new
service. That is the whole reason for the extra operational cost.

**Service mesh (Istio) to provide retries, timeouts and circuit breaking.** Genuinely
attractive — it moves this table out of application code. Rejected on overhead, with the
numbers worked in [ADR-0004](0004-least-privilege-networking.md): a sidecar per pod across
a 100-pod peak fleet is ~10 vCPU and ~10 GiB of pure infrastructure, plus two extra network
hops on every call inside a 200 ms budget. Revisit when service count passes ~20, where the
per-service cost of hand-rolling this exceeds the mesh's overhead.
