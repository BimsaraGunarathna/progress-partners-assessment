# Architecture Decision Records

Task 5 of the assessment. The scenario: a legacy monolith moving to microservices at an
expected **10,000 rps**, with **PII encrypted at rest and in transit** and **least-privilege
networking**.

Read [`../architecture.md`](../architecture.md) first — it holds the assumptions and the
capacity arithmetic that these records reference rather than repeat.

| ADR | Decision | The number that drives it |
|---|---|---|
| [0001](0001-strangler-fig-migration.md) | Strangler fig **via a modular monolith**, four stages, rollback defined per stage | The 2-week dead-but-warm window that makes rollback real |
| [0002](0002-service-communication.md) | gRPC on the request path, MSK events everywhere else | 5 sync hops = 99.5% composite availability; 3 retries × 3 hops = 27x amplification |
| [0003](0003-pii-encryption.md) | KMS envelope encryption with cached data keys, PII tiered by blast radius | Per-record KMS calls = **$78,000/month** and throttled in most regions |
| [0004](0004-least-privilege-networking.md) | Four layers: subnet, SG, NetworkPolicy, pod identity. Cilium + WireGuard, no sidecars | A sidecar mesh at peak = **~10 vCPU and ~10 GiB** of pure overhead |
| [0005](0005-data-ownership.md) | Database per service, extracted by CDC, outbox + saga | 100 pods × 10 connections = the entire connection budget of one primary |
| [0006](0006-observability-at-scale.md) | SLO burn-rate alerting, hard cardinality budget | 10,000 series/service; one `user_id` label makes that unbounded |

## Format

Each record: **Context → Decision → Consequences → Rejected alternatives.**

The rejected-alternatives section is the point of the exercise. A decision recorded without
its alternatives is an assertion, and it gives the next engineer no way to tell whether the
world has changed enough to revisit it. Each rejection here gives a specific reason —
usually a number — rather than a preference.

Three of these records reject the "better" option on cost or operational load (Istio,
Datadog, Vault) and say what would change the answer. Those are the decisions most likely
to be revisited, and they are written so that revisiting them is cheap.

## What these deliberately do not cover

The stack actually built for Tasks 1–4 is a smaller, local-emulated version of this target,
and its trade-offs are in the [root README](../../README.md) rather than here — a reviewer
should not have to guess which document describes the running code and which describes the
10,000 rps target state.
