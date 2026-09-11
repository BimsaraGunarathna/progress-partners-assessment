# Development environment.
#
# Per-environment configuration lives in this file as literals rather than in a tfvars
# file. Two reasons: the difference between environments is then visible as a plain
# `diff terraform/envs/dev/main.tf terraform/envs/prod/main.tf`, and there is no
# untracked file that has to exist before the code will run.
#
# What makes dev cheap: one NAT gateway, two AZs, Spot nodes, short log retention.
# What is NOT relaxed: encryption, the data tier's lack of an internet route, flow logs,
# and the absence of port 22. Security controls that are optional in dev are controls
# nobody has actually tested before prod depends on them.

locals {
  name = "pp-dev"
}

module "network" {
  source = "../../modules/network"

  name               = local.name
  cidr_block         = "10.10.0.0/16"
  availability_zones = ["eu-west-1a", "eu-west-1b"]

  single_nat_gateway         = true # ~$32/month, and an AZ-level SPOF for egress. Fine here.
  enable_interface_endpoints = true
  flow_log_retention_days    = 7
}

module "cluster" {
  source = "../../modules/cluster"

  name               = local.name
  kubernetes_version = "1.31"
  subnet_ids         = module.network.private_subnet_ids

  # Private, as in every other environment. The tempting choice here is a public endpoint
  # locked to an office CIDR, so engineers get kubectl from a laptop, and the IaC scan
  # flags it CRITICAL (AWS-0040, AWS-0041), correctly. Least privilege that is relaxed in
  # dev is least privilege nobody has actually tested, and an office CIDR is still a
  # public route to a Kubernetes API server.
  #
  # Access is `aws ssm start-session` port forwarding instead, the same path prod uses,
  # exercised daily rather than discovered during an incident. The module still exposes
  # endpoint_public_access with a validation rejecting 0.0.0.0/0, because a team with a
  # genuine need should have a guarded way to make that choice explicitly.
  endpoint_public_access = false

  node_instance_types = ["t4g.medium"]
  node_capacity_type  = "SPOT"
  node_group_size = {
    min     = 1
    max     = 3
    desired = 2
  }

  log_retention_days = 7

  # Empty, and this is the one place in the whole configuration where the local emulator
  # shows through: it does not implement the EKS addon API, so declaring addons here
  # makes `make all` fail. In a real account this matches staging and prod exactly.
  #
  # Called out rather than hidden because the README claims the Terraform contains no
  # emulator-specific code, and this is the exception to that claim.
  addon_versions = {}

  # The other emulator exception, for the same reason: floci provisions a cluster with
  # an empty identity block, so there is no OIDC issuer to register with IAM. Staging
  # and prod set true and get the pod identity roles in modules/cluster/irsa.tf.
  enable_irsa = false
}

output "cluster_name" {
  value = module.cluster.cluster_name
}

output "cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "nat_gateway_count" {
  value = module.network.nat_gateway_count
}
