# ---------- Step 8: Observability ----------
# App logs in CloudWatch, alarms that email you, and one dashboard for the whole stack.

# --- App log group (the CloudWatch agent on each instance writes here) ---

resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = local.is_prod ? 90 : 7
}

# --- Alert delivery: SNS topic with an email subscription ---
# AWS emails a confirmation link first; alerts arrive only after it is clicked.
# Not encrypted: CloudWatch can't publish to a topic encrypted with the AWS-managed
# SNS key, and a customer-managed key costs $1/month for alarm notifications.

resource "aws_sns_topic" "alarms" {
  name = "${local.name}-alarms"
}

resource "aws_sns_topic_subscription" "alarm_email" {
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# --- Alarms ---
# Each one emails when it fires (ALARM) and again when it clears (OK).

locals {
  alb_dims = { LoadBalancer = aws_lb.app.arn_suffix }
  tg_dims  = { LoadBalancer = aws_lb.app.arn_suffix, TargetGroup = aws_lb_target_group.app.arn_suffix }
  rds_dims = { DBInstanceIdentifier = aws_db_instance.app_db.identifier }
  asg_dims = { AutoScalingGroupName = aws_autoscaling_group.app.name }

  alarms = {
    "alb-target-5xx" = {
      description = "App returned more than 5 server errors (5xx) in 5 minutes"
      namespace   = "AWS/ApplicationELB", metric = "HTTPCode_Target_5XX_Count", stat = "Sum"
      dims        = local.alb_dims, period = 300, evals = 1, op = "GreaterThanThreshold", threshold = 5
      missing     = "notBreaching"
    }
    "alb-5xx" = {
      description = "Load balancer returned more than 5 errors itself (502/503/504) in 5 minutes"
      namespace   = "AWS/ApplicationELB", metric = "HTTPCode_ELB_5XX_Count", stat = "Sum"
      dims        = local.alb_dims, period = 300, evals = 1, op = "GreaterThanThreshold", threshold = 5
      missing     = "notBreaching"
    }
    "unhealthy-hosts" = {
      description = "At least one instance has failed /health for 3 minutes"
      namespace   = "AWS/ApplicationELB", metric = "UnHealthyHostCount", stat = "Maximum"
      dims        = local.tg_dims, period = 60, evals = 3, op = "GreaterThanThreshold", threshold = 0
      missing     = "notBreaching"
    }
    "no-healthy-hosts" = {
      description = "No healthy instance behind the load balancer: the site is down"
      namespace   = "AWS/ApplicationELB", metric = "HealthyHostCount", stat = "Minimum"
      dims        = local.tg_dims, period = 60, evals = 2, op = "LessThanThreshold", threshold = 1
      missing     = "breaching" # no data at all also means nothing is serving
    }
    "slow-responses" = {
      description = "95th-percentile app response time above 1 s for 5 minutes"
      namespace   = "AWS/ApplicationELB", metric = "TargetResponseTime", stat = "p95"
      dims        = local.alb_dims, period = 60, evals = 5, op = "GreaterThanThreshold", threshold = 1
      missing     = "notBreaching"
    }
    "rds-cpu" = {
      description = "Database CPU above 80% for 10 minutes"
      namespace   = "AWS/RDS", metric = "CPUUtilization", stat = "Average"
      dims        = local.rds_dims, period = 300, evals = 2, op = "GreaterThanThreshold", threshold = 80
      missing     = "missing"
    }
    "rds-free-storage" = {
      description = "Database free storage below 2 GB (storage autoscaling should already be adding space)"
      namespace   = "AWS/RDS", metric = "FreeStorageSpace", stat = "Minimum"
      dims        = local.rds_dims, period = 300, evals = 1, op = "LessThanThreshold", threshold = 2 * 1024 * 1024 * 1024
      missing     = "missing"
    }
    "rds-free-memory" = {
      description = "Database freeable memory below 200 MB for 10 minutes"
      namespace   = "AWS/RDS", metric = "FreeableMemory", stat = "Average"
      dims        = local.rds_dims, period = 300, evals = 2, op = "LessThanThreshold", threshold = 200 * 1024 * 1024
      missing     = "missing"
    }
    "app-memory" = {
      description = "App servers' average memory use above 85% for 15 minutes"
      namespace   = "CWAgent", metric = "mem_used_percent", stat = "Average"
      dims        = local.asg_dims, period = 300, evals = 3, op = "GreaterThanThreshold", threshold = 85
      missing     = "notBreaching"
    }
    "app-disk" = {
      description = "App servers' root disk more than 80% full"
      namespace   = "CWAgent", metric = "disk_used_percent", stat = "Maximum"
      dims        = local.asg_dims, period = 300, evals = 1, op = "GreaterThanThreshold", threshold = 80
      missing     = "notBreaching"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each = local.alarms

  alarm_name        = "${local.name}-${each.key}"
  alarm_description = each.value.description
  namespace         = each.value.namespace
  metric_name       = each.value.metric
  dimensions        = each.value.dims
  period            = each.value.period
  # pNN percentiles go in extended_statistic, everything else in statistic
  statistic           = startswith(each.value.stat, "p") ? null : each.value.stat
  extended_statistic  = startswith(each.value.stat, "p") ? each.value.stat : null
  evaluation_periods  = each.value.evals
  datapoints_to_alarm = each.value.evals
  comparison_operator = each.value.op
  threshold           = each.value.threshold
  treat_missing_data  = each.value.missing

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}

# --- Dashboard: one screen for edge, load balancer, app servers and database ---

locals {
  r = var.aws_region

  widgets = [
    { title = "Requests and errors (ALB)", region = local.r, stat = "Sum", metrics = [
      ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", aws_lb.app.arn_suffix],
      [".", "HTTPCode_Target_5XX_Count", ".", "."],
      [".", "HTTPCode_ELB_5XX_Count", ".", "."],
    ] },
    { title = "Response time (s)", region = local.r, stat = "p95", metrics = [
      ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", aws_lb.app.arn_suffix, { stat = "p50", label = "p50" }],
      ["...", { stat = "p95", label = "p95" }],
    ] },
    { title = "Healthy and unhealthy instances", region = local.r, stat = "Minimum", metrics = [
      ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", aws_lb_target_group.app.arn_suffix, "LoadBalancer", aws_lb.app.arn_suffix],
      [".", "UnHealthyHostCount", ".", ".", ".", ".", { stat = "Maximum" }],
    ] },
    { title = "App servers: CPU, memory, disk (%)", region = local.r, stat = "Average", metrics = [
      ["AWS/EC2", "CPUUtilization", "AutoScalingGroupName", aws_autoscaling_group.app.name],
      ["CWAgent", "mem_used_percent", "AutoScalingGroupName", aws_autoscaling_group.app.name],
      [".", "disk_used_percent", ".", ".", { stat = "Maximum" }],
    ] },
    { title = "Instances in service", region = local.r, stat = "Average", metrics = [
      ["AWS/AutoScaling", "GroupInServiceInstances", "AutoScalingGroupName", aws_autoscaling_group.app.name],
      [".", "GroupDesiredCapacity", ".", "."],
    ] },
    { title = "Database: CPU (%) and connections", region = local.r, stat = "Average", metrics = [
      ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.app_db.identifier],
      [".", "DatabaseConnections", ".", ".", { yAxis = "right" }],
    ] },
    { title = "Database: free storage and memory (bytes)", region = local.r, stat = "Minimum", metrics = [
      ["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", aws_db_instance.app_db.identifier],
      [".", "FreeableMemory", ".", ".", { yAxis = "right" }],
    ] },
    # CloudFront and its WAF publish metrics in us-east-1 only
    { title = "CloudFront: requests and 5xx error rate (%)", region = "us-east-1", stat = "Sum", metrics = [
      ["AWS/CloudFront", "Requests", "DistributionId", aws_cloudfront_distribution.app.id, "Region", "Global"],
      [".", "5xxErrorRate", ".", ".", ".", ".", { stat = "Average", yAxis = "right" }],
    ] },
    { title = "WAF: allowed and blocked requests", region = "us-east-1", stat = "Sum", metrics = [
      ["AWS/WAFV2", "AllowedRequests", "WebACL", aws_wafv2_web_acl.edge.name, "Rule", "ALL"],
      [".", "BlockedRequests", ".", ".", ".", "."],
    ] },
  ]
}

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = local.name

  dashboard_body = jsonencode({
    widgets = concat(
      [for i, w in local.widgets : {
        type   = "metric"
        width  = 8
        height = 6
        x      = (i % 3) * 8
        y      = floor(i / 3) * 6
        properties = {
          title   = w.title
          region  = w.region
          stat    = w.stat
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = w.metrics
        }
      }],
      [{
        type   = "log"
        width  = 24
        height = 6
        x      = 0
        y      = ceil(length(local.widgets) / 3) * 6
        properties = {
          title  = "Latest app log lines"
          region = local.r
          view   = "table"
          query  = "SOURCE '${aws_cloudwatch_log_group.app.name}' | fields @timestamp, @logStream, @message | sort @timestamp desc | limit 50"
        }
      }]
    )
  })
}
