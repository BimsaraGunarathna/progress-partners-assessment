# Progress Partners: DevOps Senior Practical Assessment

Multi-environment AWS infrastructure in Terraform, a containerized service running on
Kubernetes, a gated CI/CD pipeline, SLO-based alerting, and an ADR set for the 10,000 rps
migration scenario.

The brief as issued is in [`ASSESSMENT.md`](ASSESSMENT.md).

```bash
make all       # emulator → state backend → dev environment → app → monitoring → logs
make verify    # every offline CI gate: fmt validate tidy test rules manifests secrets scan
make destroy   # tear it all down
```

Requires docker, terraform ≥ 1.10, kubectl and go. **No AWS account, no spend.**

---

## Read this first: it runs against a local AWS emulator

Everything here was applied and verified against [Floci](https://floci.io) (an MIT,
free, local emulator serving the AWS APIs) rather than a real AWS account. That is the
one decision that colours everything else, so it belongs at the top rather than in a
footnote.

**Why:** a take-home should be reproducible by whoever reviews it. Requiring a reviewer to
have an account, credentials and a tolerance for spend makes the work unverifiable. They
get to read code and take my word for it. This way `make all` reproduces the entire estate
on a laptop in a few minutes, and every claim below can be re-run.

**What it is not:** a claim that this ran on AWS. It did not.

**What makes it more than a mock:** `aws_eks_cluster` provisions a real k3s container, so
the workloads, probes, rolling updates, NetworkPolicies and Prometheus stack all ran on a
genuine Kubernetes control plane. And the **Terraform contains no emulator-specific
code**. Pointing it at the emulator is one environment variable, `AWS_ENDPOINT_URL`.
The identical configuration applies to real AWS.

Where the emulator diverges from AWS, it is documented rather than hidden:

| Divergence | Impact | Documented |
|---|---|---|
| `Describe*` omits tags and `flow_log.iam_role_arn` | A second `plan` on applied dev is not clean | [task1](evidence/task1-infrastructure.md#where-the-emulator-diverges-from-aws-an-honest-note) |
| `AssociateEncryptionConfig` unimplemented | Encryption config only settable at cluster create | [task1](evidence/task1-infrastructure.md) |
| EKS managed addon API unimplemented | `dev` sets `addon_versions = {}`, while staging and prod pin coredns and kube-proxy | [`envs/dev/main.tf`](terraform/envs/dev/main.tf) |
| EKS access entry API unimplemented | `dev` has no `access_entries`, while staging and prod map the deploy role to `pp:deploy` | [`envs/dev/main.tf`](terraform/envs/dev/main.tf) |

The last two rows are the **only** places the emulator reaches into the configuration, and
both are an empty variable in one environment rather than a branch in the modules. Both
were probed rather than assumed: `aws eks create-access-entry` against the emulator
returns an S3 `InvalidArgument`, which is what an unrouted path looks like there.

A row used to sit here claiming that this k3s build does not evaluate NetworkPolicy
`namespaceSelector`, with an overlay to work around it. **That was my mistake, not the
emulator's**. The probe ran from the wrong namespace, so a correct denial was read as a
broken feature. Re-tested with the source namespace recorded, every rule behaves as
written, and the overlay is deleted. The corrected matrix is in
[task2](evidence/task2-container.md#networkpolicy-enforced-and-my-first-test-of-it-was-wrong).

**With a real account I would change two lines** (`addon_versions` and `access_entries`
in dev), apply, capture the same evidence, and destroy it. The gap is in what has been
*proven*, not in what has been *written*.

---

## The five tasks

| Task | Where | Evidence |
|---|---|---|
| 1. Multi-environment infrastructure | [`terraform/`](terraform/) | [dev applied, 53 resources at the time. State locking proven enforced](evidence/task1-infrastructure.md) |
| 2. Containerization | [`app/`](app/), [`k8s/`](k8s/) | [20.8MB distroless image. 14,680 requests through a rolling restart, zero failures](evidence/task2-container.md) |
| 3. CI/CD | [`.github/workflows/`](.github/workflows/) | [OIDC, immutable pins verified upstream, scan gates, signed images](evidence/task3-pipeline.md) |
| 4. Observability | [`k8s/observability/`](k8s/observability/), [`k8s/logging/`](k8s/logging/), [`docs/runbooks/`](docs/runbooks/) | [the service killed outright, both alerts fired and split across receivers](evidence/task4-observability.md), and [logs tailed and enriched, CloudWatch leg blocked by the emulator](evidence/task4-observability.md#logs-fluent-bit-to-cloudwatch-logs) |
| 5. Architecture & ADRs | [`docs/adr/`](docs/adr/), [`docs/architecture.md`](docs/architecture.md) | Six ADRs with capacity arithmetic |

---

## Trade-offs

Cost, security, complexity and scalability: the four the brief names.

### Directory-per-environment, not `terraform workspace`

| | Workspaces | **Directory per environment** |
|---|---|---|
| Security | One backend, one credential set. No IAM boundary between dev and prod state, and state holds every sensitive value Terraform has seen | Separate state key per environment. In a real org, a separate account |
| Complexity | Less code, but the target environment lives in laptop CLI state | Some duplication, and `diff envs/dev/main.tf envs/prod/main.tf` shows exactly how environments differ |
| Safety | `terraform apply` after forgetting `workspace select` hits the wrong environment | The environment is the directory, visible in the PR diff |
| Change flow | One shared trunk | A module change bakes in dev, then staging, then prod |

HCP Terraform workspaces are a different thing (separate state and RBAC) and are fine.
The objection is to CLI workspaces for environment separation.

### S3 native locking, not a DynamoDB table

`use_lockfile = true` (Terraform 1.10+) uses S3 conditional writes. The DynamoDB table was
always a workaround for S3 lacking compare-and-swap, and it cost a second resource, a
second IAM policy and a second thing to get wrong. **Verified enforced, not just
configured**: a planted `.tflock` blocks a concurrent apply with `412 PreconditionFailed`.

### EKS, and when it would be wrong

Chosen because the JD names it and the scenario is Kubernetes-shaped. Honestly: for a
portfolio of small self-serve products, **ECS Fargate is often the better answer**. No
control plane fee per cluster, no node patching, no cluster upgrades. EKS earns its
complexity at multi-team scale, with bin-packing across many services, or where the
ecosystem (operators, NetworkPolicy, Karpenter) is genuinely used. Below that it is a
platform team's worth of overhead for a scheduler.

### No CPU limit on the container

Memory has a limit. CPU deliberately does not. A CPU limit throttles via CFS quota and adds
tail latency exactly under load, precisely when the 200 ms p99 objective is hardest to
hold. Requests drive scheduling and the HPA drives capacity. The limit only degrades the
metric it appears to protect.

### Hand-rolled modules, not `terraform-aws-modules`

In production I would use the community VPC and EKS modules. They are better tested than
anything I would write in two days, and choosing them is a senior signal, not a lazy one.
Here the priority was that every line is mine to defend in the technical review and that
the whole estate applies against the emulator. That is a deliberate inversion for a
take-home, and I would not repeat it at work.

---

## What this would cost on AWS

The estate is not running on AWS, so this is a model rather than a bill. Unit rates are
approximate list prices for `eu-west-1`. The arithmetic is shown so it can be checked
against the pricing calculator, and the conclusion survives a fair margin of error.

**prod** (3 AZs, NAT per AZ, 3× `m7g.large` on-demand):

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
reasons: traffic to AWS APIs never leaves the network, and ECR pulls stop crossing NAT.
But at this fleet size the NAT savings do not repay $197/month.

**What I would actually do:** keep the S3 gateway endpoint (free, and it carries the ECR
layer traffic that dominates the bill), keep `ecr.dkr` and `ecr.api`, and drop the rest in
dev. Reaching SSM over NAT costs pennies at dev's traffic volume. That is a ~60%
reduction in the endpoint line for no meaningful change in posture.

Which is the general point: **a security control with a recurring cost has to be sized to
the traffic it protects.** Nine endpoints per environment is the right answer at
10,000 rps and the wrong answer at 10.

---

## Security controls

| Control | Where |
|---|---|
| No static AWS keys anywhere: OIDC and short-lived | `.github/workflows/` |
| Separate read-only *plan* and write *apply* roles | `terraform.yml` |
| `permissions: {}` by default, granted per job | all workflows |
| Every `uses:` pinned immutably, with a commit SHA for actions and a digest for container actions | all workflows |
| Downloaded binaries checksum-verified before execution | `ci.yml` (kubeconform) |
| One build, one digest, so the image scanned is the image signed and deployed | `cd.yml` |
| SBOM and SLSA provenance attached to the pushed image, with cosign keyless signing after the scan passes | `cd.yml` |
| SBOM generated for the PR build and kept as an artifact. That build never leaves the runner (`push: false`), so there is no image to attach it to | `ci.yml` |
| Signature verified again immediately before the prod deploy | `cd.yml` |
| Deploys reference an image **digest**, never a tag | `cd.yml` |
| Prod **plan** approved by a human, then applied unchanged | `terraform.yml` |
| No port 22 anywhere, with SSM Session Manager instead | `modules/network`, `modules/cluster` |
| Data-tier subnets have **no route to the internet**, and the S3 endpoint on that route table is policy-scoped to this account | `modules/network` |
| Interface endpoints restricted to this account's principals | `modules/network/endpoints.tf` |
| State bucket: versioned, SSE-KMS, `prevent_destroy`, public access blocked | `terraform/bootstrap` |
| Kubernetes secrets encrypted in etcd with a customer-managed key | `modules/cluster` |
| Non-root, read-only rootfs, all capabilities dropped, seccomp | `k8s/base/deployment.yaml` |
| Namespace enforces the `restricted` Pod Security Standard | `k8s/base/namespace.yaml` |
| The one workload that cannot meet `restricted`, the node log agent, is isolated in its own namespace rather than relaxing a shared one | `k8s/logging/fluent-bit.yaml` |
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
2. **The CD deploy jobs have no runner that can reach the cluster.** Every environment's
   Kubernetes API endpoint is private, and a GitHub-hosted runner is on the public
   internet, so `kubectl` from a hosted runner cannot work. The jobs are labelled for a
   self-hosted runner in a private subnet and **no such runner is provisioned**, not in
   Terraform, not anywhere. The alternatives are CodeBuild in the VPC or an SSM tunnel.
   This is the largest single gap in the pipeline, and it comes from two individually
   correct decisions that were never checked against each other.
3. **IRSA exists in staging and prod only, and is unverified.** ADR-0004 layer 4
   specifies a role per service, and `terraform/modules/cluster/irsa.tf` now implements
   it: the cluster's OIDC issuer registered with IAM, and one real per-service role,
   Fluent Bit's log-shipping role, scoped to a single service account and a single log
   group, annotated in `k8s/logging-prod`. Dev cannot enable it because the emulator
   provisions a cluster with an empty identity block, so the code is plan-validated but
   has never been applied, and every other pod still runs on the node role's ECR read
   and SSM.
4. **Cluster-admin still belongs to whoever ran the first apply.** Staging and prod now
   map the deploy role to the `pp:deploy` group with an `aws_eks_access_entry`, and that
   group's only permissions are the namespace-scoped Role in `k8s/base/rbac.yaml`. But
   `bootstrap_cluster_creator_admin_permissions = true` remains, so the apply principal
   is admin and that grant is not visible in any diff. Dev has no access entries at all,
   because the emulator does not implement the API.
5. **No ingress controller, and no CNI.** `k8s/base/ingress.yaml` describes the path from
   the internet to the Service, but ingress-nginx, cert-manager and external-dns are
   cluster platform components installed outside this repository and not installed
   locally. The Ingress is schema-validated and unexercised. **Cilium is in the same
   category** and matters more: ADR-0004 makes it the CNI, the Terraform deliberately
   does not declare the `vpc-cni` addon, and nothing here installs Cilium, so a cluster
   this code provisions has no pod networking until the platform layer lands. The local
   k3s cluster the evidence runs on uses flannel, which is why the NetworkPolicy results
   in [task2](evidence/task2-container.md) are k3s's enforcement and not Cilium's.
6. **Only `dev` was applied.** `staging` and `prod` are plan-validated (55 and 67
   resources, re-planned after the CNI change, the ECR move, and the IRSA
   roles) and have never been stood up.
7. **A second `plan` on applied dev is not clean.** The cause is an emulator fidelity gap
   in returned tags, VPC endpoint policies, cluster logging and encryption config, and
   `flow_log.iam_role_arn`, diagnosed and documented in
   [task1](evidence/task1-infrastructure.md).
8. **The CloudWatch leg of log shipping is unverified.** Fluent Bit runs, tails and
   enriches records. Its AWS output plugin always speaks TLS and the emulator serves
   plaintext only, so nothing reaches a log group here. Detailed in
   [task4](evidence/task4-observability.md#where-this-stops-against-the-emulator-and-it-does-stop).
9. **No traces.** OpenTelemetry with tail-based sampling is specified in ADR-0006 and not
   implemented. It needs a stateful collector tier.
10. **No kube-state-metrics.** Grafana serves one provisioned golden-signals dashboard
    driven by the SLO recording rules, but `up` still has to stand in for pod readiness,
    which cannot distinguish "not ready" from "not scraped". The kubelet and cAdvisor jobs
    cover node and container metrics, and kube-state-metrics is what would add
    object-level state (desired vs ready replicas, and so on). In production this tier is
    `kube-prometheus-stack`.
11. **The admission webhook is a single point of failure by design.** Kyverno enforces
    image signatures fail closed on the checkout namespace, which is the correct security
    posture and also means a Kyverno outage stops checkout pods from starting. It runs one
    replica with no PodDisruptionBudget here. Production needs three replicas, a PDB, and
    IRSA on the Kyverno service account for ECR and Rekor access, stated in
    `k8s/admission/verify-images.yaml` rather than hidden.
12. **Single-region, and no standby.** Three AZs, one region. Argued rather than omitted in
    [architecture.md §6](docs/architecture.md#6-rejected-multi-region), but the honest
    version is that the recovery path is cross-region backups plus a Terraform rebuild, so
    the RTO is hours and nothing here has ever tested a restore.
13. **The sample application is mine.** The assessment's app was not attached, and Ayham
    Black confirmed on 13 Aug 2026 that any relevant application is acceptable. It is
    deliberately trivial. The graded surface is the container, not the business logic.

## What broke when I ran it

Everything above is a gap I chose to leave. These are defects the repository actually had,
found by executing claims rather than re-reading them, and they are listed because the
pattern is more useful than any individual fix:

| Defect | How it hid |
|---|---|
| The SHA-pinning proof in `evidence/` could not fail: `grep -v` treats `{40}` literally, and a `grep -v docker://` excluded the only two unpinned lines | It printed "(empty)" next to a command that emits 38 lines |
| `ReplicasDegraded` could never fire during a total outage, because `count()` over an empty vector returns empty, not 0 | Prometheus reports `health=ok` for a rule that can never produce a result |
| Alertmanager's `equal: [namespace]` inhibit rule and `group_by` matched a label no alert carried, because the recording rules used a bare `sum()` | Only one alert was ever fired in testing, so grouping was never exercised |
| `cd.yml` built the image twice with different exporters, so the digest scanned was not the digest deployed | The comment at the top of the file asserted they were bit-for-bit identical |
| The prod apply re-planned instead of applying the reviewed plan, and the uploaded artifact was never downloaded | The comment on the upload step described the gate as if it existed |
| Rollback skipped `deploy-prod` entirely and built a malformed image reference | Only reachable during an incident |
| The smoke test would have been rejected by the namespace's own Pod Security Standard, then denied by its own NetworkPolicy | Never ran: no cluster in CI |
| I concluded k3s ignores `namespaceSelector` from probes that ran in the wrong namespace | A negative result about someone else's software is hard to falsify and conveniently excuses your own config |
| The CI step added to unit-test the alert rules exited 1 on every run: `prom/prometheus` has `ENTRYPOINT ["/bin/prometheus"]`, so `docker run … sh -c '…'` handed the shell to Prometheus as arguments | It fails closed, so nothing shipped. But the step existed to prove the rules were tested and had never tested them. The Makefile target four lines from the same comment about local gates disagreeing with CI got it right |
| The NetworkPolicy exception for the smoke test was justified by an RBAC rule that did not exist anywhere in the repository | The justification was in a comment, and comments are not evaluated |

The common shape: **a check that cannot fail reads exactly like a check that passes**, and
a control described in a comment reads exactly like a control that exists. The fix in each
case was a test that fails first: CI now runs `make rules` rather than its own copy of the
command, so the local gate and the CI gate cannot drift apart again, and `make verify` runs
the full offline gate set rather than the subset it previously ran while claiming otherwise.

The last two rows are from the review pass after this section was written, which is the
honest reason to keep the section: the pattern did not stop once it had been named.

---

## Repository layout

```
├── app/                      Go service, Dockerfile, tests
├── terraform/
│   ├── bootstrap/            state backend + the shared ECR registry — run once
│   ├── modules/              network · cluster · ecr
│   └── envs/{dev,staging,prod}
├── k8s/
│   ├── base/                 deployment, service, ingress, HPA, PDB, NetworkPolicy, RBAC
│   ├── observability/        Prometheus, Alertmanager
│   │   ├── config/           prometheus.yml — a real file, not a YAML string
│   │   └── rules/            alert rules + promtool unit tests
│   ├── observability-prod/   overlay: the two labels that differ per environment
│   ├── logging/              Fluent Bit DaemonSet → CloudWatch Logs
│   │   └── config/           fluent-bit.conf — a real file, not a YAML string
│   └── logging-prod/         overlay: real endpoint, TLS on, no static credentials
├── scripts/                  check-runbooks.sh — a CI gate, not a helper
├── .github/workflows/        ci · terraform · cd
├── docs/
│   ├── architecture.md       assumptions and capacity arithmetic
│   ├── adr/                  Task 5 — six decision records
│   └── runbooks/             one per alert; alerts link here by URL
└── evidence/                 captured command output per task
```

**If this is submitted as a zip rather than a clone, delete `question/` and `answers/`
first.** Both are gitignored interview prep, so a clone never sees them and an archive of
the working directory does.
