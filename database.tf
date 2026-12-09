resource "aws_db_parameter_group" "app_db" {
  name_prefix = "${local.name}-pg18-"
  family      = "postgres18"
  description = "PostgreSQL 18 settings for ${local.name}"

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "rds" {
  for_each = toset(["postgresql", "upgrade"])

  name              = "/aws/rds/instance/${local.name}/${each.key}"
  retention_in_days = local.is_prod ? 90 : 7
}

resource "aws_db_instance" "app_db" {
  identifier = local.name

  engine                     = "postgres"
  engine_version             = "18"
  auto_minor_version_upgrade = true
  instance_class             = var.db_instance_class
  parameter_group_name       = aws_db_parameter_group.app_db.name

  storage_type          = "gp3"
  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_encrypted     = true

  db_name                     = "appdb"
  username                    = "postgres"
  manage_master_user_password = true
  port                        = 5432

  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = local.is_prod

  iam_database_authentication_enabled = true

  backup_retention_period = local.is_prod ? 14 : 1
  backup_window           = "20:30-21:30"
  maintenance_window      = "sun:21:45-sun:22:45"
  copy_tags_to_snapshot   = true

  deletion_protection       = local.is_prod
  skip_final_snapshot       = !local.is_prod
  final_snapshot_identifier = "${local.name}-final"

  apply_immediately = true

  enabled_cloudwatch_logs_exports       = ["postgresql", "upgrade"]
  performance_insights_enabled          = true
  performance_insights_retention_period = 7

  depends_on = [aws_cloudwatch_log_group.rds]
}
