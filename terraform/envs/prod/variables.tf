# The role CD assumes to deploy into this cluster. It is created outside this repository,
# along with the GitHub OIDC provider that lets CI assume it — the same category as the
# state bucket, which terraform/bootstrap creates once and then never touches again.
#
# Supplied as TF_VAR_deploy_role_arn from the environment's secret in
# .github/workflows/terraform.yml. Defaulted to empty rather than made required so that a
# plan still runs without it; the consequence is visible in the plan, which shows one
# fewer access entry, rather than hidden.
variable "deploy_role_arn" {
  description = "IAM role ARN that CD assumes to deploy. Mapped to the pp:deploy Kubernetes group."
  type        = string
  default     = ""

  validation {
    condition     = var.deploy_role_arn == "" || startswith(var.deploy_role_arn, "arn:aws:iam::")
    error_message = "Must be an IAM role ARN, or empty."
  }
}
