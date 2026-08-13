# Container registry for the application image.
#
# Three controls here map directly to the pipeline in .github/workflows/:
#   - immutable tags, so a deployed tag cannot be rewritten under a running cluster
#   - scan on push, so a vulnerable image is flagged even if it bypassed the CI gate
#   - a lifecycle policy, because untagged layers accumulate forever and are billed

variable "name" {
  description = "Repository name."
  type        = string
}

variable "untagged_expiry_days" {
  description = "How long untagged images survive. These are almost always overwritten build artefacts."
  type        = number
  default     = 7
}

variable "tagged_image_count" {
  description = "How many tagged images to retain. Deep enough to roll back several releases, shallow enough not to store a year of them."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Tags applied to every resource in the module."
  type        = map(string)
  default     = {}
}

resource "aws_ecr_repository" "this" {
  name = var.name

  # The deploy in cd.yml pins by digest, so this is defence in depth rather than the
  # primary control — but it turns "someone repushed :v1.2.3" from a silent supply-chain
  # substitution into a failed push.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
  }

  tags = merge(var.tags, { Name = var.name, Module = "ecr" })
}

resource "aws_ecr_lifecycle_policy" "this" {
  repository = aws_ecr_repository.this.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = var.untagged_expiry_days
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Retain a bounded history of tagged images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = var.tagged_image_count
        }
        action = { type = "expire" }
      },
    ]
  })
}

output "repository_url" {
  description = "Registry URL, consumed by the CI pipeline."
  value       = aws_ecr_repository.this.repository_url
}

output "repository_arn" {
  description = "Repository ARN, for scoping the CI push policy to this repository only."
  value       = aws_ecr_repository.this.arn
}
