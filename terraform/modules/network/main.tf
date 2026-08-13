# Three-tier VPC: public (load balancers), private (pods), data (no route to the
# internet at all). See docs/adr/0004-least-privilege-networking.md.
#
# Subnets are carved from the VPC CIDR by newbits=6, giving /22s from a /16 — 1,019
# usable IPs per subnet. Pods are NOT in this space: ADR-0004 runs Cilium in overlay mode
# with its own cluster pool, so what consumes subnet IPs here is node ENIs, load balancer
# ENIs, VPC endpoint ENIs and the data tier — tens per AZ at the peak fleet, not thousands.
#
# This was /20s, sized for a CNI that gives pods VPC IPs. That is the expensive default,
# and it was being paid for benefits this architecture does not collect. A subnet still
# cannot be resized after creation, which is why /22 and not /24.

locals {
  az_count = length(var.availability_zones)

  # Deterministic, non-overlapping /22s. Index blocks are kept far apart — 16 blocks per
  # tier — so a later tier can grow, or a fourth AZ can appear, without renumbering the
  # ones before it. Nine /22s out of a /16 leaves three quarters of the VPC unallocated.
  public_cidrs  = [for i in range(local.az_count) : cidrsubnet(var.cidr_block, 6, i)]
  private_cidrs = [for i in range(local.az_count) : cidrsubnet(var.cidr_block, 6, i + 16)]
  data_cidrs    = [for i in range(local.az_count) : cidrsubnet(var.cidr_block, 6, i + 32)]

  nat_count = var.single_nat_gateway ? 1 : local.az_count

  tags = merge(var.tags, { Module = "network" })
}

resource "aws_vpc" "this" {
  cidr_block           = var.cidr_block
  enable_dns_support   = true
  enable_dns_hostnames = true # required for interface endpoints to resolve

  tags = merge(local.tags, { Name = var.name })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = var.name })
}

# --- Subnets ----------------------------------------------------------------------

resource "aws_subnet" "public" {
  count = local.az_count

  vpc_id            = aws_vpc.this.id
  cidr_block        = local.public_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  # Public IPs are not auto-assigned. Nothing in this tier is addressed directly; the
  # load balancer gets its own public address.
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name                     = "${var.name}-public-${var.availability_zones[count.index]}"
    Tier                     = "public"
    "kubernetes.io/role/elb" = "1"
  })
}

resource "aws_subnet" "private" {
  count = local.az_count

  vpc_id            = aws_vpc.this.id
  cidr_block        = local.private_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  tags = merge(local.tags, {
    Name                              = "${var.name}-private-${var.availability_zones[count.index]}"
    Tier                              = "private"
    "kubernetes.io/role/internal-elb" = "1"
  })
}

resource "aws_subnet" "data" {
  count = local.az_count

  vpc_id            = aws_vpc.this.id
  cidr_block        = local.data_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  tags = merge(local.tags, {
    Name = "${var.name}-data-${var.availability_zones[count.index]}"
    Tier = "data"
  })
}

# --- Egress -----------------------------------------------------------------------

resource "aws_eip" "nat" {
  count  = local.nat_count
  domain = "vpc"
  tags   = merge(local.tags, { Name = "${var.name}-nat-${count.index}" })
}

resource "aws_nat_gateway" "this" {
  count = local.nat_count

  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id

  tags = merge(local.tags, { Name = "${var.name}-nat-${count.index}" })

  depends_on = [aws_internet_gateway.this]
}

# --- Routing ----------------------------------------------------------------------

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-public" })
}

resource "aws_route" "public_igw" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  count = local.az_count

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# One private route table per AZ even when sharing a single NAT, so that flipping
# single_nat_gateway to false is a NAT and route change rather than a re-architecture.
resource "aws_route_table" "private" {
  count = local.az_count

  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-private-${var.availability_zones[count.index]}" })
}

resource "aws_route" "private_nat" {
  count = local.az_count

  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[var.single_nat_gateway ? 0 : count.index].id
}

resource "aws_route_table_association" "private" {
  count = local.az_count

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# The data tier gets a route table with NO default route. This is the control, not an
# omission: a compromised database or cache cannot reach the internet, so exfiltration
# needs a second hop through a tier we are watching.
resource "aws_route_table" "data" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-data", Note = "intentionally no default route" })
}

resource "aws_route_table_association" "data" {
  count = local.az_count

  subnet_id      = aws_subnet.data[count.index].id
  route_table_id = aws_route_table.data.id
}
