# IRSA, OIDC web-identity federation. ADR-0004 rejects node-role permissions because every pod on a
# node inherits them; the alternative it names is per-service IAM, and this file is that
# mechanism: the cluster's OIDC issuer registered with IAM, plus the one role a workload
# in this estate actually needs. Each further service brings its own role next to this
# one; the provider below is registered once.
#
# Gated by enable_irsa for a single reason: the local emulator provisions a cluster with
# an empty identity block, so there is no issuer to register. Real environments set it
# true. The same pattern, and the same honesty, as addon_versions in variables.tf.

data "aws_caller_identity" "current" {
  count = var.enable_irsa ? 1 : 0
}

data "aws_region" "current" {
  count = var.enable_irsa ? 1 : 0
}

resource "aws_iam_openid_connect_provider" "cluster" {
  count = var.enable_irsa ? 1 : 0

  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
  # No thumbprint_list. IAM has trusted the root CAs behind EKS issuers since 2023 and
  # computes the thumbprint itself; a value pinned here is a value that rots.

  tags = local.tags
}

locals {
  # The condition keys below use the issuer in host/path form, without the scheme.
  oidc_hostpath = var.enable_irsa ? replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "") : ""
}

# Fluent Bit ships container logs to CloudWatch (k8s/logging). In dev the emulator takes
# placeholder static keys; k8s/logging-prod deletes those outright, and this role is what
# replaces them: the service account annotation in that overlay points here, the pod
# identity webhook (the IRSA mutating webhook, built into EKS) injects a web-identity
# token, and the pod's only AWS permission is
# writing its own log group. The sub condition pins the role to one service account in
# one namespace, so no other pod can assume it even inside the cluster.
resource "aws_iam_role" "fluent_bit" {
  count = var.enable_irsa ? 1 : 0

  name = "${var.name}-fluent-bit"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.cluster[0].arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_hostpath}:sub" = "system:serviceaccount:logging:fluent-bit"
          "${local.oidc_hostpath}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "fluent_bit" {
  count = var.enable_irsa ? 1 : 0

  name = "ship-logs"
  role = aws_iam_role.fluent_bit[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogStreams",
      ]
      # The env's container log group and its streams, nothing else. Scoped tighter than
      # the node role could ever be: the node role is shared by every pod on the node,
      # this one by every pod that can pass the sub condition above, which is one.
      Resource = [
        "arn:aws:logs:${data.aws_region.current[0].region}:${data.aws_caller_identity.current[0].account_id}:log-group:${var.log_shipping_group}",
        "arn:aws:logs:${data.aws_region.current[0].region}:${data.aws_caller_identity.current[0].account_id}:log-group:${var.log_shipping_group}:*",
      ]
    }]
  })
}
