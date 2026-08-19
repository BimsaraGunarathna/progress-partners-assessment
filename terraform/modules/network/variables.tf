variable "name" {
  description = "Name prefix for all resources, conventionally <project>-<environment>."
  type        = string
}

variable "cidr_block" {
  description = "VPC CIDR. Carved into /22s per tier per AZ, see ADR-0004. Pods are on Cilium's overlay pool, not here."
  type        = string

  validation {
    condition     = tonumber(split("/", var.cidr_block)[1]) <= 16
    error_message = "Use a /16 or larger. Nine /22s fit inside it with room for a fourth AZ, and a subnet cannot be resized after creation."
  }
}

variable "availability_zones" {
  description = "AZs to spread across. Two is the minimum for an ALB; three for production quorum."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) >= 2
    error_message = "At least two AZs are required, because an ALB will not provision in one."
  }
}

variable "single_nat_gateway" {
  description = <<-EOT
    One NAT gateway for the whole VPC (true) or one per AZ (false).

    This is a deliberate cost/availability trade-off, not a default to accept blindly.
    One NAT is ~$32/month plus data processing, and makes egress a single-AZ point of
    failure: if that AZ goes, every private subnet loses outbound. One per AZ removes
    the SPOF and multiplies the bill by the AZ count.

    true for dev/staging, false for prod.
  EOT
  type        = bool
  default     = true
}

variable "enable_interface_endpoints" {
  description = <<-EOT
    Interface VPC endpoints for ECR, KMS, Secrets Manager, STS and CloudWatch Logs.

    Security: traffic to those APIs never leaves the AWS network.
    Cost: ~$7.50/month each per AZ, offset because ECR image pulls stop crossing NAT,
    and image pulls dominate NAT data-processing charges on a Kubernetes cluster.
  EOT
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  description = "VPC flow log retention. Storage is the cost driver; 30 days covers most incident investigations."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Tags applied to every resource in the module."
  type        = map(string)
  default     = {}
}
