terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }

  # One state key per environment, in one bucket. Separate keys mean an apply against
  # dev cannot touch prod's state, and a corrupted dev state is restored without
  # touching anything else.
  #
  # In a real organisation this bucket lives in a separate account per environment, so
  # the IAM boundary is an account boundary rather than a prefix. That is the argument
  # against `terraform workspace` recorded in the README: workspaces put every
  # environment behind one backend and one credential set.
  backend "s3" {
    bucket       = "progress-partners-tfstate"
    key          = "dev/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    use_lockfile = true # S3 conditional write, no DynamoDB table needed since TF 1.10
  }
}

provider "aws" {
  region = "eu-west-1"

  default_tags {
    tags = {
      Project     = "progress-partners-assessment"
      Environment = "dev"
      ManagedBy   = "terraform"
    }
  }
}
