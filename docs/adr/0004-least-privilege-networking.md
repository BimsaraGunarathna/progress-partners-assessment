# ADR-0004: Least privilege in four layers, and what it costs to run

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Security

## Context

"Network traffic must strictly adhere to the principle of least privilege" is a requirement everyone agrees
with and few teams sustain, because least privilege is a **debugging tax**. Every incident whose answer is
"a policy blocked it" trains the team to write wider policies, and eighteen months later the default is
`allow all` with extra steps. So this ADR has two jobs: define the layers, and define how we pay the tax.

## Decision

### Four layers, each catching what the one above misses

| Layer | Control | Catches |
|---|---|---|
| 1. Subnet | 3 tiers per AZ: public (ALB only), private (pods), **data (no NAT route)** | A compromised database or cache cannot call out. Exfiltration needs a second hop |
| 2. Instance | Security groups **referencing other security groups** wherever the caller is a known workload. **No port 22 anywhere** — SSM Session Manager instead | Lateral movement between tiers. Removes the bastion, the SSH key distribution problem, and the audit finding |
| 3. Pod | Cilium `NetworkPolicy`, **default-deny per namespace**, explicit egress allow-lists | Lateral movement *inside* the cluster, which layers 1–2 cannot see at all |
| 4. Identity | EKS **Pod Identity** per service. No node-role permissions, no wildcards | A compromised pod gets that service's permissions, not the node's — i.e. not every service's |

Layer 3 is the one usually missing. Without NetworkPolicy every pod can reach every other pod, so layer 1's
subnet design protects nothing once an attacker is inside any container.

**Layer 2, honestly.** "Never CIDRs" is the wrong absolute, and this repo's own code is the counterexample:
the VPC endpoint security group takes a CIDR rule because its callers are *every* workload in the VPC and
the CIDR is the VPC's own, so it cannot widen beyond a boundary that already contains it. A source-SG
reference would have to name every current and future workload SG, and fails open the day someone forgets
one. The rule that holds: prefer a source SG for a known workload; a CIDR only when it is the VPC's block.

**Layer 4 is specified here and NOT implemented in this repository's Terraform.** There is no
`aws_eks_pod_identity_association` and no per-service role — the sample application makes no AWS calls, so
there was nothing to scope. What exists is the node role carrying ECR read and SSM, so every pod on a node
can use both: exactly the state this layer replaces, called out rather than implied away. (It carried
`AmazonEKS_CNI_Policy` too; dropping the VPC CNI dropped that with it, so no pod can create or attach an ENI
any more.) See known weaknesses in [`README.md`](../../README.md).

**Egress is allow-listed, not just ingress** — ingress rules stop attackers getting in, egress rules stop
PII getting out. VPC endpoints for S3, ECR, KMS, Secrets Manager and CloudWatch Logs leave private subnets
needing almost no internet egress, which via ECR pulls is also the largest single cut to the NAT bill.

### mTLS between services — and what we actually get

[ADR-0003](0003-pii-encryption.md) requires pod-to-pod traffic encrypted. **Cilium with WireGuard
transparent encryption**, one flag, no sidecars. The two halves get conflated, so precisely:

- It **does** encrypt all pod-to-pod traffic between nodes, satisfying "encrypted in transit" for an auditor
  and for a real attacker on the network path.
- It **does not** give per-workload mutual authentication. Encryption is node-to-node; authorisation is
  Cilium's identity model, not a certificate the receiving workload verifies.

Where we need genuine per-workload identity — the identity service holding tier-3 PII — that service
terminates its own TLS with a SPIFFE certificate from cert-manager and verifies the client's. One service
doing real mTLS beats forty claiming it.

### Paying the debugging tax

Non-negotiable, or the whole thing decays:

1. **Policies ship in audit mode first.** Cilium logs what *would* have been denied for two weeks before
   enforcement. Nothing is enforced on traffic we have not first observed.
2. **Hubble is on**, so "which policy dropped this?" is a 30-second flow-log answer, not an afternoon.
   Highest-leverage item in the ADR.
3. **A denied flow is an alert, not a mystery.** Drops are a dashboarded metric; a spike after a deploy
   pages the deploying team.
4. **Policies live with the service**, in its repo and chart. A team that owns its policy fixes it; a team
   that files a ticket against platform learns to ask for `0.0.0.0/0`.

### CIDR sizing

Cilium replaces the VPC CNI, so the first question is whether pods get VPC-routable IPs. Under Cilium's ENI
IPAM they would; under overlay mode (VXLAN, cluster-pool IPAM) they get an address from Cilium's own pool
and the VPC never sees them. Routable pod IPs buy four things, and we collect none:

| What it buys | Used here? |
|---|---|
| Security groups for pods | No. Layer 2 is instance SGs; pod-level control is layer 3 |
| Load balancer `target-type: ip` | No. One NLB in front of ingress-nginx, instance targets ([`k8s/base/ingress.yaml`](../../k8s/base/ingress.yaml)) |
| Pod-granular VPC Flow Logs | No. Hubble answers this at L3–L7, with policy verdicts attached |
| A peered-VPC caller dialling a pod IP | No. Everything enters through the NLB, including the monolith during the migration ([ADR-0001](0001-strangler-fig-migration.md)) |

So: **overlay mode, pods on `100.64.0.0/16`** (CGNAT space, `/24` per node — 256 nodes, non-routable in the
VPC by construction, so it cannot collide with a peer's addressing during the migration). VPC subnets then
carry node ENIs, the NLB, endpoint ENIs and the data tier: nothing that scales with pod count. At the peak
fleet from [architecture.md §2](../architecture.md#2-compute) — 34 nodes across 3 AZs — a private subnet
holds ~12 node ENIs, 5 endpoint ENIs and an NLB ENI. Call it 20, double it for a surge replacement during a
cluster upgrade: 40.

| Subnet size | Usable IPs | Verdict |
|---|---|---|
| `/24` | 251 | Works, and leaves nothing for a mistake. A subnet cannot be resized |
| **`/22` per subnet per tier per AZ** | **1,019** | Chosen. 25x the peak requirement, nine of them out of a `/16` |
| `/20` | 4,091 | What this used to be, sized for VPC-CNI pod IPs. Paying for a property we just decided not to use |

The earlier version of this ADR sized `/20`s on "pods consume subnet IPs" and then declared two paragraphs
later that Cilium replaces the VPC CNI. Both could not be true. IPv4 space is cheap but not free — an
over-carved VPC blocks the peering request two years out — and re-IPing a live cluster is expensive anyway.

## Consequences

- **The first incident under default-deny will be a policy problem**, at a bad time. Audit mode and Hubble
  mitigate that; they do not eliminate it.
- **Cilium replaces the VPC CNI**, so cluster networking leaves the AWS default path — costing AWS support's
  familiarity, gaining NetworkPolicy, Hubble and WireGuard without sidecars. Biggest bet here.
- **Overlay mode gives up pod-IP routability** — the four things above, plus two more: VXLAN adds ~50 bytes
  of encapsulation, so node MTU must accommodate it or large responses fragment, and an engineer on an EC2
  box cannot curl a pod directly, only the Service. Moving to ENI IPAM later is a rebuild, not a flag.
- **Nothing installs Cilium in this repository.** Like ingress-nginx and cert-manager it layers on top of
  the Terraform, so the clusters this code provisions have no CNI until it is installed. In README.md.
- **SSM instead of SSH** means node access depends on the SSM agent and IAM, so broken SSM leaves no shell.
  Accepted: nodes are cattle, and the recovery path is to replace one, not log into it.
- **VPC endpoints cost ~$7.50/month each per AZ**, ~$130/month across 3 AZs — still ahead once ECR pulls
  stop crossing NAT.

## Rejected alternatives

**Istio (or any sidecar mesh).** The honest attraction: per-workload mTLS, L7 policy and
[ADR-0002](0002-service-communication.md)'s retry/timeout behaviour in one package. Rejected on overhead —
at ~100 pods peak, a sidecar at 100m CPU and 100 MiB is **~10 vCPU and ~10 GiB of pure infrastructure**,
about three of our 34 nodes running nothing but proxies, plus two extra hops inside a 200 ms p99 budget.
Reconsider at ~20+ services, or if per-workload mTLS becomes a hard audit requirement. Ambient mesh removes
much of this objection and is what I would re-evaluate in six months.

**Security groups for pods instead of NetworkPolicy.** Uses a primitive the team knows, enforced in the VPC
rather than the CNI. Rejected because it is capped by branch ENIs per node, cannot express "this namespace
may not talk to that namespace", and ties pod identity to an AWS construct absent from local and CI — so
nobody can test a policy before production.

**Wildcard IAM with permission boundaries.** A boundary limits *maximum* privilege, not actual privilege,
and the audit question is what the role can do. IAM Access Analyzer generates tight policies from
CloudTrail, so the effort argument for wildcards does not hold.

**Flat network, trust the perimeter.** The genuine baseline, and cheaper. Rejected by the brief, and by the
fact that a flat network turns any single container compromise into access to every service's data.
