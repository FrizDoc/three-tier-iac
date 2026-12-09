# ---------- Step 3: Database ----------
# PostgreSQL 18 on RDS in the isolated database subnets.
# - The app logs in with IAM database authentication (short-lived tokens), so it has no password.
# - The master password is generated and rotated by RDS in Secrets Manager:
#   it never appears in Terraform code, plan output or state.

# Custom parameter group, so settings live in code (the default group can't be edited)
resource "aws_db_parameter_group" "app_db" {
  name_prefix = "${local.name}-pg18-"
  family      = "postgres18"
  description = "PostgreSQL 18 settings for ${local.name}"

  # Reject any connection that isn't TLS (the app verifies the RDS CA)
  # Static parameter: AWS records it as pending-reboot, so say so here or every plan shows a diff
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  # Log queries slower than 500 ms, to spot problems without logging everything
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# RDS creates these log groups itself on first export, but with "never expire" retention.
# Creating them here first gives them a retention period and puts them under Terraform.
resource "aws_cloudwatch_log_group" "rds" {
  for_each = toset(["postgresql", "upgrade"])

  name              = "/aws/rds/instance/${local.name}/${each.key}"
  retention_in_days = local.is_prod ? 90 : 7
}

resource "aws_db_instance" "app_db" {
  identifier = local.name

  engine                     = "postgres"
  engine_version             = "18" # major version only: RDS picks the minor version...
  auto_minor_version_upgrade = true # ...and applies minor (security) updates in the maintenance window
  instance_class             = var.db_instance_class
  parameter_group_name       = aws_db_parameter_group.app_db.name

  # Storage: encrypted gp3, and it grows automatically up to db_max_allocated_storage
  storage_type          = "gp3"
  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_encrypted     = true

  db_name                     = "appdb"
  username                    = "postgres"
  manage_master_user_password = true # RDS generates and stores the password in Secrets Manager
  port                        = 5432

  # Network: isolated DB subnets, reachable only from the app security group
  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = local.is_prod # standby copy in the second AZ, with automatic failover

  iam_database_authentication_enabled = true

  # Backups. Times are UTC: 02:00-03:00 and Sunday 03:15-04:15 IST, the quietest hours
  backup_retention_period = local.is_prod ? 14 : 1
  backup_window           = "20:30-21:30"
  maintenance_window      = "sun:21:45-sun:22:45"
  copy_tags_to_snapshot   = true

  # Protection: in prod, deleting the DB needs two deliberate steps and leaves a final snapshot
  deletion_protection       = local.is_prod
  skip_final_snapshot       = !local.is_prod
  final_snapshot_identifier = "${local.name}-final"

  # Changes apply right away instead of waiting for the maintenance window
  apply_immediately = true

  # Observability
  enabled_cloudwatch_logs_exports       = ["postgresql", "upgrade"]
  performance_insights_enabled          = true
  performance_insights_retention_period = 7 # 7 days is the free tier

  depends_on = [aws_cloudwatch_log_group.rds]
}
