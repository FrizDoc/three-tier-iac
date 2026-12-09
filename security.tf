# ---------- Step 2: Security groups ----------
# Each tier only accepts traffic from the tier in front of it:
#   internet --80/443--> ALB --app_port--> EC2 --5432--> RDS
# Rules reference security groups instead of CIDRs, so they follow instances as
# the ASG replaces them and nothing else in the VPC can reach the app or the DB.
#
# Rules are separate aws_vpc_security_group_*_rule resources (one rule per resource),
# the current AWS-provider recommendation: no inline/standalone rule conflicts,
# and each rule gets its own ID and tags.
#
# name_prefix + create_before_destroy: if a group ever has to be replaced, the new one
# is created and attached first, so ENIs are never left without a group.

# --- ALB: internal, reachable only from CloudFront (Step 7) ---

resource "aws_security_group" "alb" {
  name_prefix = "${local.name}-alb-"
  description = "Internal ALB: HTTP from CloudFront only, app_port to app servers only"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-alb" }

  lifecycle {
    create_before_destroy = true
  }
}

# AWS-maintained list of CloudFront's origin-facing IP ranges. Counts as 55 rules
# against the group's limit of 60, so keep this the ALB's only inbound rule.
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_cloudfront" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from CloudFront (VPC origin); viewers use HTTPS to CloudFront"
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = aws_security_group.alb.id
  description                  = "Forward requests and health checks to app servers"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = var.app_port
  to_port                      = var.app_port
}

# --- App servers (EC2): only the ALB can reach them ---

resource "aws_security_group" "app" {
  name_prefix = "${local.name}-app-"
  description = "App servers: app_port from ALB only"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-app" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.app.id
  description                  = "App traffic from ALB"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = var.app_port
  to_port                      = var.app_port
}

# HTTPS out (through NAT / S3 endpoint): dnf, git clone, npm, SSM Session Manager,
# CloudWatch agent, RDS CA bundle download. DNS and NTP use the VPC's link-local
# services, which security groups don't filter.
resource "aws_vpc_security_group_egress_rule" "app_https_out" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs and package repos"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "app_to_db" {
  security_group_id            = aws_security_group.app.id
  description                  = "PostgreSQL to RDS"
  referenced_security_group_id = aws_security_group.db.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# --- RDS: only the app servers can reach it ---
# No egress rules: security groups are stateful, so replies to allowed inbound
# connections go out anyway, and the DB never needs to start a connection.

resource "aws_security_group" "db" {
  name_prefix = "${local.name}-db-"
  description = "RDS PostgreSQL: 5432 from app servers only"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-db" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_app" {
  security_group_id            = aws_security_group.db.id
  description                  = "PostgreSQL from app servers"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
