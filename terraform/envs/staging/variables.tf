# See the note in terraform/envs/prod/variables.tf. Same variable, same source: the role
# is created outside this repository and passed in as TF_VAR_deploy_role_arn.
variable "deploy_role_arn" {
  description = "IAM role ARN that CD assumes to deploy. Mapped to the pp:deploy Kubernetes group."
  type        = string
  default     = ""

  validation {
    condition     = var.deploy_role_arn == "" || startswith(var.deploy_role_arn, "arn:aws:iam::")
    error_message = "Must be an IAM role ARN, or empty."
  }
}
