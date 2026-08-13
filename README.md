# Progress Partners — DevOps Senior Practical Assessment

Multi-environment AWS infrastructure in Terraform, a containerized service running on
Kubernetes, a gated CI/CD pipeline, SLO-based alerting, and an ADR set for the 10,000 rps
migration scenario.

The brief as issued is in [`ASSESSMENT.md`](ASSESSMENT.md).

```bash
make all       # emulator → state backend → dev environment → app → monitoring
make verify    # every gate CI runs, offline, no cloud account
make destroy   # tear it all down
```

Requires docker, terraform ≥ 1.10, kubectl and go. **No AWS account, no spend.**

---

## Read this first: it runs against a local AWS emulator

Everything here was applied and verified against [Floci](https://floci.io) — an MIT,
free, local emulator serving the AWS APIs — rather than a real AWS account. That is the
one decision that colours everything else, so it belongs at the top rather than in a
footnote.

**Why:** a take-home should be reproducible by whoever reviews it. Requiring a reviewer to
have an account, credentials and a tolerance for spend makes the work unverifiable — they
get to read code and take my word for it. This way `make all` reproduces the entire estate
on a laptop in a few minutes, and every claim below can be re-run.

**What it is not:** a claim that this ran on AWS. It did not.

**What makes it more than a mock:** `aws_eks_cluster` provisions a real k3s container, so
the workloads, probes, rolling updates, NetworkPolicies and Prometheus stack all ran on a
genuine Kubernetes control plane. And the **Terraform contains no emulator-specific
code** — pointing it at the emulator is one environment variable, `AWS_ENDPOINT_URL`.
The identical configuration applies to real AWS.

Where the emulator diverges from AWS, it is documented rather than hidden:

| Divergence | Impact | Documented |
|---|---|---|
| `Describe*` omits tags and `flow_log.iam_role_arn` | A second `plan` on applied dev is not clean | [task1](evidence/task1-infrastructure.md#where-the-emulator-diverges-from-aws--an-honest-note) |
| `AssociateEncryptionConfig` unimplemented | Encryption config only settable at cluster create | [task1](evidence/task1-infrastructure.md) |
| k3s does not evaluate NetworkPolicy `namespaceSelector` | Base policy blocks Prometheus locally; overlay works around it | [task2](evidence/task2-container.md#networkpolicy--enforced-with-one-emulator-gap) |

**With a real account I would change nothing in the code** — I would apply `dev`, capture
the same evidence, and destroy it. The gap is in what has been *proven*, not in what has
been *written*.

---

## The five tasks

| Task | Where | Evidence |
|---|---|---|
| 1 — Multi-environment infrastructure | [`terraform/`](terraform/) | [dev applied, 53 resources; state locking proven enforced](evidence/task1-infrastructure.md) |
| 2 — Containerization | [`app/`](app/), [`k8s/`](k8s/) | [20.8MB distroless image; 11,537 requests through a rolling restart, zero failures](evidence/task2-container.md) |
| 3 — CI/CD | [`.github/workflows/`](.github/workflows/) | OIDC, SHA-pinned actions, scan gates, signed images |
| 4 — Observability | [`k8s/observability/`](k8s/observability/), [`docs/runbooks/`](docs/runbooks/) | [an alert forced to fire, followed to the pager](evidence/task4-observability.md) |
| 5 — Architecture & ADRs | [`docs/adr/`](docs/adr/), [`docs/architecture.md`](docs/architecture.md) | Six ADRs with capacity arithmetic |

---

## Trade-offs

Cost, security, complexity and scalability — the four the brief names.

### Directory-per-environment, not `terraform workspace`

| | Workspaces | **Directory per environment** |
|---|---|---|
| Security | One backend, one credential set. No IAM boundary between dev and prod state — and state holds every sensitive value Terraform has seen | Separate state key per environment; in a real org, a separate account |
| Complexity | Less code, but the target environment lives in laptop CLI state | Some duplication, and `diff envs/dev/main.tf envs/prod/main.tf` shows exactly how environments differ |
| Safety | `terraform apply` after forgetting `workspace select` hits the wrong environment | The environment is the directory, visible in the PR diff |
| Change flow | One shared trunk | A module change bakes in dev, then staging, then prod |

HCP Terraform workspaces are a different thing — separate state and RBAC — and are fine.
The objection is to CLI workspaces for environment separation.

### S3 native locking, not a DynamoDB table

`use_lockfile = true` (Terraform 1.10+) uses S3 conditional writes. The DynamoDB table was
always a workaround for S3 lacking compare-and-swap; it cost a second resource, a second
IAM policy and a second thing to get wrong. **Verified enforced, not just configured** — a
planted `.tflock` blocks a concurrent apply with `412 PreconditionFailed`.

### EKS, and when it would be wrong

Chosen because the JD names it and the scenario is Kubernetes-shaped. Honestly: for a
portfolio of small self-serve products, **ECS Fargate is often the better answer** — no
control plane fee per cluster, no node patching, no cluster upgrades. EKS earns its
complexity at multi-team scale, with bin-packing across many services, or where the
ecosystem (operators, NetworkPolicy, Karpenter) is genuinely used. Below that it is a
platform team's worth of overhead for a scheduler.

### No CPU limit on the container

Memory has a limit; CPU deliberately does not. A CPU limit throttles via CFS quota and adds
tail latency exactly under load — precisely when the 200 ms p99 objective is hardest to
hold. Requests drive scheduling and the HPA drives capacity; the limit only degrades the
metric it appears to protect.

### Hand-rolled modules, not `terraform-aws-modules`

In production I would use the community VPC and EKS modules — they are better tested than
anything I would write in two days, and choosing them is a senior signal, not a lazy one.
Here the priority was that every line is mine to defend in the technical review and that
the whole estate applies against the emulator. That is a deliberate inversion for a
take-home, and I would not repeat it at work.

---

## What this would cost on AWS

The estate is not running on AWS, so this is a model rather than a bill. Unit rates are
approximate list prices for `eu-west-1` — the arithmetic is shown so it can be checked
against the pricing calculator, and the conclusion survives a fair margin of error.

**prod** — 3 AZs, NAT per AZ, 3× `m7g.large` on-demand:

| Item | Arithmetic | ≈ $/month |
|---|---|---|
| EKS control plane | $0.10/hr × 730 | 73 |
| Nodes (3 × m7g.large, on-demand) | 3 × ~$0.09/hr × 730 | 197 |
| NAT gateways (3) | 3 × ~$0.045/hr × 730 | 99 |
| **Interface VPC endpoints (9 × 3 AZ)** | 27 × ~$0.01/hr × 730 | **197** |
| CloudWatch logs (incl. audit) | volume-dependent | 20–50 |
| KMS keys, ECR storage | 2 × $1, plus storage | 3 |
| | | **≈ 590** + data transfer |

**The line worth staring at is the endpoints.** At 9 interface endpoints across 3 AZs they
cost roughly as much as the entire node fleet, and in **dev they cost more than the
compute** (~$131 of endpoints against ~$20 of Spot nodes). I put them in for good
reasons — traffic to AWS APIs never leaves the network, and ECR pulls stop crossing NAT —
but at this fleet size the NAT savings do not repay $197/month.

**What I would actually do:** keep the S3 gateway endpoint (free, and it carries the ECR
layer traffic that dominates the bill), keep `ecr.dkr` and `ecr.api`, and drop the rest in
dev — reaching SSM over NAT costs pennies at dev's traffic volume. That is a ~60%
reduction in the endpoint line for no meaningful change in posture.

Which is the general point: **a security control with a recurring cost has to be sized to
the traffic it protects.** Nine endpoints per environment is the right answer at
10,000 rps and the wrong answer at 10.

---

## Security controls

| Control | Where |
|---|---|
| No static AWS keys anywhere — OIDC, short-lived | `.github/workflows/` |
| Separate read-only *plan* and write *apply* roles | `terraform.yml` |
| `permissions: {}` by default, granted per job | all workflows |
| Every action pinned to a commit SHA, not a tag | all workflows |
| Image scan gate before push, SBOM, cosign keyless signing | `ci.yml`, `cd.yml` |
| Signature verified again immediately before the prod deploy | `cd.yml` |
| Deploys reference an image **digest**, never a tag | `cd.yml` |
| Prod apply and deploy behind a required human approval | GitHub environments |
| No port 22 anywhere; SSM Session Manager instead | `modules/network`, `modules/cluster` |
| Data-tier subnets have **no route to the internet** | `modules/network/main.tf` |
| State bucket: versioned, SSE-KMS, `prevent_destroy`, public access blocked | `terraform/bootstrap` |
| Kubernetes secrets encrypted in etcd with a customer-managed key | `modules/cluster` |
| Non-root, read-only rootfs, all capabilities dropped, seccomp | `k8s/base/deployment.yaml` |
| Namespace enforces the `restricted` Pod Security Standard | `k8s/base/namespace.yaml` |
| Default-deny NetworkPolicy, egress allow-listed | `k8s/base/networkpolicy.yaml` |
| Prometheus RBAC is read-only and narrow, not cluster-admin | `k8s/observability` |

The IaC scan found a real problem and it was fixed rather than suppressed: dev originally
had a public EKS endpoint locked to an office CIDR, which Trivy flagged CRITICAL
(AWS-0040/0041). Dev is now private like everything else. Least privilege relaxed in dev is
least privilege nobody has tested.

---

## Known weaknesses

The honest list. Everything here is a real gap, not a rhetorical one.

1. **Nothing ran on real AWS.** Covered at the top. The strongest single improvement would
   be applying `dev` to a real account for an hour.
2. **Only `dev` was applied.** `staging` and `prod` are plan-validated (53 and 65
   resources) and have never been stood up.
3. **A second `plan` on applied dev is not clean** — an emulator fidelity gap in returned
   tags and `flow_log.iam_role_arn`, diagnosed and documented in
   [task1](evidence/task1-infrastructure.md).
4. **No logs pipeline.** Fluent Bit → CloudWatch is designed, not built. First thing I
   would add back.
5. **No traces.** OpenTelemetry with tail-based sampling is specified in ADR-0006 and not
   implemented; it needs a stateful collector tier.
6. **No Grafana and no kube-state-metrics**, so there are no dashboards and node/pod-level
   alerting is thinner than it should be. In production this is `kube-prometheus-stack`.
7. **The HPA cannot scale in the local cluster** — no metrics-server, so it reports
   `cpu: <unknown>`. The manifest is correct; the local environment cannot exercise it.
8. **Single-region.** Multi-region is not addressed anywhere, including in the ADRs.
9. **The sample application is mine.** The assessment's app was not attached; Ayham Black
   confirmed on 13 Aug 2026 that any relevant application is acceptable. It is deliberately
   trivial — the graded surface is the container, not the business logic.

---

## Repository layout

```
├── app/                      Go service, Dockerfile, tests
├── terraform/
│   ├── bootstrap/            state backend — run once, local state, documented
│   ├── modules/              network · cluster · ecr
│   └── envs/{dev,staging,prod}
├── k8s/
│   ├── base/                 deployment, service, HPA, PDB, NetworkPolicy
│   ├── observability/        Prometheus, Alertmanager, alert rules
│   └── overlays/local-emulator/   works around one emulator limitation
├── .github/workflows/        ci · terraform · cd
├── docs/
│   ├── architecture.md       assumptions and capacity arithmetic
│   ├── adr/                  Task 5 — six decision records
│   └── runbooks/             one per alert; alerts link here by URL
└── evidence/                 captured command output per task
```
