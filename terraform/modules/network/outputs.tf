output "vpc_id" {
  description = "VPC ID."
  value       = aws_vpc.this.id
}

output "vpc_cidr_block" {
  description = "VPC CIDR, for security group rules in dependent modules."
  value       = aws_vpc.this.cidr_block
}

output "public_subnet_ids" {
  description = "Public subnets — load balancers and NAT gateways only."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "Private subnets — cluster nodes and pods."
  value       = aws_subnet.private[*].id
}

output "data_subnet_ids" {
  description = "Data subnets — databases and caches. No route to the internet."
  value       = aws_subnet.data[*].id
}

output "nat_gateway_count" {
  description = "Number of NAT gateways, surfaced so the cost estimate in the README can be checked against reality."
  value       = local.nat_count
}
