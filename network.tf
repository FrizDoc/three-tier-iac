# ---------- Step 1: Network ----------
# Three subnet tiers across var.az_count AZs:
#   public   - ALB and NAT gateways (route to the internet gateway)
#   private  - EC2 app servers (outbound only, through the NAT gateway in the same AZ)
#   database - RDS (own route table with no internet route at all)

data "aws_availability_zones" "available" {
  state = "available"

  # Skip Local Zones / Wavelength zones, which don't support every service
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"

  name = local.name
  cidr = var.vpc_cidr
  azs  = local.azs

  # /24 per subnet, carved out of the /16 with gaps between tiers so each can grow:
  #   public 10.0.0.x-10.0.1.x, private 10.0.10.x-, database 10.0.20.x-
  public_subnets   = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, i)]
  private_subnets  = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, i + 10)]
  database_subnets = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, i + 20)]

  # One NAT gateway per AZ: if one AZ fails, the other AZ's servers keep their egress
  enable_nat_gateway     = true
  single_nat_gateway     = false
  one_nat_gateway_per_az = true

  # Database tier: subnet group for RDS, own route table, no route to IGW or NAT
  create_database_subnet_group           = true
  create_database_subnet_route_table     = true
  create_database_internet_gateway_route = false
  create_database_nat_gateway_route      = false

  # Required for RDS endpoint names and VPC endpoints to resolve inside the VPC
  enable_dns_support   = true
  enable_dns_hostnames = true

  # Nothing gets a public IP just by being launched into a public subnet
  map_public_ip_on_launch = false

  # Strip all rules from the default security group so nothing uses it by accident
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  # VPC flow logs to CloudWatch: who talked to whom, accepted and rejected
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_traffic_type                           = "ALL"
  flow_log_max_aggregation_interval               = 60
  flow_log_cloudwatch_log_group_retention_in_days = local.is_prod ? 90 : 7

  public_subnet_tags   = { Tier = "public" }
  private_subnet_tags  = { Tier = "private" }
  database_subnet_tags = { Tier = "database" }
}

# S3 gateway endpoint: S3 traffic from private subnets (dnf repos, CA bundle, logs)
# skips the NAT gateway. Free, and cuts NAT data-processing charges.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = { Name = "${local.name}-s3" }
}
