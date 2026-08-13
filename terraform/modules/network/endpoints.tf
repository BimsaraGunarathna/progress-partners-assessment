# VPC endpoints. Two reasons, and the second one pays for the first:
#
#   1. Security — traffic to S3, ECR, KMS, Secrets Manager and CloudWatch never leaves
#      the AWS network, which is what lets the private tier have a near-empty egress
#      allow-list (ADR-0004).
#   2. Cost — ECR image pulls are the largest source of NAT data-processing charges on a
#      Kubernetes cluster. A gateway endpoint for S3 is free and removes most of it,
#      because ECR layers are stored in S3.

# Gateway endpoint: free, no ENI, attaches to route tables rather than subnets.
#
# The policy is the part that is easy to leave off and expensive to leave off. An
# endpoint with no policy allows every S3 action against every bucket in every AWS
# account — so the data tier, which has deliberately no route to the internet, still has
# a fully working path to `PutObject` into an attacker's bucket. Closing the internet
# route and then attaching an unrestricted S3 endpoint to the same route table reopens
# the exfiltration path the subnet design exists to close (ADR-0004 layer 1).
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"

  route_table_ids = concat(
    aws_route_table.private[*].id,
    [aws_route_table.data.id],
  )

  policy = data.aws_iam_policy_document.s3_endpoint.json

  tags = merge(local.tags, { Name = "${var.name}-s3" })
}

data "aws_iam_policy_document" "s3_endpoint" {
  # Buckets owned by this account, and nothing else.
  statement {
    effect    = "Allow"
    actions   = ["s3:*"]
    resources = ["*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # ECR stores image layers in AWS-owned S3 buckets, so an account-scoped policy alone
  # breaks every image pull in the cluster — with a failure that looks like a registry
  # problem rather than a policy one. Read-only, and only those buckets.
  statement {
    effect  = "Allow"
    actions = ["s3:GetObject"]
    resources = [
      "arn:aws:s3:::prod-${data.aws_region.current.region}-starport-layer-bucket/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}

data "aws_caller_identity" "current" {}

# Interface endpoints: one ENI per subnet, ~$7.50/month each per AZ plus data charges.
locals {
  interface_endpoints = var.enable_interface_endpoints ? toset([
    "ecr.api",        # ECR control plane
    "ecr.dkr",        # image pulls
    "kms",            # ADR-0003 envelope encryption
    "secretsmanager", # runtime secrets, never baked into images
    "sts",            # pod identity / role assumption
    "logs",           # container logs without crossing NAT
    "ssm",            # node access without port 22
    "ssmmessages",    # ditto — SSM needs all three
    "ec2messages",
  ]) : toset([])
}

resource "aws_security_group" "endpoints" {
  name        = "${var.name}-vpc-endpoints"
  description = "Ingress to interface VPC endpoints from inside the VPC only"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.name}-vpc-endpoints" })
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_https" {
  security_group_id = aws_security_group.endpoints.id
  description       = "HTTPS from within the VPC"

  # A CIDR rule is correct here rather than a source-SG reference: the callers are every
  # workload in the VPC, and the CIDR is the VPC's own — it cannot widen beyond it.
  cidr_ipv4   = aws_vpc.this.cidr_block
  from_port   = 443
  to_port     = 443
  ip_protocol = "tcp"
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoints

  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.${each.key}"
  vpc_endpoint_type = "Interface"

  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true # so SDKs resolve the endpoint with no config change

  # Same reasoning as the S3 endpoint: without a policy these are open to every account.
  # A KMS or Secrets Manager endpoint with the default policy lets a compromised pod
  # authenticate to a *different* AWS account's KMS from inside our private subnet.
  policy = data.aws_iam_policy_document.interface_endpoint.json

  tags = merge(local.tags, { Name = "${var.name}-${each.key}" })
}

data "aws_iam_policy_document" "interface_endpoint" {
  statement {
    effect    = "Allow"
    actions   = ["*"]
    resources = ["*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    # Only principals belonging to this account may use these endpoints. Coarse on
    # purpose: the fine-grained authorisation is the IAM role on the workload, and
    # duplicating it here produces two places to update and one of them goes stale.
    # What this adds is the account boundary, which IAM roles cannot express.
    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_region" "current" {}
