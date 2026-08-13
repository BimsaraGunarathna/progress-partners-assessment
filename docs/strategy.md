# Progress Partners — DevOps Senior Practical Assessment: strategy

**Invited:** 11 Aug 2026 by Ayham Black (Talent Acquisition). **Due:** ~13 Aug (2 days,
extendable on request — ask early if you need it, not on the deadline).
**Assignment:** `you.ashbyhq.com/progress-partners/assignment/84e321fe-…`
Company read: see [`company-research.md`](company-research.md).
Assessment brief as issued: see [`../ASSESSMENT.md`](../ASSESSMENT.md).

**Marks: 120, not 100.** 30 / 20 / 20 / 20 / **30**.

---

## 0. What they're really grading

Their own words: *"clean code, solid structural organization, and a clear understanding of
architectural trade-offs… there is no single correct architecture… be prepared to defend
those choices during your technical review."*

Three consequences, and they should drive every decision you make:

1. **The requirements are deliberately vague.** They're outcome-stated, never
   prescriptive. That vagueness *is* the exam — a junior asks what stack to use, a senior
   picks one and justifies it. Never leave a choice unexplained.
2. **The written artefact is half the grade.** README + ADRs are what a reviewer reads
   first and what the technical review runs off. Working code with a thin README will
   score below decent code with an excellent one.
3. **They named their rubric: cost, security, complexity, scalability.** Use those four
   words literally, as the columns of a trade-off table in your README. Mirroring the
   rubric back is free marks.

**Scope rule for 2 days:** a small, complete, *destroyed-after-evidence* estate that you
can defend line by line beats a sprawling one you half-remember. Anything you cut, write
down as "out of scope, here's what I'd do with more time" — that converts a gap into
evidence of judgement.

---

## 1. Decoding the vague phrasing

| Their phrase | What they're testing | What earns the mark |
|---|---|---|
| "supporting multiple environments" | Do you know why CLI `terraform workspace` is wrong for prod? | `modules/` + `envs/{dev,staging,prod}` with separate state and per-env tfvars. Reject workspaces **in writing**: one backend and one credential set means no IAM boundary between dev and prod state (which holds plaintext secrets); the target environment lives in laptop CLI state, not in the PR diff; and a shared trunk gives you no way to bake a module change in dev before prod gets it. Keep the **HCP Terraform workspaces** distinction in your pocket — those are separate state + RBAC and are fine. |
| "state management strategy suitable for a **team**" | Remote state, locking, blast radius | S3 backend + versioning + SSE-KMS + **state locking**, one state key per env, `prevent_destroy` on the bucket, a documented bootstrap step for the chicken-and-egg. |
| "networked compute architecture" | What separates you from the merely-correct submission — everyone will produce 2 AZs and an ALB | **VPC endpoints (S3/ECR)** — security *and* the NAT data-processing bill, which ECR pulls dominate. **NAT count as a stated decision** (one at ~$32/mo with egress as an AZ SPOF, vs one per AZ). **CIDR sized for VPC-CNI pod IPs** — /24s die fast under EKS; secondary CIDR if needed. Three tiers, with the data tier holding no NAT route. SGs referencing SGs. **No port 22 at all** — SSM Session Manager, not a bastion. Flow logs on, with a retention cost attached. |
| "operational requirements for **modern orchestrators**" | Container-in-Kubernetes literacy | Non-root, multi-stage, small pinned base, exec-form `CMD` so **SIGTERM reaches PID 1**, health endpoint, `.dockerignore`, no secrets in layers — plus manifests with probes, resource requests/limits, `readOnlyRootFilesystem`, graceful shutdown. |
| "security controls and deployment **safeguards**" | Supply chain + release safety | OIDC to AWS (**no static keys anywhere**), IaC scan (tfsec/checkov), image scan gate (Trivy), SBOM, secret scanning — and safeguards: plan-on-PR, prod behind a manual approval environment, immutable digest-pinned deploys, documented rollback. |
| "**actionable** alerts" | Do you understand alert fatigue? | Symptom-based alerts (error rate, latency, saturation) with a threshold you can justify, a `runbook_url` annotation, and a routing destination. Not "CPU > 80%". |
| "architectural **evolution**" (Task 5) | Can you sequence a migration, not just draw a target state? | Strangler-fig phases with an explicit "how we roll back at each step". |

---

## 2. The scope calls I'd make

Be decisive. Each of these needs one line of "why" in the README.

- **Compute: EKS.** The JD names EKS and Task 2 hints at orchestrators. Use
  `terraform-aws-modules/{vpc,eks}` — *using well-maintained modules instead of
  hand-rolling a VPC is itself a senior signal*; say so rather than apologising for it.
  Single NAT gateway, 2 AZs, one small SPOT managed node group.
  **Tripwire:** if the cluster isn't up and serving by end of Day 1 morning, drop to
  **ECS Fargate** and write the pivot into the README as a cost/complexity trade-off.
  A pivot you explain scores; a half-built EKS does not.
- **Only actually apply `dev`.** `staging`/`prod` are real code with smaller/larger
  sizing, validated by `terraform plan`. **Say this explicitly in the README** — an
  honest "dev applied, prod plan-validated, here's the diff" reads as cost discipline.
  Pretending you ran three environments is the kind of thing that unravels in review.
- **CI/CD: GitHub Actions.** Cheapest to demo, and OIDC → AWS is the strongest
  security story available in a 2-day window.
- **Observability: `kube-prometheus-stack` (Helm) + Fluent Bit → CloudWatch Logs.**
  Hits the three tools the JD names (CloudWatch, Prometheus, Grafana) in one move.
- **Cost: teardown is part of the deliverable.** Screenshot everything, then
  `terraform destroy`. Add an "estimated monthly cost" table to the README —
  for a business with millions of low-ARPU users, that table is the single most
  on-brand thing in your submission. Total spend should be under ~$10.
- **Secrets:** AWS Secrets Manager (or SSM Parameter Store — justify the choice on cost)
  pulled at runtime. Never in tfvars, never in the image, never in Actions except OIDC.

---

## 3. Repo structure

One repo, one README as the front door. Structure is explicitly graded.

```
.
├── README.md              # start here: what, how to run, trade-offs, cost, what I'd do next
├── docs/
│   ├── architecture.md    # diagram (mermaid — renders in the browser, no image hosting)
│   ├── adr/000?-*.md      # Task 5 lives here
│   └── runbooks/          # one per alert; alerts link to these
├── terraform/
│   ├── bootstrap/         # state bucket + lock; documented as run-once
│   ├── modules/{network,cluster,app,observability}/
│   └── envs/{dev,staging,prod}/
├── app/                   # provided sample app + Dockerfile + .dockerignore
├── k8s/ or charts/        # manifests or Helm chart
├── .github/workflows/     # ci.yml, cd.yml, terraform.yml
└── evidence/              # screenshots: apply output, running app, Grafana, alert firing
```

`evidence/` is not padding. You will destroy the infra; screenshots are the only proof it
ran, and they make the review concrete.

---

## 4. Two-day plan

**Day 0 (tonight, 1h):** open the Ashby assignment, read the *full* PDF — the version you
pasted is truncated in Task 5 and there may be sub-questions and a submission format you
haven't seen. Get the sample app. Confirm submission mechanism (repo link? zip?).
Scaffold the repo and write the README skeleton with empty headings now.

**Day 1**
- Morning: bootstrap state → VPC → EKS. This is the risk block; hit the tripwire if it slips.
- Midday: Dockerfile + manifests, deployed by hand first. Prove it serves traffic.
- Afternoon: GitHub Actions — OIDC, build, scan, push, deploy to dev; plan-on-PR for TF.
- Evening: capture evidence for tasks 1–3 while it's fresh.

**Day 2**
- Morning: observability — Prometheus + Grafana, Fluent Bit, 3–4 alert rules with runbooks.
  Screenshot a dashboard and an alert actually firing (force it — scale to zero).
- Midday: `terraform destroy`, then write the README trade-off tables and cost estimate.
- Afternoon: **Task 5 ADRs** — protect this block, don't let infra eat it.
- Last hour: read your own repo as a stranger. Fix the README, fix naming, remove dead
  files, check nothing secret is committed (`git log -p | grep -i` for keys, account IDs).

Two blocks are load-bearing and both are writing: the README and Task 5.

---

## 5. Task 5 — 30 marks, no cloud bill, highest ROI

Most candidates will spend 90% of their time on Terraform and dash this off. It's worth
the same as Task 1. **Budget four real hours.**

**State your assumptions first** — that's the senior marker. "I assume GDPR plus SOC 2,
and card data handled by a PSP so we stay in PCI SAQ-A scope. Here's what changes if we
take card data directly." Given their actual business (Stripe/PayPal/Solidgate, EU users),
that framing will land.

**Do the arithmetic on 10,000 rps.** Almost nobody does, and it's the fastest way to look
like you've operated at scale: requests → pods at N rps each → node count → connection
pool limits vs database max connections → cache hit ratio needed → what the peak-to-mean
ratio does to autoscaling headroom. Even rough numbers with stated assumptions beat prose.

Suggested ADR set — 5 or 6, one page each, **each with a "Rejected alternatives" section
that gives a real reason for rejection** (that section is where the marks are):

1. **Strangler-fig migration**, not big-bang. Phases, and the rollback at each phase.
2. **Service communication at 10k rps** — sync (REST/gRPC) vs async event backbone
   (SQS/SNS/Kafka). Where each is used and why.
3. **PII encryption** — KMS envelope encryption at rest, field-level encryption or
   tokenisation for the worst fields, TLS everywhere, mTLS between services, key rotation
   and who can decrypt. Tie it to *at rest and in transit* explicitly; they asked.
4. **Least-privilege networking** — private subnets, security groups as identity,
   Kubernetes NetworkPolicies, IRSA/pod identity instead of node roles, VPC endpoints so
   traffic never touches the internet, no wildcard IAM. Note the operational cost:
   least privilege is a debugging tax, and say how you'd pay it.
5. **Data ownership** — database per service, CDC out of the monolith DB, and how you
   handle the transactions the monolith used to get for free.
6. **Observability at scale** — SLOs and burn-rate alerts, sampling, and the cardinality
   bill. Ties back to Task 4 and to their cost sensitivity.

Add one **mermaid** diagram in `docs/architecture.md` — it renders on GitHub, needs no
image hosting, and lives in version control.

---

## 6. Losing moves

Any one of these can undo the rest of the submission:

- AWS keys, account IDs, or a `.tfstate` committed. Check before you push.
- `0.0.0.0/0` on SSH, or an overly broad `iam:*` policy.
- `:latest` image tags, or containers running as root.
- A pipeline that builds but never gates on anything.
- Alerts with no thresholds, no routing, and no runbook.
- ADRs that are walls of prose with no rejected alternatives and no numbers.
- A README that documents *what* the code does instead of *why* you chose it.
- Anything you can't explain line by line. If a tool or an LLM produced a block you don't
  fully understand, either understand it or delete it — the review is specifically
  designed to find that seam.

---

## 7. Review prep — the questions they will ask

Have a one-paragraph answer ready for each. Write them down as you build, while the
reasoning is fresh; that's your review prep done for free.

1. Why directory-per-environment and not workspaces or Terragrunt?
2. How do two engineers apply at the same time without corrupting state? What if a lock
   is left behind after a crashed apply?
3. Why EKS and not ECS/Fargate/Lambda — and what would you have chosen at 10x the cost
   sensitivity? *(Their business makes this a live question. Have a real answer.)*
4. Walk me through what happens between `git push` and traffic hitting the new version.
   Where can it stop? How do you roll back?
5. Why is your container non-root, and what actually breaks if it isn't?
6. Which of your alerts would wake someone at 3am, and why do the others not?
7. What does this cost per month, and where would you cut it first?
8. What's the weakest part of this submission?
   *(Answer honestly and specifically. "I applied dev only, and prod is plan-validated
   rather than proven — with more time I'd stand up staging end to end." Candour here
   reads as seniority; a claim that it's all perfect does the opposite.)*

---

## 8. Open items — resolve tonight

- [ ] The Task 5 scenario text you have is **truncated** after "least privilege." Read the
      full PDF for the sub-questions and any required deliverable format.
- [ ] Locate the **provided sample application** — Task 2 depends on it entirely.
- [ ] Confirm submission format and whether a private GitHub repo link is acceptable.
- [ ] Confirm whether they expect real deployed infrastructure or code-plus-evidence.
      If it's ambiguous, do code-plus-evidence and say so.
- [ ] If Day 1 slips, email Ayham on Day 1 evening, not Day 2 night. He offered an
      extension unprompted — using it early reads as planning, late reads as slipping.
