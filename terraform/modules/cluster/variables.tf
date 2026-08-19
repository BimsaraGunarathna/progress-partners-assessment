variable "name" {
  description = "Cluster name, conventionally <project>-<environment>."
  type        = string
}

variable "kubernetes_version" {
  description = "EKS control plane version. Pinned, never floating, because an unpinned control plane upgrades itself on AWS's schedule, not ours."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets for the control plane ENIs and the nodes."
  type        = list(string)
}

variable "endpoint_public_access" {
  description = <<-EOT
    Expose the Kubernetes API to the internet.

    false in every environment this repository defines, dev included. Access is
    `aws ssm start-session` port forwarding to the private endpoint, so the path
    production depends on is the path engineers use daily rather than one first
    exercised during an incident. envs/dev/main.tf argues that case at the call site.

    The flag exists so a team with a genuine need can make that choice explicitly and
    have it show up in a diff. Setting it true also requires public_access_cidrs, which
    rejects 0.0.0.0/0.
  EOT
  type        = bool
  default     = false
}

variable "public_access_cidrs" {
  description = "When endpoint_public_access is true, restrict it to these CIDRs. 0.0.0.0/0 here is an audit finding waiting to happen."
  type        = list(string)
  default     = []

  validation {
    condition     = !contains(var.public_access_cidrs, "0.0.0.0/0")
    error_message = "0.0.0.0/0 is not permitted on the Kubernetes API endpoint. Narrow it to an office or VPN range, or set endpoint_public_access = false."
  }

  # Without this the guard above is bypassable by omission. An empty list is not a closed
  # endpoint: EKS treats an absent public_access_cidrs as 0.0.0.0/0, so a public endpoint
  # with no CIDRs is the exact configuration the check above exists to reject, reached by
  # not writing the offending value down.
  validation {
    condition     = !var.endpoint_public_access || length(var.public_access_cidrs) > 0
    error_message = "endpoint_public_access = true requires a non-empty public_access_cidrs. EKS defaults an empty list to 0.0.0.0/0."
  }
}

variable "node_instance_types" {
  description = "Instance types for the managed node group. A list, not a string, so Spot capacity can draw from several pools."
  type        = list(string)
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT. Spot is the single largest lever on cluster cost; it is appropriate for stateless workloads that tolerate a 2-minute interruption notice."
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.node_capacity_type)
    error_message = "node_capacity_type must be ON_DEMAND or SPOT."
  }
}

variable "node_group_size" {
  description = "Managed node group scaling. desired sits between min and max; the cluster autoscaler moves it at runtime."
  type = object({
    min     = number
    max     = number
    desired = number
  })
}

variable "log_types" {
  description = "Control plane logs shipped to CloudWatch. The audit log is the one that matters for compliance; it is also the expensive one."
  type        = list(string)
  default     = ["api", "audit", "authenticator"]
}

variable "log_retention_days" {
  description = "Retention for control plane logs."
  type        = number
  default     = 30
}

variable "addon_versions" {
  description = <<-EOT
    EKS managed addons, as addon name => version. Pinned rather than defaulted to
    "latest available": an addon that upgrades itself on the next apply turns an
    unrelated change into a CNI upgrade, and the CNI is the component whose failure
    takes every pod on the node with it.

    Empty by default so the local emulator, which does not implement the addon API,
    can provision a cluster. Every real environment sets it.
  EOT
  type        = map(string)
  default     = {}
}

variable "access_entries" {
  description = <<-EOT
    IAM principals allowed to authenticate to the cluster, as principal ARN =>
    Kubernetes groups. The groups are meaningless on their own: authorisation comes
    from the Role/RoleBinding that names them, in k8s/base/rbac.yaml. That is the
    point, with no AmazonEKSClusterAdminPolicy association, so the pipeline's permissions
    are reviewable as Kubernetes RBAC in this repository rather than as an AWS managed
    policy nobody reads.

    Empty by default for the same reason as addon_versions: the local emulator does not
    implement the access entry API.
  EOT
  type        = map(list(string))
  default     = {}
}

variable "enable_irsa" {
  description = <<-EOT
    Register the cluster's OIDC issuer with IAM and create the per-service roles in
    irsa.tf. False by default for the same reason addon_versions is empty: the local
    emulator provisions a cluster with an empty identity block, so there is no issuer
    to register. Every real environment sets it true.
  EOT
  type        = bool
  default     = false
}

variable "log_shipping_group" {
  description = "CloudWatch log group Fluent Bit ships to, e.g. /pp/prod/containers. Scopes the IRSA shipping role in irsa.tf; required when enable_irsa is true."
  type        = string
  default     = ""

  validation {
    condition     = !var.enable_irsa || var.log_shipping_group != ""
    error_message = "enable_irsa needs log_shipping_group, or the shipping role has nothing to scope its permissions to."
  }
}

variable "tags" {
  description = "Tags applied to every resource in the module."
  type        = map(string)
  default     = {}
}
