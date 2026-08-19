# ADR-0002: Synchronous gRPC on the request path, MSK event backbone everywhere else

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform

## Context

One edge request becomes ~2.5 internal calls after decomposition
([architecture.md A3](../architecture.md#1-assumptions)). That is ~25,000 internal rps at the 10,000 rps
design point. Two pieces of arithmetic decide this ADR.

**Availability multiplies down a synchronous chain.** Each service at 99.9% gives:

| Sync hops in one request | Composite availability | Downtime/month |
|---|---|---|
| 1 | 99.9% | 43 min |
| 3 | 99.7% | 2.2 hr |
| 5 | 99.5% | 3.6 hr |

**Retries amplify geometrically.** Three hops each retrying 3x puts `3³ = 27x` load on the deepest service
at the moment it is already failing.

## Decision

**Synchronous gRPC** for calls the request cannot proceed without: authentication, entitlement checks, the
read that renders the page. **Asynchronous events over MSK** for everything else: entitlement propagation,
email and push, analytics, search indexing, denormalisation, and every write another service needs to *know
about* rather than *approve*. The rule I would enforce in review: **if the caller does not use the response
to build the response it returns, the call is asynchronous.**

| Control | Value | Why |
|---|---|---|
| p99 user-facing latency budget | 200 ms | Consumer funnel. Conversion degrades past this |
| Max sync hops per request | **3** | Holds composite availability at 99.7%, ~50 ms per hop |
| Retries | 1 retry, jittered exponential backoff, **budget-capped at 10% of requests** | Caps amplification at 1.1x instead of 27x |
| Circuit breaker | Open at 50% error rate over 10 s | Sheds load from a failing dependency instead of queueing on it |
| Timeouts | Per call, always shorter than the caller's remaining budget | An unset timeout is an unbounded outage |
| Idempotency | Key on every mutating endpoint and every consumer | Retries and at-least-once delivery both require it |

Delivery is **at-least-once**. Exactly-once across a network is a marketing claim. Consumers dedupe on
idempotency keys, and the consumer contract says so.

## Consequences

- **Eventual consistency is a product decision.** "Entitlement active in ~2 s" needs sign-off and UI that
  tolerates the gap. The paywall check right after payment cannot, so it stays sync — one of the 3 hops.
- **MSK is a tier-0 dependency** with its own failure modes: consumer lag, partition skew, rebalance storms.
  Consumer lag is a paged SLI in [ADR-0006](0006-observability-at-scale.md).
- **Debugging gets harder.** A half-completed async request is invisible unless trace context propagates
  through message headers, so that propagation is mandatory.
- **gRPC costs** protobuf schemas, a registry and generated clients in CI. Worth it at 25,000 internal rps,
  not at 100.

## Rejected alternatives

**REST/JSON internally.** Correct at low volume. JSON encode/decode is 5–10x the CPU of protobuf, so at
25,000 internal rps it is whole nodes spent serialising strings. With no schema enforcement, a field
rename becomes a runtime failure in someone else's service.

**Fully event-driven, no synchronous calls.** "Did this user pay?" cannot be eventually consistent at the
paywall without letting non-payers through or blocking payers. It also makes reading a value to render it
require a materialised view per consumer: a permanent tax to avoid a transient one.

**SQS/SNS instead of Kafka.** Cheaper, simpler, no capacity planning, and still our tool for work queues and
dead-letter handling. MSK wins as the *backbone* on replay. [ADR-0001](0001-strangler-fig-migration.md)
depends on new services rebuilding state from the log and on CDC from the monolith
([ADR-0005](0005-data-ownership.md)). A queue you cannot rewind cannot bootstrap a service.

**Service mesh (Istio) for retries, timeouts and breakers.** Genuinely attractive, and it moves that table
out of application code. Rejected on overhead, numbers in [ADR-0004](0004-least-privilege-networking.md): a
sidecar per pod at 100 pods is ~10 vCPU and ~10 GiB of pure infrastructure, plus two extra hops inside a
200 ms budget. Revisit past ~20 services.
