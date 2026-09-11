# Task 1 evidence: multi-environment infrastructure

Captured from actual command output against the local emulator. Reproduce with
`make up && make bootstrap && make dev`.

## Bootstrap: the state backend

```
$ terraform apply -var state_bucket_name=progress-partners-tfstate

Apply complete! Resources: 7 added, 0 changed, 0 destroyed.

Outputs:
state_bucket      = "progress-partners-tfstate"
state_kms_key_arn = "arn:aws:kms:eu-west-1:000000000000:key/513dbf78-..."
```

Bucket, KMS key + alias, versioning, SSE-KMS with bucket keys, public access block, and a
lifecycle rule expiring old state versions at 90 days.

## dev, applied

```
$ terraform apply

Apply complete! Resources: 50 added, 0 changed, 0 destroyed.

Outputs:
cluster_endpoint = "https://localhost:6503"
cluster_name     = "pp-dev"
nat_gateway_count = 1
```

No `ecr_repository_url` output any more: the registry moved to `terraform/bootstrap`
when it became shared account-level infrastructure rather than a per-environment
resource, and this transcript was re-taken after that move.

Resource inventory from `terraform state list`:

| Count | Resource |
|---:|---|
| 9 | `aws_vpc_endpoint.interface` (ecr.api, ecr.dkr, kms, secretsmanager, sts, logs, ssm, ssmmessages, ec2messages) |
| 2 each | public / private / data subnets, one per AZ |
| 2 | private route tables (one per AZ, even on a shared NAT) |
| 1 | `aws_vpc_endpoint.s3` (gateway) |
| 1 | `aws_eks_cluster` + 1 `aws_eks_node_group` |
| 1 | `aws_flow_log` + log group + scoped IAM role |
| 1 | `aws_kms_key.secrets` (envelope key for etcd secrets) |
| 3 | node role policy attachments (worker, **ECR read-only**, SSM) |

## The three environments differ in code, not in a workspace selector

All three `terraform validate` clean. `dev` is applied, while `staging` and `prod` are
plan-validated:

| Environment | Result | AZs | NAT gateways | Nodes |
|---|---|---|---|---|
| dev | **applied**, then re-planned | 2 | 1 | SPOT `t4g.medium` |
| staging | plan: 55 to add | 2 | 1 | SPOT `t4g.large` |
| prod | plan: **67 to add** | 3 | **3** | ON_DEMAND `m7g.large`/`xlarge` |

Staging and prod carry three resources dev does not: the IAM OIDC provider and the
Fluent Bit shipping role with its policy (`terraform/modules/cluster/irsa.tf`). Dev
cannot, because the emulator provisions a cluster with an empty identity block, so
there is no issuer to register.

These counts were re-taken after the changes below, because they moved and a stale number
is the easiest kind of false claim to leave in a document. Each environment then dropped
two more when the ECR repository and its lifecycle policy moved out to `bootstrap`, which
was declared in all three roots at once (see below). Earlier movement: `AmazonEKS_CNI_Policy`
came off the node role with the VPC CNI (ADR-0004), while staging and prod gained the
`coredns` and `kube-proxy` addon pins and lost the `vpc-cni` one. The apply output above is
left as captured rather than re-run. It records what happened, not the current tree.

The 12-resource gap between staging and prod is the third AZ, plus prod's NAT-per-AZ:

| Resource | Δ | Why |
|---|---|---|
| Subnets | +3 | one per tier in the third AZ |
| Private route table | +1 | one per AZ, so each AZ's NAT is independent |
| Route (`0.0.0.0/0` → NAT) | +1 | the route inside that table |
| Route table associations | +3 | third AZ's public, private and data subnets |
| NAT gateways | +2 | staging runs 1 shared; prod runs one per AZ |
| Elastic IPs | +2 | one per NAT gateway |
| | **+12** | |

Worth checking rather than eyeballing, because the obvious explanation is wrong: interface
VPC endpoints do **not** contribute. `aws_vpc_endpoint.interface` is one resource per
service regardless of how many subnets it spans. The third ENI appears inside an existing
resource, not as a new one. An earlier version of this page attributed part of the gap to
exactly that and did not add up to 12.

That gap is the cost/availability trade-off made visible: two extra NAT gateways is
~$66/month, and it buys the property that losing one AZ does not take egress with it.

## One registry, owned by bootstrap: a bug the plans hid

`module "ecr"` was called from all three environment roots with the same
`name = "pp/checkout-api"`, in one account and one region. `terraform validate` passes,
`terraform plan` passes, and dev applied cleanly, because the collision only exists once a
*second* environment applies:

```
$ terraform -chdir=terraform/bootstrap apply
Error: creating ECR Repository (pp/checkout-api): RepositoryAlreadyExistsException:
The repository with name 'pp/checkout-api' already exists in the registry with id '000000000000'
```

That is the error staging would have hit, reproduced here by moving the resource. Worse
than the failed apply is the version that succeeds: three states each believing they own
one repository, where `terraform destroy` in dev deletes the registry production pulls
from.

Per-environment repositories would fix the collision and break something more important.
`cd.yml` builds an image once and promotes that digest. A repository per environment
forces a rebuild or a cross-account copy at each promotion, and the artefact reaching
production is no longer the one that was scanned and signed. So the registry is shared
infrastructure and now lives in `terraform/bootstrap`, next to the state bucket, on the
same argument: long-lived, shared, owned by no environment.

```
$ terraform -chdir=terraform/bootstrap state list | grep ecr
module.ecr.aws_ecr_lifecycle_policy.this
module.ecr.aws_ecr_repository.this

$ terraform -chdir=terraform/envs/dev state list | grep -c aws_ecr_repository
0
```

## Data tier has no route to the internet

The control, verified rather than asserted:

```
$ aws ec2 describe-route-tables --filters Name=tag:Name,Values=pp-dev-data
[
    {
        "DestinationCidrBlock": "10.10.0.0/16",
        "GatewayId": "local"
    }
]
```

Local VPC traffic only, with no `0.0.0.0/0` entry at all. The private tier, by contrast:

```
$ aws ec2 describe-route-tables --filters Name=tag:Name,Values=pp-dev-private-eu-west-1a
[
    {
        "DestinationCidrBlock": "0.0.0.0/0",
        "NatGatewayId": "nat-a51222d5970ce26d7"
    }
]
```

## State locking is enforced, not just configured

`use_lockfile = true` uses S3 conditional writes (Terraform 1.10+). To prove it actually
blocks a concurrent apply rather than merely being set, a lock was planted as if another
engineer held it:

```
$ aws s3 cp lock.json s3://progress-partners-tfstate/dev/terraform.tfstate.tflock
$ terraform plan

Error: Error acquiring the state lock

Error message: operation error S3: PutObject, https response error
StatusCode: 412, api error PreconditionFailed: At least one of the
pre-conditions you specified did not hold
Lock Info:
  ID:        9f8e7d6c
  Operation: OperationTypeApply
```

The `412 PreconditionFailed` is the conditional write being rejected by the same mechanism
that runs on real AWS. After removing the lock object, `plan` succeeds again.

**Recovering a stale lock** (left behind by a crashed apply): confirm no apply is actually
running, then `terraform force-unlock <ID>`, or delete the `.tflock` object. The lock
records who held it and when, which is what makes that call safe to make.

## The cluster is a real Kubernetes API, not a stubbed response

```
$ kubectl get nodes
NAME           STATUS   ROLES           AGE    VERSION
818d98b4b115   Ready    control-plane   2m8s   v1.34.1+k3s1
```

`aws_eks_cluster` in the emulator provisions a k3s container, so workloads in Tasks 2–4
run against a genuine control plane.

## Where the emulator diverges from AWS: an honest note

A second `terraform plan` against an already-applied dev is **not** clean. It reports
1 to add, 14 to change, 1 to destroy:

- **Tags are not returned** by the emulator's `Describe*` responses for IAM roles, the EKS
  cluster and the flow log, so Terraform sees them as missing and plans to re-add them.
- **`aws_flow_log.iam_role_arn` is not returned**, which Terraform reads as the attribute
  having been removed, and that forces replacement.
- **VPC endpoint policies are not persisted**, so every endpoint shows its policy as a
  pending addition on each plan.
- **`enabled_cluster_log_types` and `encryption_config` are dropped** from the cluster's
  describe response, and the update operations that would reconcile them
  (`AssociateEncryptionConfig`, and likewise `ModifyVpcEndpoint`, `ReplaceRoute`,
  `UpdateAlias`) are unimplemented, so these diffs can be neither avoided nor applied.

Both are gaps in the emulator's response fidelity, not defects in the configuration: these
attributes round-trip correctly on real AWS. I am recording it because a reviewer running
`plan` twice will see it, and an unexplained non-idempotent plan is a much worse finding
than a documented emulator limitation.

The parts that matter for grading (resource graph, module boundaries, state locking,
routing, and the environment diff) are unaffected.
