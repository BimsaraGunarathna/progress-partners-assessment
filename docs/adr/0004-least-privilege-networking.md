# ADR-0004: Least privilege in four layers, and what it costs to run

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform, Security

## Context

Least privilege is a **debugging tax**: every incident whose answer is "a policy blocked it" trains the team
to write wider policies, and eighteen months later the default is `allow all` with extra steps. So this ADR
has two jobs: define the layers, and define how we pay the tax.

## Decision

### Four layers, each catching what the one above misses

| Layer | Control | Catches |
|---|---|---|
| 1. Subnet | 3 tiers per AZ: public (ALB only), private (pods), **data (no NAT route)** | A compromised database or cache cannot call out. Exfiltration needs a second hop |
| 2. Instance | Security groups **referencing other security groups** wherever the caller is a known workload (the pattern for real AWS, not built here, see below). **No port 22 anywhere**, SSM Session Manager instead | Lateral movement between tiers. Removes the bastion, the SSH key distribution problem, and the audit finding |
| 3. Pod | Cilium `NetworkPolicy`, **default-deny per namespace**, explicit egress allow-lists | Lateral movement *inside* the cluster, which layers 1–2 cannot see at all |
| 4. Identity | **IRSA**, one IAM role per service account. No node-role permissions, no wildcards | A compromised pod gets that service's permissions, not the node's, i.e. not every service's |

Layer 3 is the one usually missing: without NetworkPolicy, layer 1's subnet design protects nothing once an
attacker is inside any container.

**Layer 2, honestly.** No SG-to-SG rule exists in this repository, because the Terraform creates exactly one
security group, the VPC endpoint one in
[`endpoints.tf`](../../terraform/modules/network/endpoints.tf), and there is nothing for it to reference. On
real AWS the data tier and the node groups are separate SGs and source-SG referencing is the pattern. The
caveat holds either way: "never CIDRs" is the wrong absolute, because that endpoint SG's callers are *every*
workload in the VPC and the CIDR is the VPC's own, so it cannot widen beyond a boundary that already contains
it, while a source-SG reference there would have to name every future workload SG and fails open the day
someone forgets one. The rule: source SG for a known workload, CIDR only when it is the VPC's block.

**Layer 4 is implemented, for one service.**
[`irsa.tf`](../../terraform/modules/cluster/irsa.tf) registers the cluster's OIDC issuer with IAM and creates
the one role a workload here needs: Fluent Bit's, trust policy pinning `sub` to
`system:serviceaccount:logging:fluent-bit`, permissions limited to writing one CloudWatch log group.
[`k8s/logging-prod`](../../k8s/logging-prod/kustomization.yaml) annotates that service account with the role
ARN and deletes the static keys dev uses. That is IRSA, the OIDC web-identity federation, not EKS Pod
Identity: Pod Identity needs the `eks-pod-identity-agent` addon plus an association per workload, nothing
here declares that addon, and it is the better greenfield default to move to when it does.

Two limits. `enable_irsa` is false in dev, since the emulator provisions a cluster with an empty identity
block and there is no issuer to register, so this code is plan-validated and has never been applied. And
every other pod still runs on the node role carrying ECR read and SSM, exactly the state this layer replaces,
called out rather than implied away. (It carried `AmazonEKS_CNI_Policy` too, and dropping the VPC CNI dropped
that with it, so no pod can create or attach an ENI.) See known weaknesses in [`README.md`](../../README.md).

**Egress is allow-listed, not just ingress.** Ingress stops attackers getting in, egress stops PII getting
out. VPC endpoints for S3, ECR, KMS, Secrets Manager and CloudWatch Logs leave private subnets needing
almost no internet egress, which via ECR pulls is also the largest single cut to the NAT bill.

### mTLS between services, and what we actually get

[ADR-0003](0003-pii-encryption.md) requires pod-to-pod traffic encrypted: **Cilium with WireGuard
transparent encryption**, one flag, no sidecars. The two halves get conflated, so precisely: it **does**
encrypt all pod-to-pod traffic between nodes, which satisfies "encrypted in transit" for an auditor and for a
real attacker on the network path. It **does not** give per-workload mutual authentication, because
encryption is node-to-node and authorisation is Cilium's identity model, not a certificate the receiving
workload verifies.

Where we need real per-workload identity (the identity service holding tier-3 PII), that service terminates
its own TLS with a SPIFFE certificate from cert-manager and verifies the client's. One service doing real
mTLS beats forty claiming it.

### Paying the debugging tax

1. **Audit mode first.** Cilium logs what *would* have been denied for two weeks. Nothing is enforced on
   traffic we have not first observed.
2. **Hubble is on**, so "which policy dropped this?" is a 30-second flow-log answer. Cheapest thing in this
   ADR, and the one that decides whether anyone keeps the policies on.
3. **Drops are a metric, and a spike after a deploy pages the deploying team.** A denied flow should not
   arrive as a mystery.
4. **Policies live with the service.** A team that owns its policy fixes it. A team that files a ticket
   against platform learns to ask for `0.0.0.0/0`.

### CIDR sizing

Cilium replaces the VPC CNI, so do pods get VPC-routable IPs? Under ENI IPAM yes. Under overlay mode (VXLAN,
cluster-pool IPAM) they take an address from Cilium's pool and the VPC never sees them. Routable pod IPs buy
four things, and we collect none:

| What it buys | Used here? |
|---|---|
| Security groups for pods | No. Layer 2 is instance SGs, pod-level control is layer 3 |
| Load balancer `target-type: ip` | No. One NLB in front of ingress-nginx, instance targets ([`k8s/base/ingress.yaml`](../../k8s/base/ingress.yaml)) |
| Pod-granular VPC Flow Logs | No. Hubble answers this at L3–L7, with policy verdicts attached |
| A peered-VPC caller dialling a pod IP | No. Everything enters through the NLB, including the monolith during the migration ([ADR-0001](0001-strangler-fig-migration.md)) |

So: **overlay mode, pods on `100.64.0.0/16`** (CGNAT, `/24` per node for 256 nodes, non-routable in the VPC
by construction, so it cannot collide with a peer's addressing during the migration). VPC subnets then carry
node ENIs, the NLB, endpoint ENIs and the data tier, nothing that scales with pod count. At the peak fleet of
34 nodes across 3 AZs ([architecture.md §2](../architecture.md#2-compute)) a private subnet holds ~20 ENIs,
doubled for a surge replacement during a cluster upgrade: 40.

| Subnet size | Usable IPs | Verdict |
|---|---|---|
| `/24` | 251 | Works, and leaves nothing for a mistake. A subnet cannot be resized |
| **`/22` per subnet per tier per AZ** | **1,019** | Chosen. 25x the peak requirement, nine of them out of a `/16` |
| `/20` | 4,091 | What this used to be, sized for VPC-CNI pod IPs we then decided not to use |

IPv4 is cheap but not free, and an over-carved VPC blocks the peering request two years out.

## Consequences

- **The first incident under default-deny will be a policy problem**, at a bad time. Audit mode and Hubble
  mitigate that. They do not eliminate it.
- **Cilium replaces the VPC CNI**, so networking leaves the AWS default path, costing AWS support's
  familiarity and gaining NetworkPolicy, Hubble and WireGuard without sidecars. Biggest bet here.
- **Overlay mode gives up pod-IP routability**: the four things above, plus VXLAN's ~50 bytes of
  encapsulation (node MTU must fit it or large responses fragment) and no curling a pod from an EC2 box,
  only the Service. Moving to ENI IPAM later is a cluster rebuild, not a flag.
- **Nothing installs Cilium in this repository.** Like ingress-nginx and cert-manager it layers on top of
  the Terraform, so the clusters this code provisions have no CNI until it is installed.
- **IRSA ties role trust to one cluster's OIDC issuer**, so rebuilding a cluster mints a new issuer and every
  role's trust policy has to be re-pointed. One Terraform apply, but not a step a rebuild can skip. Layer 4
  also gets no coverage in dev, since `enable_irsa` is off there.
- **SSM instead of SSH** means broken SSM leaves no shell. Accepted: nodes are cattle, so the recovery path
  is to replace one.
- **VPC endpoints cost ~$7.50/month each per AZ**, ~$130/month across 3 AZs, still ahead once ECR pulls
  stop crossing NAT.

## Rejected alternatives

**Istio (or any sidecar mesh).** Gives per-workload mTLS, L7 policy and
[ADR-0002](0002-service-communication.md)'s retry/timeout behaviour in one package. Rejected on overhead: at
~100 pods peak, a sidecar at 100m CPU and 100 MiB is **~10 vCPU and ~10 GiB of pure infrastructure**, three of
our 34 nodes running nothing but proxies, plus two extra hops inside a 200 ms p99 budget. Reconsider at ~20+
services or if per-workload mTLS becomes a hard audit requirement. Ambient mesh removes much of this objection
and is what I would re-evaluate in six months.

**Security groups for pods instead of NetworkPolicy.** Capped by branch ENIs per node, cannot express "this
namespace may not talk to that namespace", and ties pod identity to an AWS construct absent from local and
CI, so nobody can test a policy before production.

**Wildcard IAM with permission boundaries.** A boundary limits *maximum* privilege, not actual privilege,
and the audit question is what the role can do. IAM Access Analyzer generates tight policies from CloudTrail
anyway.

**Flat network, trust the perimeter.** The genuine baseline, and cheaper. Rejected by the brief, and because
a flat network turns one container compromise into access to every service's data.
