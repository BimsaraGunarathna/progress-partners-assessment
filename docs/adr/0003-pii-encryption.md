# ADR-0003: PII encryption with a KMS envelope and cached data keys, tiered by field

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Security

## Context

The brief requires PII encrypted **at rest and in transit**. Both halves are easy to satisfy badly:
"enable SSE-KMS and TLS" technically complies while leaving every PII field readable by any service, any
operator with database access, and any SQL injection.

**Assumed compliance scope**, because it decides the answer: GDPR for EU users, SOC 2 Type II, and card data
handled entirely by the PSP so we stay in **PCI SAQ-A**. If the business ever takes card details directly,
scope becomes SAQ-D and this ADR needs a tokenisation vault and a segmented cardholder-data environment.
That is a different programme, not an increment.

Encrypting each record with a direct KMS call, at 10,000 rps:

| | Value |
|---|---|
| KMS calls/day | `10,000 × 86,400` = **864,000,000** |
| Cost at $0.03/10,000 requests | **$2,592/day ≈ $78,000/month** |
| Against the symmetric quota | Default **10,000 rps shared per account/region** (100,000 in `us-east-1`, `us-west-2`, `eu-west-1`). We would sit on the throttle in most regions, and S3 SSE-KMS and RDS share that quota |
| Added latency | A KMS round trip per record, inside a 200 ms p99 budget |

Per-record KMS fails on cost, quota and latency at once. Envelope encryption with **data key caching** is
not an optimisation here. It is the only workable shape.

## Decision

### At rest: three tiers, by blast radius

| Tier | Data | Mechanism | Who can read plaintext |
|---|---|---|---|
| 1. Volume | Everything: EBS, RDS, S3, MSK, Redis snapshots, **CloudWatch/backups** | SSE-KMS with customer-managed keys | Anyone with DB/query access. Protects against a stolen disk or a public bucket, nothing more |
| 2. Field | Email, phone, date of birth, address, IP | **Application-layer envelope encryption.** Cached data key from `GenerateDataKey`, AES-256-GCM in the service | Only the owning service. A leaked DB dump or SQL injection returns ciphertext |
| 3. Tokenised | Government ID, and card data if scope changes | Opaque token. Plaintext lives only in the identity service's vault | Only the vault, behind an audited API |

**Tier 1 alone is where most "we encrypt PII" claims stop.** It defends against a lost disk, not against the
threat that actually happens, which is application-level exfiltration. Tiers 2 and 3 answer the requirement.

**Data key caching:** one key per (service, tenant), rotated at whichever comes first of **1,000 records,
5 minutes, or 100 MB**. Roughly a 1,000x reduction in KMS calls, taking $78,000/month to **under $100/month**
and removing the quota problem. The trade-off is real: a data key held in memory for 5 minutes is a key an
attacker with process memory can steal, covering up to 1,000 records rather than one. Shorter windows cost
more and protect more. These values live in config, not code.

Deterministic encryption is used **only** where a field must be searchable (email lookup at login), and only
via a keyed HMAC index column, never by making the ciphertext deterministic, which leaks equality across
the table.

**Keys and separation of duties:** one CMK per service per environment, with policies that let the *service*
encrypt/decrypt and *no human role* do either. Break-glass decryption is a separate approved role, and every
use is a CloudTrail event that pages Security. Annual CMK rotation. Data keys rotate on the schedule above.
At $1/key/month, key-per-service costs nothing worth optimising.

### In transit

| Hop | Control |
|---|---|
| User → CloudFront/ALB | TLS 1.2+ (1.3 preferred), ACM certs, HSTS |
| ALB → pods | **Re-encrypted.** Terminating at the ALB and running the VPC in clear fails "in transit" once you take it literally |
| Pod → pod | **WireGuard transparent encryption** (Cilium), node-to-node. Encrypted, but *not* per-workload mutual authentication. The services handling tier-2 and tier-3 data add real mTLS with SPIFFE certificates on top. [ADR-0004](0004-least-privilege-networking.md) draws that line precisely, because conflating the two is how "we have mTLS" ends up in an audit response untrue |
| Pod → RDS/Redis/MSK | TLS enforced server-side (`rds.force_ssl=1`) with certificate verification on, not `sslmode=require` |
| Pod → AWS APIs | TLS over VPC endpoints, so it never leaves the AWS network |

`sslmode=require` encrypts but does not verify the peer: it stops passive sniffing, not an active attacker.
`verify-full` is the setting that means what the auditor thinks `require` means.

## Consequences

- **Encrypted fields cannot be queried, sorted or joined.** Every access pattern over tier-2 data has to be
  designed up front. This is the largest engineering cost here, and it lands on product teams, not platform.
- **Key loss is data loss.** Deleting a CMK destroys the data, so deletion windows are 30 days and alarmed.
- **Right to erasure gets easier.** Destroy a user's tier-3 token mapping and the residue in logs, backups
  and analytics becomes unlinkable. Crypto-shredding beats trying to `DELETE` from every backup.
- **Performance:** AES-GCM is microseconds per field and the KMS call is amortised. The measurable cost is
  cache-miss latency at pod start, so data keys are fetched during readiness, not on the first user request.

## Rejected alternatives

**SSE-KMS only, no field encryption.** Cheapest, and passes a shallow audit. It does not survive the threat
model (the DBA, the overly-broad IAM role, the SQL injection and the leaked snapshot all see plaintext),
nor the follow-up question, "who can read a user's email address?"

**Encrypt every field.** Rejected on cost of use, not compute: encrypting non-sensitive fields destroys
`WHERE country = 'DE'` to defend a value that is not PII. A scheme engineers route around is worse than a
narrower one they follow.

**Direct KMS `Encrypt` per record.** The arithmetic above: $78,000/month, throttled in most regions, plus a
round trip inside a 200 ms budget.

**HashiCorp Vault Transit instead of KMS.** Better key portability and genuinely better if we go multi-cloud,
which is live since the data platform already spans AWS and GCP ([A9](../architecture.md#1-assumptions), my
assumption). Rejected *for now* on operational cost: Vault is a tier-0 stateful service with its own HA,
unseal and upgrade story, and KMS with CloudTrail is already accepted by auditors. Tier 2 is written against
an interface, so the backend can be swapped without re-encrypting.

**Client-side encryption in the app.** Strongest position, and correct for a messaging product. Here the
business needs server-side access for billing, support and funnel analytics, so the server holds the key
anyway and the guarantee would be theatre.
