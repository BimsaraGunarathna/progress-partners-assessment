# COMMENTARY

Presentation companion for the technical review. One section per task: what was done, why, a diagram, and the points worth pausing on. Everything here is backed by code or captured evidence in this repository.

## How to read this submission

- Everything ran against a local AWS emulator (Floci), so `make all` reproduces the estate on any laptop. The Terraform has zero emulator-specific code; real AWS is one env var away.
- Evidence over claims: each task has an `evidence/` file of captured command output, because the infrastructure was destroyed after capture.
- The README's "Known weaknesses" and "What broke when I ran it" sections are deliberate: gaps are disclosed with fixes, not hidden.

## Task 1: Multi-environment infrastructure (30 marks)

### What was done

- Three Terraform roots under `terraform/envs/{dev,staging,prod}`, each calling shared hand-rolled modules (`network`, `cluster`, `ecr`); environments differ in code, visible via `diff envs/dev/main.tf envs/prod/main.tf`.
- Separate `terraform/bootstrap` root (local state, deliberately): S3 state bucket with SSE-KMS, rotation-enabled KMS key, versioning, public-access block, 90-day old-version lifecycle, plus the shared ECR repo.
- Three-tier VPC per env: public / private / data subnets as /22s from a /16, one per AZ; the data tier has no internet route at all (verified via route-table dump in `evidence/task1-infrastructure.md`).
- 9 interface VPC endpoints plus the free S3 gateway endpoint, all with account-scoped policies (`modules/network/endpoints.tf`); VPC flow logs with a scoped IAM role.
- EKS cluster + node group; IRSA (OIDC provider + Fluent Bit role) in staging/prod (`modules/cluster/irsa.tf`); prod is private-endpoint, 3 AZ, NAT-per-AZ, on-demand m7g; dev is 2 AZ, 1 NAT, Spot t4g.medium.
- dev fully applied; staging (55 resources) and prod (67) plan-validated; all three validate clean. The 12-resource staging-to-prod gap is itemised and reconciles.
- Found and fixed a latent bug: `module "ecr"` in all three roots with one name collides on the second apply, so the registry moved to bootstrap.

### Why

- Directory-per-env over CLI workspaces: no `workspace select` foot-gun, separate state key (an IAM boundary), and the environment is visible in the PR diff.
- S3 native locking (`use_lockfile`, TF 1.10+) over DynamoDB: the table was a workaround for missing compare-and-swap; one fewer resource, policy, and failure mode.
- VPC endpoints: AWS API traffic never leaves the network and ECR pulls skip NAT; policies attached because a policy-less endpoint reopens the exfiltration path the data tier closes.
- Single NAT in dev/staging, NAT-per-AZ in prod: ~$66/month buys egress that survives an AZ loss; not worth it below prod.
- Private-only EKS API in prod: the control plane is unreachable from the internet; deploys go via CI, not laptops.
- Hand-rolled modules over `terraform-aws-modules`: deliberate for a take-home (every line defensible, applies against the emulator); the README states community modules are the production choice.

### Diagram: prod network

```mermaid
flowchart TB
  subgraph VPC["prod VPC 10.30.0.0/16"]
    IGW[Internet Gateway]
    subgraph AZa["AZ a"]
      PUBa[Public /22]
      NATa[NAT GW]
      PRIVa[Private /22]
      DATAa["Data /22 - no egress"]
    end
    subgraph AZb["AZ b"]
      PUBb[Public /22]
      NATb[NAT GW]
      PRIVb[Private /22]
      DATAb[Data /22]
    end
    subgraph AZc["AZ c"]
      PUBc[Public /22]
      NATc[NAT GW]
      PRIVc[Private /22]
      DATAc[Data /22]
    end
    EKS["EKS - private API only"]
    EP["9 interface endpoints:<br/>ECR, KMS, SM, STS, logs, SSM"]
    S3EP["S3 gateway endpoint - free"]
  end
  IGW --> PUBa & PUBb & PUBc
  PUBa --> NATa --> PRIVa
  PUBb --> NATb --> PRIVb
  PUBc --> NATc --> PRIVc
  PRIVa & PRIVb & PRIVc --> EKS
  PRIVa --> EP
  PRIVa & DATAa --> S3EP
```

### Talking points

- Locking is proven enforced, not just configured: a planted `.tflock` made a concurrent plan fail with `412 PreconditionFailed` from S3's conditional write, the same mechanism as real AWS.
- The estate is costed: prod is about $590/month, with the self-critique that 27 endpoint ENIs (~$197) cost as much as the node fleet, and a concrete ~60% cut proposed for dev.
- The staging-to-prod 12-resource delta is arithmetically reconciled (subnets +3, route tables +1, NATs +2, EIPs +2, and so on), including a correction that interface endpoints do not contribute, which caught an earlier wrong claim.


## Task 2: Containerization (20 marks)

### What was done

- Multi-stage build (`app/Dockerfile`): `golang:1.26-alpine` builder to `gcr.io/distroless/static-debian12`, both stages pinned by SHA256 digest, not tag.
- Final image 20.8 MB; static binary via `CGO_ENABLED=0`, `-trimpath -ldflags="-s -w"`.
- Non-root baked into the image: `USER 65532:65532`, numeric so `runAsNonRoot` can validate it.
- Hardened runtime (`k8s/base/deployment.yaml`): read-only rootfs, drop ALL capabilities, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, no service-account token mount.
- Namespace enforces the `restricted` Pod Security Standard, so the API server rejects non-compliant pods regardless of manifest author.
- Default-deny ingress and egress NetworkPolicy with three explicit exceptions: ingress-nginx, Prometheus, and a labeled smoke-test pod; the label is only settable via RBAC-restricted pod creation.
- Three probes (startup, liveness, readiness) answering three different questions; readiness flips to 503 on SIGTERM to drive drain.
- HPA 3-20 replicas at 60% CPU, PDB `maxUnavailable: 25%`.

### Why

- Distroless static runtime: no shell, no curl, no libc, so an attacker with RCE has nothing to pivot with.
- Non-root plus read-only rootfs: containment defaults; the one writable path is an explicit `/tmp` emptyDir.
- Exec-form `ENTRYPOINT`: the binary is PID 1 and receives SIGTERM directly. Shell form eats the signal, so every pod gets SIGKILLed at grace-deadline and drops in-flight requests on each deploy.
- Memory limit but no CPU limit: OOM is a hard failure worth bounding; a CPU limit throttles via CFS quota and adds tail latency exactly when the 200 ms p99 is hardest to hold.
- Default-deny egress: the service makes no outbound calls, so a compromised pod cannot reach the internet, the metadata endpoint, or other services. DNS is the whole allow-list.
- PDB as a percentage: `minAvailable: 2` looked fine at 3 replicas but permits 18 evictions at 20; `maxUnavailable: 25%` binds at every scale.

### Diagram: pod security layering

```mermaid
flowchart TD
    NS["Namespace: PSS restricted<br/>(API server rejects privileged pods)"] --> SC["Pod securityContext<br/>runAsNonRoot 65532, seccomp"]
    SC --> CSC["Container: read-only rootfs,<br/>drop ALL caps, no privesc"]
    CSC --> NP["NetworkPolicy: default-deny in+out"]
    NP --> I1["ingress-nginx :8080"]
    NP --> I2["Prometheus scrape"]
    NP --> I3["smoke-test label<br/>(RBAC-gated)"]
    NP --> E1["egress: DNS only"]
    CSC --> AV["Availability layer"]
    AV --> PR["3 probes: startup / liveness / readiness"]
    AV --> HPA["HPA 3-20 @ 60% CPU"]
    AV --> PDB["PDB maxUnavailable 25%"]
```

### Talking points

- 14,680 requests through a full rolling restart with zero failures; the result depends on four settings agreeing (`maxUnavailable: 0`, readiness flip, drain after unready, 45 s grace exceeding drain + shutdown).
- Mea culpa story: first concluded k3s ignored `namespaceSelector`. Wrong; the probe ran from `default` against a rule admitting only `monitoring`, so the denial was correct. Lesson: negative results about someone else's software need a control most.
- Same-namespace denial is the underrated row in the probe table: `podSelector: {}` default-deny means a compromised sidecar cannot reach the app beside it (`evidence/task2-container.md`).


## Task 3: CI/CD (20 marks)

### What was done

- OIDC federation to AWS; zero static keys in secrets (`terraform.yml:8-11`, `cd.yml:47`).
- Read-only plan role vs write apply role; prod applies the exact plan bytes the approver saw, no re-plan (`terraform.yml:87, 205, 264-270`).
- Every action pinned to a commit SHA or image digest; the kubeconform binary is sha256-verified before execution (`ci.yml`).
- Build once, one digest; scan, sign, and both deploys all reference it, never a tag (`cd.yml:64-77, 205`).
- Trivy gate fails on fixable HIGH/CRITICAL; failed images are deleted from ECR (`ci.yml:127-134`, `cd.yml:109-114`).
- Cosign keyless signing after the scan, so a signature means "passed the gate"; SLSA provenance + SBOM attached at push.
- Dev deploy, smoke test, manual prod approval via a GitHub environment, signature re-verified before each deploy, automatic `rollout undo` on failure.
- Kyverno `verifyImages` ClusterPolicy re-checks the same keyless identity at admission, fail-closed, so `kubectl` cannot bypass the pipeline (`k8s/admission/verify-images.yaml`).

### Why

- OIDC over keys: a leaked token expires in an hour and only works from this repo; a leaked key works until noticed.
- Build once: a rebuild for prod can resolve different layers, so the thing tested is not the thing shipped.
- Digest deploys: tags are mutable between scan and pull; a digest is the content.
- Verify at deploy and at admission: pipeline checks protect the pipeline's path, not the cluster.
- `ignore-unfixed: true`: a gate teams cannot act on gets disabled, and a disabled scanner protects nothing.
- Rollback via `workflow_dispatch` with a digest input: recovery must not wait on a build that may itself be broken.

### Diagram: pipeline flow

```mermaid
flowchart TD
    PR[Pull request] --> CI["CI: test, gitleaks,<br/>build+Trivy, kubeconform, promtool"]
    CI --> M[Merge to main]
    M --> B["Build once, push by digest<br/>SBOM + SLSA provenance"]
    B --> SC{Trivy scan digest}
    SC -- fail --> DEL[Delete image from ECR]
    SC -- pass --> SIGN[cosign keyless sign]
    SIGN --> VD[Verify signature] --> DEV[Deploy dev by digest]
    DEV --> SD{Smoke test}
    SD -- fail --> RBD[rollout undo dev]
    SD -- pass --> APP[Manual prod approval]
    APP --> VP[Verify signature] --> KYV["Kyverno verifyImages<br/>at admission"]
    KYV --> PROD[Deploy prod by digest]
    PROD --> SP{Smoke test}
    SP -- fail --> RBP[rollout undo prod]
    SP -- pass --> DONE[Live]
```

### Known gaps to volunteer

- No runner can reach any cluster: all API endpoints are private and the `vpc-eu-west-1` self-hosted runner was never provisioned (`cd.yml:130-143`). The deploy jobs have never run.
- RBAC mismatch: the deploy role only allows deployment patch plus smoke-test pods (`k8s/base/rbac.yaml:22-24`), but cd.yml runs `kubectl apply -k k8s/base` (`cd.yml:206, 316`), which creates Services, NetworkPolicies, and the Role itself. It would 403 on first run. Fix: narrow the pipeline to image promotion, not widen the Role.
- `cancel-in-progress: false` (`cd.yml:34`) means an emergency rollback queues behind a wedged failing deploy instead of preempting it.

### Talking points

- The evidence file's theme: three "gates" that could never fail were found by executing the claim, not reading it. The unpinned-actions grep, the promtool entrypoint bug, and the CEL matchConditions trap that silently disabled Kyverno verification.
- Rollback path defects (skipped-job outputs, missing `always()`) were only reachable during an incident, which is why that path got the same scrutiny as the happy path.


## Task 4: Observability and telemetry (20 marks)

### What was done

- Prometheus (`k8s/observability/config/prometheus.yml`): opt-in pod scraping by annotation, kubelet + cAdvisor system metrics with cardinality drops, external labels expanded at startup.
- Recording rules (`rules/slo.rules.yml`): error ratio at 5m/30m/1h/6h, aggregated `by (namespace)` so routing and inhibition labels survive.
- SLO burn-rate alerts against a 99.9% objective: 14.4x fast burn pages, 6x slow burn tickets, each requiring two windows.
- Health alerts: `LatencyObjectiveBreached` (p99 > 200 ms), `ReplicasDegraded` (ratio vs the PDB's 25%), `ScrapeTargetDown`, `NoScrapeTargets` via `absent()`.
- Promtool unit tests run in CI; every alert is tested both for firing and for staying quiet.
- Alertmanager: severity routing (page vs tickets), two scoped inhibit rules, webhook URLs via `url_file` from Secrets.
- A runbook per alert enforced by `scripts/check-runbooks.sh` in CI: counts match, and every URL resolves to a file in `docs/runbooks/` (4 runbooks).
- Grafana golden-signals dashboard provisioned from files, panels reading the recording rules; Fluent Bit DaemonSet ships enriched container logs toward CloudWatch.

### Why

- Symptom-based alerts (error ratio, latency), not cause-based: users feel symptoms; causes go in runbooks.
- Two burn-rate windows per alert: the short window stops an already-ended spike from paging ten minutes later.
- Fast burn pages, slow burn tickets: 5 days of budget does not justify waking someone, and mixing them trains on-call to ignore pages.
- Runbook URL CI gate: "every alert has a runbook" is otherwise a sentence, not a property.
- Real config files rendered by kustomize configMapGenerator, not YAML strings: promtool can test them, and edits roll pods via content hash.
- Fallbacks (`or on() vector(0)`, `clamp_min`) because empty vectors and NaN make alerts fail silently, identical to "healthy".

### Diagram: telemetry flow

```mermaid
flowchart LR
  subgraph Metrics
    A["app /metrics"] --> P[Prometheus]
    K["kubelet + cAdvisor"] --> P
    P --> RR["recording rules<br/>error ratio x4 windows"]
    RR --> AR["alert rules<br/>burn rate, latency, health"]
    AR --> AM["Alertmanager<br/>route + inhibit"]
    AM -->|severity=page| PG[pager]
    AM -->|default| TK[tickets]
    AR -. runbook_url .-> RB["docs/runbooks/"]
  end
  subgraph Logs
    N[node containers] --> FB["Fluent Bit<br/>tail + CRI + k8s metadata"]
    FB -->|TLS-only plugin| CW[CloudWatch Logs]
    CW -. "blocked: emulator has no TLS listener" .- X[stdout echo instead]
  end
```

### Talking points

- Killed the service outright (`--replicas=0`): `NoScrapeTargets` paged at ~7 min, `ReplicasDegraded` ticketed at ~20, landing in different receivers, proving routing, grouping, and the namespace labels end to end (`evidence/task4-observability.md`).
- The `ReplicasDegraded` story: `count() < 3` was empty in a total outage and frozen against the HPA; the promtool test was written first and watched fail against the old rule.
- Honest gaps: no kube-state-metrics (unschedulable pods invisible), no traces (ADR-designed only), CloudWatch leg blocked by the emulator's missing TLS.


## Task 5: Architecture and ADRs (30 marks)

### What was done

- Six ADRs in `docs/adr/`, each with a "rejected alternatives" section giving real reasons: strangler-fig migration, service communication, PII encryption, least-privilege networking, data ownership, observability at scale.
- A capacity model in `docs/architecture.md` with nine numbered assumptions (A1-A9), each with the reason for the number. Two (business shape, multi-cloud data platform) are flagged as guesses because the brief does not state them.
- A target-architecture mermaid diagram in `docs/architecture.md` §5.

### Why the arithmetic matters

- 10,000 rps is not the load: at 2.5x internal call amplification the fleet serves ~25,000 rps, and at a 2x peak ratio it bursts to 20,000 at the edge.
- 5 ms CPU per request gives 200 rps per pod at 60% utilisation, so 50 pods sustained, 100 at peak, ~34 `m7g.2xlarge` nodes across 3 AZs.
- The real constraint is connections, not CPU: 100 pods x 10 connections = 1,000, the ceiling of a `db.r7g.4xlarge`. That is why RDS Proxy in transaction pooling and database-per-service (ADR-0005) are load-bearing, not fashion.
- Cache hit ratio is a paged SLI: read load on Postgres is `8,000 x (1 - hit)`. At 90% that is 800 rps; at 50% the primary saturates. A key-format change in a deploy can cause that.
- Scaling on CPU reacts after the queue builds: scale on rps/in-flight via KEDA, Karpenter for nodes, 20% warm headroom because a cold node is 40-90 s.

### The migration story (ADR-0001)

- Strangler fig, not big bang: route by path at the gateway, extract services one at a time, CDC out of the monolith database.
- Every phase has a rollback: flip the route back. Nothing is deleted until its replacement has held production traffic.

### Diagram

The target state is in `docs/architecture.md` §5 (edge: CloudFront + WAF -> ALB re-encrypting to backends -> API gateway -> services in private subnets, identity service owning PII, the monolith shrinking beside them). Present from that file; it is the source of truth.

### If asked about compliance

- Assumed GDPR + SOC 2 with card data at the PSP (PCI SAQ-A). Taking card data directly jumps scope to SAQ-D and materially changes ADR-0003.
- PII: KMS envelope encryption at rest, TLS everywhere, mTLS between services. Per-record KMS calls rejected on cost at this ARPU (A8 makes that explicit).
- Known ADR-0003 weakness: rotation cadence only, no re-wrap runbook for a leaked data key. If asked, describe re-encrypt-on-read plus a bulk re-wrap job.
