output "cluster_name" {
  description = "EKS cluster name."
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "Kubernetes API endpoint."
  value       = aws_eks_cluster.this.endpoint
}

output "cluster_certificate_authority" {
  description = "Base64 CA bundle for the API server, for building a kubeconfig."
  value       = try(aws_eks_cluster.this.certificate_authority[0].data, null)
}

output "oidc_issuer_url" {
  description = "OIDC issuer, the basis for per-service pod identity instead of node-role permissions (ADR-0004)."
  value       = try(aws_eks_cluster.this.identity[0].oidc[0].issuer, null)
}

output "secrets_kms_key_arn" {
  description = "KMS key encrypting Kubernetes secrets in etcd."
  value       = aws_kms_key.secrets.arn
}

output "node_role_arn" {
  description = "IAM role assumed by cluster nodes."
  value       = aws_iam_role.node.arn
}
