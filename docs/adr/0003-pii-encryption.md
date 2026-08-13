# ADR-0003: PII encryption — KMS envelope with cached data keys, tiered by field

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Security

## Context

The brief requires PII encrypted **at rest and in transit**. Both halves are easy to
satisfy badly: "enable SSE-KMS and TLS" technically complies while leaving every PII field
readable by any service, any operator with database access, and any SQL injection.

**Assumed compliance scope** (state it, because it decides the answer): GDPR for EU users,
SOC 2 Type II, and card data handled entirely by the PSP so we stay in **PCI SAQ-A**. If
the business ever takes card details directly, scope becomes SAQ-D and this ADR needs a
tokenisation vault and a segmented cardholder-data environment — a materially larger
programme, not an increment.

### The arithmetic that decides the design

Encrypting each record with a direct KMS call, at the 10,000 rps design point:

| | Value |
|---|---|
| KMS calls/day | `10,000 × 86,400` = **864,000,000** |
| Cost at $0.03/10,000 requests | **$2,592/day ≈ $78,000/month** |
| Against the symmetric quota | Default is **10,000 rps shared per account/region** (100,000 in `us-east-1`, `us-west-2`, `eu-west-1`). We would sit on the throttle in most regions — and S3 SSE-KMS and RDS share that same quota |
| Added latency | A KMS round trip per record, inside a 200 ms p99 budget |

So per-record KMS calls fail on cost, on quota and on latency simultaneously. Envelope
encryption with **data key caching** is not an optimisation here; it is the only workable
shape.

## Decision

### At rest — three tiers, by blast radius

| Tier | Data | Mechanism | Who can read plaintext |
|---|---|---|---|
| 1 — Volume | Everything: EBS, RDS, S3, MSK, Redis snapshots, and **CloudWatch/backups** | SSE-KMS with customer-managed keys | Anyone with DB/query access. Protects against a stolen disk or a public bucket, nothing more |
| 2 — Field | Email, phone, date of birth, address, IP | **Application-layer envelope encryption.** Data key from `GenerateDataKey`, cached; AES-256-GCM in the service | Only the owning service. A leaked DB dump or SQL injection returns ciphertext |
| 3 — Tokenised | Government ID, and card data if scope ever changes | Replaced by an opaque token; plaintext lives only in the identity service's vault | Only the vault, behind an audited API |

**Tier 1 alone is where most "we encrypt PII" claims stop.** It defends against a lost
disk. It does not defend against the threat that actually happens, which is application-
level data exfiltration. Tiers 2 and 3 are the part that answers the requirement.

**Data key caching parameters:** one data key per (service, tenant), rotated at whichever
comes first — **1,000 records, 5 minutes, or 100 MB**. That is roughly a 1,000x reduction
in KMS calls, taking $78,000/month to **under $100/month** and removing the quota problem
entirely. The trade-off is real and worth naming: a data key held in memory for 5 minutes
is a data key an attacker with process memory access can steal, and it covers up to 1,000
records rather than one. Shorter windows cost more and protect more; these values are the
knob, and they are set in config, not code.

Deterministic encryption is used **only** where a field must be searchable (email lookup at
login), and only via a keyed HMAC index column — never by making the ciphertext itself
deterministic, which leaks equality across the whole table.

**Key hierarchy and separation of duties:** one CMK per service per environment, with key
policies that let the *service* encrypt/decrypt and let *no human role* do either.
Break-glass decryption is a separate role requiring approval, and every use is a CloudTrail
event that pages Security. Automatic annual rotation on the CMK; data keys rotate on the
schedule above. At $1/key/month, key-per-service costs nothing worth optimising.

### In transit

| Hop | Control |
|---|---|
| User → CloudFront/ALB | TLS 1.2+ (1.3 preferred), ACM-managed certs, HSTS |
| ALB → pods | **Re-encrypted**, not plaintext. Terminating at the ALB and running the VPC in clear fails "in transit" once you take it literally |
| Pod → pod | **mTLS**, identity from workload certificates — see [ADR-0004](0004-least-privilege-networking.md) for how, and its cost |
| Pod → RDS/Redis/MSK | TLS enforced server-side (`rds.force_ssl=1`), with certificate verification on, not `sslmode=require` |
| Pod → AWS APIs | TLS over VPC endpoints, so it never leaves the AWS network |

`sslmode=require` deserves the callout: it encrypts but does not verify the peer, so it
stops passive sniffing and not an active attacker. `verify-full` is the setting that means
what the auditor thinks `require` means.

## Consequences

- **Encrypted fields cannot be queried, sorted or joined.** Every access pattern over Tier
  2 data has to be designed up front. This is the largest engineering cost in the ADR and
  it lands on product teams, not on platform.
- **Key loss is data loss.** Deleting a CMK destroys the data permanently, which is why
  deletion windows are set to 30 days and deletion is alarmed.
- **Right-to-erasure gets easier**, and it is worth claiming: destroy a user's tier-3 token
  mapping and the residue in logs, backups and analytics becomes unlinkable. Crypto-shredding
  is a far more credible GDPR answer than trying to `DELETE` from every backup.
- **Performance:** AES-GCM is a few microseconds per field; the KMS call is amortised by
  the cache. The measurable cost is cache-miss latency at pod start, so data keys are
  fetched during readiness, not on the first user request.

## Rejected alternatives

**SSE-KMS only (tier 1 everywhere, no field encryption).** Cheapest and passes a shallow
audit. Rejected because it does not survive the actual threat model: the DBA, the
overly-broad IAM role, the SQL injection and the leaked snapshot all see plaintext. It also
does not survive the follow-up question in a real audit, which is "who can read a user's
email address?"

**Encrypt every field, not a tiered subset.** Rejected on cost of use, not cost of compute.
Encrypting non-sensitive fields destroys the ability to query them while adding no
protection — you lose `WHERE country = 'DE'` to defend a value that is not PII. Tiering is
what makes the scheme survivable in practice; a scheme engineers route around is worse than
a narrower scheme they follow.

**Direct KMS `Encrypt` per record, no envelope.** The arithmetic above: $78,000/month,
throttled in most regions, plus a network round trip inside a 200 ms budget. Rejected on
numbers.

**Third-party vault (HashiCorp Vault Transit) instead of KMS.** Better key portability and
genuinely better if we go multi-cloud — which is live, given the data platform already
spans AWS and GCP ([A9](../architecture.md#1-assumptions) — my assumption, not stated in the brief). Rejected *for now* on operational cost: Vault is a tier-0 stateful
service with its own HA, unseal and upgrade story, and KMS with CloudTrail is already
accepted by auditors. Revisit if GCP workloads need the same key material; the field-level
scheme in tier 2 is deliberately written against an interface so the backend can be swapped
without re-encrypting.

**Client-side encryption in the mobile/web app.** Strongest possible position, and correct
for a messaging product. Rejected here because the business needs server-side access to
this data — billing, support, funnel analytics — so the server would hold the key anyway
and the guarantee would be theatre.
