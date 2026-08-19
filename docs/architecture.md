# Target architecture and capacity model

Companion to the [ADRs](adr/). This file holds the numbers, and the ADRs reference them
rather than restating them.

Everything below is derived from stated assumptions. Where I had to guess, the guess is
labelled and the sensitivity is given. A reviewer should be able to substitute their own
number and follow the arithmetic to a different answer.

---

## 1. Assumptions

These are the inputs. Change one and the design changes. That is the point of writing them
down rather than burying them.

| # | Assumption | Value | Why this number |
|---|---|---|---|
| A1 | Design point | 10,000 rps sustained at the edge | Given in the brief |
| A2 | Peak-to-mean ratio | 2x (20,000 rps burst) | Campaign-driven consumer traffic concentrates by timezone and by ad flight. 2x is conservative, and 3–5x is common on launch days |
| A3 | Internal call amplification | 2.5x | One edge request fans out to ~2–3 internal service calls after decomposition. Under-counting this is the most common capacity mistake in a monolith migration |
| A4 | CPU cost per request | 5 ms | JSON in/out, one cache lookup, one DB call. Measured from the monolith before migration. **This is the number to replace with real data first** |
| A5 | Read/write split | 80 / 20 | Typical for a subscription product: profile and entitlement reads dominate |
| A6 | Cache hit ratio | 90% | Achievable for entitlement/profile lookups with short TTLs. Sensitivity is in §4 |
| A7 | Compliance scope | GDPR + SOC 2, with card data staying with the PSP (PCI SAQ-A) | If card data is ever handled directly, scope jumps to SAQ-D and [ADR-0003](adr/0003-pii-encryption.md) changes materially |
| A8 | Business shape | Consumer subscription, 160+ countries, low ARPU | **Not given in the brief (my assumption)**, from the 10,000 rps design point paired with a PII-heavy, cost-sensitive framing. It is load-bearing: high-ARPU B2B at the same rps would justify per-record KMS calls that [ADR-0003](adr/0003-pii-encryption.md) rejects on cost |
| A9 | Existing platform | Data platform already spans AWS and GCP | **Not given (my assumption).** It is the only reason self-hosted Vault stays on the table in [ADR-0003](adr/0003-pii-encryption.md). Single-cloud makes KMS the obvious answer and shortens that ADR considerably |

A8 and A9 are marked because the brief does not state them. Every other row is either given
or derived. If either is wrong, the ADR that depends on it should be re-read rather than
trusted. That is the point of listing them here instead of asserting them mid-argument.

## 2. Compute

At A4, one vCPU delivers `1000 ms / 5 ms` = **200 rps** at full saturation. Nobody runs at
full saturation, so:

| Step | Arithmetic | Result |
|---|---|---|
| Pod size | 2 vCPU request | — |
| Pod throughput at 60% target utilisation | `2 × 200 × 0.6` | **240 rps/pod**, rounded down to 200 for headroom |
| Pods at sustained load | `10,000 / 200` | **50 pods** |
| Pods at peak (A2) | `× 2` | **100 pods** |
| Node type | `m7g.2xlarge` (8 vCPU, 32 GiB, Graviton) | ~7 vCPU usable after kubelet + DaemonSets |
| Pods per node | `7 / 2` | **3 pods/node** |
| Nodes at peak | `100 / 3` | **34 nodes**, ~12 per AZ across 3 AZs |

Two consequences worth stating:

- **This is the edge tier only.** At A3, internal traffic is ~25,000 rps, so the fleet
  across all services is roughly 2.5x the above. The single number "10,000 rps" hides most
  of the actual capacity requirement.
- **Scaling on CPU is wrong here.** HPA on CPU reacts after the queue has already built.
  Scale on requests-per-second or on in-flight requests via KEDA, and keep 20% warm
  headroom so a campaign spike doesn't wait on node provisioning. Karpenter for the node
  layer. A cold node is 40–90 s, which is longer than a user will wait.

## 3. Connections: the constraint that actually bites

Pods scale horizontally. Database connections do not.

```
100 pods × 10 connections/pod = 1,000 connections
```

A `db.r7g.4xlarge` Postgres tops out around 1,000–1,600 `max_connections`, and each idle
backend still costs ~5–10 MiB. At peak, one service alone would consume the entire
connection budget of the primary, and the other services would fail to connect.

**Therefore:** RDS Proxy (or PgBouncer) in transaction-pooling mode, pod-side pool of 5,
multiplexed down to ~100 backend connections. This constraint, not CPU, is the reason
database-per-service in [ADR-0005](adr/0005-data-ownership.md) is load-bearing rather than
architectural fashion.

## 4. Data tier

| Path | rps | Where it lands |
|---|---|---|
| Reads (A5) | 8,000 | 90% served by Redis (A6) → **800 rps to Postgres** |
| Writes (A5) | 2,000 | All to the primary |

2,000 writes/s on a single primary is achievable but close to the practical ceiling once
indexes, replication and vacuum are accounted for. That is the trigger for splitting by
service first, and sharding by user ID only if a single service's writes still exceed it.

**Cache sensitivity: the number to watch.** Read load on Postgres is
`8,000 × (1 − hit_ratio)`:

| Hit ratio | Postgres read rps | Verdict |
|---|---|---|
| 95% | 400 | Comfortable |
| 90% (A6) | 800 | Design point |
| 80% | 1,600 | Read replicas required |
| 50% | 4,000 | Primary is saturated. Outage |

A cache that degrades from 90% to 50% (a deploy that changes a key format, a mass
eviction, a cold restart) multiplies database load 5x. **Cache hit ratio is therefore a
paged SLI, not a dashboard curiosity**, and the cache must be warmed before it takes
traffic. See [ADR-0006](adr/0006-observability-at-scale.md).

## 5. Target architecture

```mermaid
flowchart TB
    subgraph edge["Edge"]
        CF["CloudFront + AWS WAF<br/>TLS 1.2+ termination"]
    end

    subgraph vpc["VPC — 3 AZs"]
        subgraph pub["Public subnets"]
            ALB["ALB<br/>re-encrypt to backends"]
        end

        subgraph priv["Private subnets — EKS"]
            direction LR
            GW["API gateway<br/>authn / authz"]
            SVC1["Identity svc<br/>owns PII"]
            SVC2["Billing svc"]
            SVC3["Content svc"]
            MONO["Legacy monolith<br/>shrinking"]
        end

        subgraph data["Data subnets — no NAT route"]
            PROXY["RDS Proxy"]
            PG[("Postgres<br/>per service<br/>SSE-KMS")]
            REDIS[("Redis<br/>encrypted in transit")]
            MSK[("MSK<br/>event backbone")]
        end

        VPCE["VPC endpoints<br/>S3 · ECR · KMS · Secrets Manager · Logs"]
    end

    KMS["KMS<br/>envelope keys"]

    CF --> ALB --> GW
    GW -->|mTLS| SVC1 & SVC2 & SVC3
    GW -->|shrinking| MONO
    SVC1 & SVC2 & SVC3 -->|async| MSK
    MONO -->|CDC outbox| MSK
    SVC1 & SVC2 & SVC3 --> PROXY --> PG
    SVC1 & SVC2 & SVC3 --> REDIS
    priv -.-> VPCE
    VPCE -.-> KMS
    SVC1 -.->|"GenerateDataKey<br/>cached, see ADR-0003"| KMS
```

Three properties of that diagram are deliberate:

1. **The data subnets have no NAT route.** A compromised database cannot call out.
2. **Everything AWS goes through VPC endpoints.** Traffic to S3, ECR, KMS and Secrets
   Manager never touches the internet, and ECR image pulls stop being the largest line on
   the NAT data-processing bill.
3. **The monolith is in the diagram.** It is present for the entire migration and gets a
   CDC outbox rather than being drawn as already gone. See
   [ADR-0001](adr/0001-strangler-fig-migration.md).

## 6. Rejected: multi-region

Single-region, three AZs. Multi-region is the obvious next ask and I am not doing it, so
the reasoning belongs here rather than in a review.

What it would buy: survival of a region failure, which is the one failure mode three AZs
cannot absorb, and lower first-byte latency for a user base spread across 160+ countries
(A8). Both are real. Neither is free.

Why single-region anyway, in the order the objections actually bite:

1. **Cost.** The §2 fleet doubles, and at A3 that is 2.5x again across internal services.
   Add cross-region replication egress on every write and a second copy of the data tier
   that mostly idles. A low-ARPU consumer business (A8) cannot carry a standby it uses
   once.
2. **Data residency.** GDPR scope (A7) makes the region choice a compliance decision, not
   an availability one. A second region has to be one PII may legally sit in, which rules
   out most of the cheap ones and turns a DR conversation into a legal one.
3. **Complexity, specifically writes.** §4 puts 2,000 writes/s on one primary. Active-active
   makes that a multi-writer problem, and [ADR-0005](adr/0005-data-ownership.md)'s outbox
   and saga ordering assumes one authoritative log per service. Cross-region, that
   assumption breaks and every saga needs conflict resolution nobody has designed.

So the recovery path is backups, not a standby: PITR plus cross-region backup copies, and
the whole estate is in Terraform, so a region rebuild is bounded by restore time. Stated
honestly, that is an RTO in hours and an RPO in minutes, and it is a choice to accept both.

**What would revisit it:** a contractual RTO shorter than a restore, the first region-wide
outage we actually sit through, or a residency requirement that forces a second region for
its own reasons. The last one is the likeliest, and it changes the arithmetic, because once
the region exists and holds data legally, active-passive is a marginal cost rather than a
doubling.

## 7. What I would measure before trusting any of this

A4 is the load-bearing assumption and it is the one I have the least confidence in. Before
committing to node counts I would:

1. Profile the monolith's actual CPU-ms per request per endpoint, weighted by traffic mix.
2. Load-test one extracted service to find its real rps-per-pod and its knee.
3. Measure the cache hit ratio under a deliberately cold start, not a warm steady state.

Every number in §2 moves linearly with A4. If real cost is 15 ms rather than 5 ms, the
fleet triples to ~100 nodes and the cost conversation changes completely.
