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
  description = "OIDC issuer, the basis for per-service pod identity instead of node-role permissions (ADR-0004). Registered with IAM in irsa.tf when enable_irsa is set."
  value       = try(aws_eks_cluster.this.identity[0].oidc[0].issuer, null)
}

output "oidc_provider_arn" {
  description = "IAM OIDC provider for the cluster, null when enable_irsa is false. Federated principal for every IRSA role."
  value       = try(aws_iam_openid_connect_provider.cluster[0].arn, null)
}

output "fluent_bit_role_arn" {
  description = "IRSA role Fluent Bit assumes to ship logs, null when enable_irsa is false. The value behind the service account annotation in k8s/logging-prod."
  value       = try(aws_iam_role.fluent_bit[0].arn, null)
}

output "secrets_kms_key_arn" {
  description = "KMS key encrypting Kubernetes secrets in etcd."
  value       = aws_kms_key.secrets.arn
}

output "node_role_arn" {
  description = "IAM role assumed by cluster nodes."
  value       = aws_iam_role.node.arn
}
