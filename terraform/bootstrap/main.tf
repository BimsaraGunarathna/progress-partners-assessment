# Terraform state backend. Run this once, before anything else.
#
# The chicken-and-egg: the S3 bucket that holds remote state cannot itself live in
# remote state. This root module therefore uses LOCAL state, and that local state file
# is committed to nothing (see .gitignore). Losing it is recoverable (every resource
# here is importable and none of them hold data), which is exactly why it is acceptable
# for this one module and nothing else.
#
# Locking uses S3 conditional writes (use_lockfile), native since Terraform 1.10. No
# DynamoDB table: the table was always a workaround for S3 lacking compare-and-swap, and
# it cost a second resource, a second IAM policy and a second thing to get wrong.

terraform {
  required_version = ">= 1.10" # use_lockfile
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" {}

variable "state_bucket_name" {
  description = "Globally unique bucket name for Terraform state."
  type        = string
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    Project   = "progress-partners-assessment"
    ManagedBy = "terraform"
    Module    = "bootstrap"
  }
}

# State files contain every value Terraform has seen, including ones marked sensitive.
# Treat this bucket as holding secrets, because it does.
resource "aws_kms_key" "state" {
  description             = "Encrypts Terraform state"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  # Guarded for the same reason the bucket is. Scheduling this key for deletion makes
  # every state object in the bucket unreadable, so the versioning below stops being
  # disaster recovery and the protected bucket is left holding ciphertext nobody can open.
  lifecycle {
    prevent_destroy = true
  }

  tags = var.tags
}

resource "aws_kms_alias" "state" {
  name          = "alias/${var.state_bucket_name}"
  target_key_id = aws_kms_key.state.key_id
}

resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name

  # The whole estate is recoverable from code. State is not. Deleting this bucket
  # orphans every resource in every environment and turns a rebuild into a manual
  # import of hundreds of resources.
  lifecycle {
    prevent_destroy = true
  }

  tags = var.tags
}

# Versioning is the actual disaster recovery for state. A corrupted or truncated state
# file is restored by rolling back an object version.
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.state.arn
    }
    # One GenerateDataKey per bucket rather than per object, the same envelope-encryption
    # reasoning as ADR-0003, applied to S3's own implementation.
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Old state versions are kept long enough to recover from a bad apply, then expired.
# Without this, every apply's predecessor is retained and billed indefinitely.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

output "state_bucket" {
  description = "Bucket name to reference in each environment's backend block."
  value       = aws_s3_bucket.state.id
}

output "state_kms_key_arn" {
  description = "KMS key encrypting state."
  value       = aws_kms_key.state.arn
}

# The container registry, here rather than per environment. That placement is the
# decision, not an accident of where the file grew.
#
# cd.yml builds an image once and promotes that exact digest from staging to production.
# That only works if every environment pulls from the same registry: a per-environment
# repository would force a rebuild or a cross-account copy at each promotion, and the
# artefact that reached production would no longer be the artefact that was scanned and
# signed. One repository is what makes "build once" true.
#
# It also fixes a real bug. This module used to be called from all three environment
# roots with the same `name`, in one account and one region. The dev apply won. Staging
# and prod failed with RepositoryAlreadyExists, and had they run against separate state
# in the same account, three states would each have believed they owned one repository,
# where a `terraform destroy` in dev deletes the registry production pulls from.
#
# Shared, long-lived, and deliberately not owned by any environment: the same argument
# that already put the state bucket in this module.
module "ecr" {
  source = "../modules/ecr"

  name                 = "pp/checkout-api"
  untagged_expiry_days = 3
  tagged_image_count   = 15

  tags = var.tags
}

output "ecr_repository_url" {
  description = "Registry every environment pulls from. Images are promoted by digest, not rebuilt."
  value       = module.ecr.repository_url
}
