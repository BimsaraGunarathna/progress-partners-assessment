# VPC endpoints. Two reasons, and the second one pays for the first:
#
#   1. Security — traffic to S3, ECR, KMS, Secrets Manager and CloudWatch never leaves
#      the AWS network, which is what lets the private tier have a near-empty egress
#      allow-list (ADR-0004).
#   2. Cost — ECR image pulls are the largest source of NAT data-processing charges on a
#      Kubernetes cluster. A gateway endpoint for S3 is free and removes most of it,
#      because ECR layers are stored in S3.

# Gateway endpoint: free, no ENI, attaches to route tables rather than subnets.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"

  route_table_ids = concat(
    aws_route_table.private[*].id,
    [aws_route_table.data.id],
  )

  tags = merge(local.tags, { Name = "${var.name}-s3" })
}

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

  tags = merge(local.tags, { Name = "${var.name}-${each.key}" })
}

data "aws_region" "current" {}
