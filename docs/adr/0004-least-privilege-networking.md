# ADR-0004: Least privilege in four layers, and what it costs to run

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Security

## Context

"Network traffic must strictly adhere to the principle of least privilege" is a
requirement that everyone agrees with and few teams sustain. The reason is not ignorance —
it is that least privilege is a **debugging tax**. Every incident where the answer is "a
policy blocked it" trains the team to write wider policies, and eighteen months later the
default is `allow all` with extra steps.

So this ADR has two jobs: define the layers, and define how we pay the tax without the
team routing around us.

## Decision

### Four layers, each catching what the one above misses

| Layer | Control | Catches |
|---|---|---|
| 1. Subnet | 3 tiers per AZ: public (ALB only), private (pods), **data (no NAT route)** | A compromised database or cache cannot call out to the internet. Exfiltration needs a second hop |
| 2. Instance | Security groups **referencing other security groups** wherever the caller is a known workload. **No port 22 anywhere** — SSM Session Manager for access | Lateral movement between tiers. Removes the bastion, the SSH key distribution problem, and the audit finding |
| 3. Pod | Cilium `NetworkPolicy`, **default-deny per namespace**, explicit egress allow-lists | Lateral movement *inside* the cluster, which layers 1–2 cannot see at all |
| 4. Identity | EKS **Pod Identity** per service. No node-role permissions. No wildcards in any policy | A compromised pod gets that service's permissions, not the node's — i.e. not every service's |

**Layer 2, honestly.** "Never CIDRs" is the wrong absolute and this repository's own code
is the counterexample: the VPC endpoint security group takes a CIDR rule, because its
callers are *every* workload in the VPC and the CIDR is the VPC's own — it cannot widen
beyond the boundary that already contains it. A source-SG reference would have to name
every current and future workload SG, and the day someone forgets one it fails open by
omission. The rule that holds is narrower: prefer a source SG when the caller is a known
workload; a CIDR is acceptable only when it is the VPC's own block.

**Layer 4 is specified here and NOT implemented in this repository's Terraform.** There
is no `aws_eks_pod_identity_association` and no per-service role; the sample application
makes no AWS calls, so there was nothing to scope. What exists is the node role, carrying
ECR read and SSM — which means every pod on a node can use both. That is exactly the state
this layer exists to replace, so it is called out rather than implied away. (It used to
carry `AmazonEKS_CNI_Policy` as well, and dropping the VPC CNI dropped that with it: no
pod on a node can create or attach an ENI any more, which was the sharpest permission in
the set.) See the known weaknesses in [`README.md`](../../README.md).

Layer 3 is the one that is usually missing. Without NetworkPolicy, every pod in the cluster
can reach every other pod, so the careful subnet design in layer 1 protects nothing once an
attacker is inside any container.

**Egress is allow-listed, not just ingress.** Ingress rules stop attackers getting in;
egress rules stop data getting out, and the requirement here is about protecting PII.
VPC endpoints for S3, ECR, KMS, Secrets Manager and CloudWatch Logs mean the private
subnets need almost no internet egress at all — which is both the security control and, in
the case of ECR image pulls, the largest single reduction in the NAT data-processing bill.

### mTLS between services — and an honest description of what we get

[ADR-0003](0003-pii-encryption.md) requires pod-to-pod traffic encrypted. **Cilium with
WireGuard transparent encryption**, enabled with a flag, no sidecars.

Being precise about what that does and does not give us, because the two get conflated:

- It **does** encrypt all pod-to-pod traffic between nodes, satisfying "encrypted in
  transit" for an auditor and for a real attacker on the network path.
- It **does not** give per-workload mutual authentication. Encryption is node-to-node;
  authorisation is Cilium's identity model, not a certificate the receiving workload
  verifies.

Where we need genuine per-workload identity — the identity service that holds tier-3 PII —
that service terminates its own TLS with a SPIFFE certificate from cert-manager and
verifies the client's. One service doing real mTLS beats forty services claiming it.

### Paying the debugging tax

Non-negotiable, or the whole thing decays:

1. **Policies ship in audit mode first.** Cilium logs what *would* have been denied for two
   weeks before enforcement. Nothing is enforced on traffic we have not first observed.
2. **Hubble is on**, so "which policy dropped this?" is a 30-second answer with a flow log,
   not an afternoon. This is the single highest-leverage item in the ADR.
3. **A denied flow is an alert, not a mystery.** Drops are a metric with a dashboard; a
   spike after a deploy pages the deploying team.
4. **Policies live with the service**, in its own repo and chart. A team that owns its
   policy fixes it; a team that files a ticket against platform learns to ask for `0.0.0.0/0`.

### CIDR sizing — and the question that decides it

Cilium replaces the VPC CNI, so the first question is whether pods get VPC-routable IPs at
all. Under Cilium's ENI IPAM they would; under overlay mode (VXLAN, cluster-pool IPAM)
they get an address from Cilium's own pool and the VPC never sees them.

Routable pod IPs buy exactly four things, and this platform collects none of them:

| What it buys | Used here? |
|---|---|
| Security groups for pods | No. Layer 2 is instance SGs; pod-level control is layer 3 |
| Load balancer `target-type: ip`, pods registered directly | No. One NLB in front of ingress-nginx, instance targets ([`k8s/base/ingress.yaml`](../../k8s/base/ingress.yaml)) |
| Pod-granular VPC Flow Logs | No. Hubble answers this, at L3–L7, with policy verdicts attached |
| A caller in a peered VPC dialling a pod IP directly | No. Everything enters through the NLB, including the monolith during the strangler migration ([ADR-0001](0001-strangler-fig-migration.md)) |

So: **overlay mode, pods on `100.64.0.0/16`** (CGNAT space, `/24` per node — 256 nodes,
non-routable in the VPC by construction and so it cannot collide with a peer's addressing
during the migration). The VPC subnets then carry node ENIs, the NLB, the VPC endpoint
ENIs and the data tier — nothing that scales with pod count.

At the peak fleet from [architecture.md §2](../architecture.md#2-compute) — 34 nodes across
3 AZs, ~12 per AZ — a private subnet holds ~12 node ENIs, 5 endpoint ENIs and an NLB ENI.
Call it 20, double it for a surge replacement during a cluster upgrade, and it is 40.

| Subnet size | Usable IPs | Verdict |
|---|---|---|
| `/24` | 251 | Works, and leaves nothing for a mistake. A subnet cannot be resized |
| **`/22` per subnet per tier per AZ** | **1,019** | Chosen. 25x the peak requirement, nine of them out of a `/16` |
| `/20` | 4,091 | What this used to be, sized for VPC-CNI pod IPs. Paying for a property we just decided not to use |

The earlier version of this ADR sized `/20`s on "pods consume subnet IPs" and then declared
that Cilium replaces the VPC CNI two paragraphs later. Both could not be true. IPv4 space
is cheap but not free — an over-carved VPC is the thing that blocks the peering request two
years from now — and re-IPing a live cluster is expensive either way.

## Consequences

- **First incident under default-deny will be a policy problem**, and it will happen at a
  bad time. Mitigated by audit mode and Hubble, not eliminated.
- **Cilium replaces the VPC CNI**, which means the cluster's networking is no longer the
  AWS default path. That costs us AWS support's familiarity and gains us NetworkPolicy,
  Hubble and WireGuard without sidecars. It is the biggest bet in this ADR.
- **Overlay mode gives up pod-IP routability**, and the four things that depend on it are
  in the table above. Two more costs that are not in it: VXLAN adds ~50 bytes of
  encapsulation, so node MTU has to accommodate it or every large response fragments; and
  an engineer debugging from an EC2 box cannot curl a pod directly, only the Service.
  Moving to ENI IPAM later is possible and is a cluster rebuild, not a flag.
- **Nothing installs Cilium in this repository.** Like ingress-nginx and cert-manager it
  is a platform component layered on top of the Terraform, so the clusters this code
  provisions have no CNI until it is installed. Listed in README.md, known weaknesses.
- **SSM instead of SSH** means node access depends on the SSM agent and IAM. When SSM is
  broken, we have no shell — accepted deliberately: nodes are cattle, and the recovery path
  is to replace the node, not to log into it.
- **VPC endpoints cost ~$7.50/month each per AZ.** Roughly $130/month for the set across 3
  AZs, and they still come out ahead once ECR pull traffic stops crossing NAT.

## Rejected alternatives

**Istio (or any sidecar mesh) for mTLS and policy.** The honest attraction is that it gives
per-workload mTLS, L7 policy and the retry/timeout behaviour in
[ADR-0002](0002-service-communication.md) in one package. Rejected on overhead, with
numbers: at ~100 pods peak, a sidecar at 100m CPU and 100 MiB is **~10 vCPU and ~10 GiB of
pure infrastructure** — around three of our 34 nodes running nothing but proxies — plus two
extra hops on every call inside a 200 ms p99 budget, plus an upgrade story that has taken
down clusters. Reconsider at ~20+ services, or if per-workload mTLS becomes a hard audit
requirement rather than a strong preference. Ambient mesh removes much of this objection
and is the specific thing I would re-evaluate in six months.

**Security groups for pods instead of NetworkPolicy.** Uses the primitive the team already
knows and enforces in the VPC rather than in the CNI. Rejected because it is capped
(a limited number of branch ENIs per node), it does not express "this namespace may not
talk to that namespace", and it ties pod identity to an AWS construct that does not exist
in the local or CI environments — so nobody can test a policy before production.

**Wildcard IAM with permission boundaries as the safety net.** Fast to write and genuinely
better than nothing. Rejected because a boundary limits the *maximum* privilege, not the
*actual* one, and the audit question is what the role can do, not what it was prevented
from doing. IAM Access Analyzer generating policies from CloudTrail gets us tight policies
without hand-writing them, so the effort argument for wildcards does not hold.

**Flat network, trust the perimeter.** The genuine baseline, and cheaper. Rejected outright
by the brief's least-privilege requirement — and by the fact that a flat network turns any
single container compromise into access to every service's data at once.
