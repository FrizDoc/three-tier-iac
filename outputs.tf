# ---------- Step 1: Network ----------

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "public_subnet_ids" {
  value = module.vpc.public_subnets
}

output "private_subnet_ids" {
  value = module.vpc.private_subnets
}

output "database_subnet_group_name" {
  value = module.vpc.database_subnet_group_name
}

output "nat_public_ips" {
  description = "Egress IPs of the app servers (useful for allow-lists on external APIs)"
  value       = module.vpc.nat_public_ips
}

# ---------- Step 2: Security groups ----------

output "alb_security_group_id" {
  value = aws_security_group.alb.id
}

output "app_security_group_id" {
  value = aws_security_group.app.id
}

output "db_security_group_id" {
  value = aws_security_group.db.id
}

# ---------- Step 3: Database ----------

output "db_address" {
  description = "PGHOST for the app"
  value       = aws_db_instance.app_db.address
}

output "db_port" {
  value = aws_db_instance.app_db.port
}

output "db_resource_id" {
  description = "Used in the rds-db:connect IAM policy (Step 4)"
  value       = aws_db_instance.app_db.resource_id
}

output "db_master_secret_arn" {
  description = "Secrets Manager secret holding the postgres master password (managed by RDS)"
  value       = aws_db_instance.app_db.master_user_secret[0].secret_arn
}

# ---------- Step 4: IAM ----------

output "app_role_arn" {
  value = aws_iam_role.app.arn
}

output "app_instance_profile_name" {
  value = aws_iam_instance_profile.app.name
}

# ---------- Step 5: Compute ----------

output "alb_dns_name" {
  description = "Internal ALB: resolves to private IPs, reachable only via CloudFront"
  value       = aws_lb.app.dns_name
}

output "asg_name" {
  value = aws_autoscaling_group.app.name
}

output "target_group_arn" {
  value = aws_lb_target_group.app.arn
}

# ---------- Step 7: Edge (CloudFront + WAF) ----------

output "app_url" {
  value = "https://${aws_cloudfront_distribution.app.domain_name}"
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.app.id
}

output "waf_web_acl_arn" {
  value = aws_wafv2_web_acl.edge.arn
}

# ---------- Step 8: Observability ----------

output "dashboard_url" {
  value = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards/dashboard/${aws_cloudwatch_dashboard.main.dashboard_name}"
}

output "app_log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "alarm_topic_arn" {
  value = aws_sns_topic.alarms.arn
}

# ---------- Step 9: CI/CD ----------
# Not secrets: role ARNs are safe to put in workflow files or GitHub variables.

output "gha_plan_role_arn" {
  value = aws_iam_role.gha_plan.arn
}

output "gha_apply_role_arn" {
  value = aws_iam_role.gha_apply.arn
}

output "gha_deploy_role_arn" {
  value = aws_iam_role.gha_deploy.arn
}

output "app_git_ref_parameter" {
  value = aws_ssm_parameter.app_git_ref.name
}
