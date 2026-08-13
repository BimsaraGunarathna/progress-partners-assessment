# EKS control plane, node group, and the KMS key that encrypts Kubernetes secrets at
# rest. See docs/adr/0004-least-privilege-networking.md for the surrounding network
# controls and docs/adr/0003-pii-encryption.md for the key hierarchy.
#
# Hand-rolled rather than terraform-aws-modules/eks. In production I would use the
# community module — it is better tested than anything I would write in two days. Here
# the priority is that every line is reviewable and defensible in the technical review,
# and that the whole estate applies against the local emulator. The README records this
# as a deliberate trade-off rather than an oversight.

locals {
  tags = merge(var.tags, { Module = "cluster" })
}

# --- Secrets encryption -----------------------------------------------------------

# Kubernetes secrets are base64 in etcd by default, which is encoding, not encryption.
# This is envelope encryption for the secrets held in etcd.
resource "aws_kms_key" "secrets" {
  description             = "Envelope key for ${var.name} Kubernetes secrets at rest"
  enable_key_rotation     = true
  deletion_window_in_days = 30 # key loss is data loss — the long window is the safety net

  tags = merge(local.tags, { Name = "${var.name}-secrets" })
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/${var.name}-secrets"
  target_key_id = aws_kms_key.secrets.key_id
}

# --- Control plane ----------------------------------------------------------------

resource "aws_iam_role" "cluster" {
  name = "${var.name}-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_cloudwatch_log_group" "cluster" {
  # EKS writes to this exact path. Creating it in Terraform rather than letting EKS
  # create it implicitly is what makes retention ours to set — otherwise it defaults to
  # "never expire" and quietly becomes a standing cost.
  name              = "/aws/eks/${var.name}/cluster"
  retention_in_days = var.log_retention_days

  tags = local.tags
}

resource "aws_eks_cluster" "this" {
  name     = var.name
  role_arn = aws_iam_role.cluster.arn
  version  = var.kubernetes_version

  enabled_cluster_log_types = var.log_types

  vpc_config {
    subnet_ids              = var.subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = var.endpoint_public_access
    public_access_cidrs     = var.endpoint_public_access ? var.public_access_cidrs : null
  }

  encryption_config {
    provider { key_arn = aws_kms_key.secrets.arn }
    resources = ["secrets"]
  }

  # API rather than CONFIG_MAP: cluster access is IAM, managed in Terraform and visible
  # in a PR diff, instead of a hand-edited aws-auth ConfigMap that nobody can audit.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  tags = merge(local.tags, { Name = var.name })

  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}

# --- Nodes ------------------------------------------------------------------------

resource "aws_iam_role" "node" {
  name = "${var.name}-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    # Pull-only. Nodes have no permission to push images — that belongs to CI, which
    # authenticates with its own short-lived OIDC role.
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
    # SSM Session Manager, which is why no security group in this estate opens port 22.
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
  ])

  role       = aws_iam_role.node.name
  policy_arn = each.value
}

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${var.name}-default"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.subnet_ids

  instance_types = var.node_instance_types
  capacity_type  = var.node_capacity_type

  scaling_config {
    min_size     = var.node_group_size.min
    max_size     = var.node_group_size.max
    desired_size = var.node_group_size.desired
  }

  # One node at a time, so a bad AMI or a misconfigured taint is caught with the cluster
  # still serving rather than after it has rolled the whole group.
  update_config {
    max_unavailable = 1
  }

  lifecycle {
    # The cluster autoscaler owns desired_size at runtime. Without this, every terraform
    # apply would drag the cluster back to the size in code and undo autoscaling.
    ignore_changes = [scaling_config[0].desired_size]
  }

  tags = merge(local.tags, { Name = "${var.name}-default" })

  depends_on = [aws_iam_role_policy_attachment.node]
}
