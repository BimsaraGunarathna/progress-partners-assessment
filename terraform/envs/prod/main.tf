# Production.
#
# Applied by CI only, behind a protected GitHub environment requiring manual approval —
# see .github/workflows/terraform.yml. No engineer applies prod from a laptop.
#
# What changes from staging, and why each one costs money on purpose:
#   - 3 AZs, not 2            quorum, and survives losing an AZ with capacity to spare
#   - NAT per AZ              removes the single-AZ egress SPOF, at ~3x the NAT bill
#   - ON_DEMAND nodes         Spot interruption during a campaign spike is the worst
#                             possible time to lose capacity; Spot returns in a second
#                             node group for batch work, not for the serving path
#   - private API endpoint    the cluster API is not reachable from the internet
#   - 90-day retention        incident forensics and the SOC 2 evidence window

locals {
  name = "pp-prod"
}

module "network" {
  source = "../../modules/network"

  name               = local.name
  cidr_block         = "10.30.0.0/16"
  availability_zones = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]

  single_nat_gateway         = false
  enable_interface_endpoints = true
  flow_log_retention_days    = 90
}

module "ecr" {
  source = "../../modules/ecr"

  name               = "pp/checkout-api"
  tagged_image_count = 50 # deeper rollback history than the lower environments
}

module "cluster" {
  source = "../../modules/cluster"

  name               = local.name
  kubernetes_version = "1.31"
  subnet_ids         = module.network.private_subnet_ids

  endpoint_public_access = false

  node_instance_types = ["m7g.large", "m7g.xlarge"]
  node_capacity_type  = "ON_DEMAND"
  node_group_size = {
    min     = 3 # one per AZ, so an AZ loss never takes the last node of a zone
    max     = 12
    desired = 3
  }

  log_types          = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  log_retention_days = 90

  # Authenticate the deploy role, and nothing more — its permissions come from the
  # namespace-scoped Role in k8s/base/rbac.yaml, not from an EKS access policy.
  access_entries = var.deploy_role_arn == "" ? {} : {
    (var.deploy_role_arn) = ["pp:deploy"]
  }

  # No vpc-cni. ADR-0004 runs Cilium in overlay mode as the CNI, and a managed vpc-cni
  # addon would reinstall aws-node underneath it. Cilium itself is a platform component
  # installed outside this repository — see the known weaknesses in README.md.
  addon_versions = {
    "coredns"    = "v1.11.4-eksbuild.2"
    "kube-proxy" = "v1.31.3-eksbuild.2"
  }
}

output "cluster_name" {
  value = module.cluster.cluster_name
}

output "cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "ecr_repository_url" {
  value = module.ecr.repository_url
}

output "nat_gateway_count" {
  value = module.network.nat_gateway_count
}
