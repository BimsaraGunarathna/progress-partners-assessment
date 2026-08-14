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

    true for dev, where engineers need kubectl from laptops and the blast radius is a
    throwaway cluster. false for prod, where access goes through a bastion-free path
    (SSM port forwarding or a VPN) and the API server is not internet-reachable at all.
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

variable "tags" {
  description = "Tags applied to every resource in the module."
  type        = map(string)
  default     = {}
}
