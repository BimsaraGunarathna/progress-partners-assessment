# VPC flow logs. These are how "a policy blocked it" gets answered in minutes rather
# than an afternoon (ADR-0004), and they are the only network forensics available after
# an incident.
#
# They are also a real cost line (flow logs on a busy VPC generate a lot of data), so
# retention is a variable with a justified default rather than "never expire".

resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/aws/vpc/${var.name}/flow-logs"
  retention_in_days = var.flow_log_retention_days

  tags = merge(local.tags, { Name = "${var.name}-flow-logs" })
}

resource "aws_iam_role" "flow_logs" {
  name = "${var.name}-vpc-flow-logs"

  # The conditions are the confused-deputy guard. A service principal on its own is not an
  # identity, it is every caller of that service in every AWS account, so an unconditioned
  # trust policy lets a stranger's flow log write into this account's log group. SourceAccount
  # pins the caller to this account and SourceArn to a flow log resource within it.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
        }
        # ArnLike, not ArnEquals: the role has to exist before the flow log that uses it,
        # so its own ARN is not available here without a cycle.
        ArnLike = {
          "aws:SourceArn" = "arn:aws:ec2:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:vpc-flow-log/*"
        }
      }
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "flow_logs" {
  name = "write-flow-logs"
  role = aws_iam_role.flow_logs.id

  # Scoped to this VPC's log group, not logs:* on all resources. The wildcard is on the
  # log *streams* within the group, which is the narrowest form CloudWatch permits.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogStreams",
      ]
      Resource = "${aws_cloudwatch_log_group.flow_logs.arn}:*"
    }]
  })
}

resource "aws_flow_log" "this" {
  vpc_id          = aws_vpc.this.id
  traffic_type    = "ALL"
  iam_role_arn    = aws_iam_role.flow_logs.arn
  log_destination = aws_cloudwatch_log_group.flow_logs.arn

  tags = merge(local.tags, { Name = "${var.name}" })
}
