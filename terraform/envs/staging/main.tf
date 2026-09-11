# Staging.
#
# Staging exists to catch what dev cannot: anything that only appears when the API
# server is private and access has to go through SSM. It is therefore shaped like
# production and sized like dev. The config that differs from prod is the config that
# costs money, not the config that changes behaviour.
#
# It is the last place a module change is exercised before prod, which is the argument
# for directory-per-environment: a module edit lands in dev, then staging, then prod, as
# three reviewable commits. Under `terraform workspace` all three share one trunk.

locals {
  name = "pp-staging"
}

module "network" {
  source = "../../modules/network"

  name               = local.name
  cidr_block         = "10.20.0.0/16"
  availability_zones = ["eu-west-1a", "eu-west-1b"]

  single_nat_gateway         = true # the one cost concession that changes availability
  enable_interface_endpoints = true
  flow_log_retention_days    = 30
}

module "cluster" {
  source = "../../modules/cluster"

  name               = local.name
  kubernetes_version = "1.31"
  subnet_ids         = module.network.private_subnet_ids

  # Private, as in prod. If a workflow only works against a public API endpoint, it
  # breaks here rather than during a production incident.
  endpoint_public_access = false

  node_instance_types = ["t4g.large"]
  node_capacity_type  = "SPOT"
  node_group_size = {
    min     = 2
    max     = 4
    desired = 2
  }

  log_retention_days = 30

  access_entries = var.deploy_role_arn == "" ? {} : {
    (var.deploy_role_arn) = ["pp:deploy"]
  }

  # Pinned to the same versions prod runs. Staging exists to catch an addon upgrade
  # before prod does, which only works if the two are on the same versions to begin with.
  # No vpc-cni, because Cilium is the CNI. See the note in terraform/envs/prod/main.tf.
  addon_versions = {
    "coredns"    = "v1.11.4-eksbuild.2"
    "kube-proxy" = "v1.31.3-eksbuild.2"
  }

  # Pod identity (ADR-0004): register the OIDC issuer with IAM and create the Fluent Bit
  # shipping role, scoped to this environment's container log group. Off in dev only
  # because the emulator has no issuer to register.
  enable_irsa        = true
  log_shipping_group = "/pp/staging/containers"
}

output "cluster_name" {
  value = module.cluster.cluster_name
}

output "cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "fluent_bit_role_arn" {
  value = module.cluster.fluent_bit_role_arn
}

