data "aws_ec2_instance_type" "app" {
  for_each      = toset(var.instance_types)
  instance_type = each.key
}

locals {
  type_arch = {
    for t, d in data.aws_ec2_instance_type.app :
    t => contains(d.supported_architectures, "arm64") ? "arm64" : "x86_64"
  }
  app_archs = toset(values(local.type_arch))
}

data "aws_ssm_parameter" "al2023" {
  for_each = local.app_archs
  name     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${each.key}"
}

data "aws_default_tags" "current" {}

moved {
  from = aws_launch_template.app
  to   = aws_launch_template.app["arm64"]
}

resource "aws_launch_template" "app" {
  for_each = local.app_archs

  name_prefix            = "${local.name}-app-${each.key}-"
  description            = "reporter app servers (${each.key})"
  image_id               = data.aws_ssm_parameter.al2023[each.key].insecure_value
  vpc_security_group_ids = [aws_security_group.app.id]
  update_default_version = true

  iam_instance_profile {
    arn = aws_iam_instance_profile.app.arn
  }

  user_data = base64encode(templatefile("${path.module}/templates/user_data.sh.tftpl", {
    node_version  = var.node_version
    app_repo_url  = var.app_repo_url
    app_ref_param = aws_ssm_parameter.app_git_ref.name
    app_port      = var.app_port
    aws_region    = var.aws_region
    db_host       = aws_db_instance.app_db.address
    db_port       = aws_db_instance.app_db.port
    db_name       = aws_db_instance.app_db.db_name
    db_user       = "node_app"
    app_log_group = aws_cloudwatch_log_group.app.name
  }))

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = 8
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(data.aws_default_tags.current.tags, { Name = "${local.name}-app" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(data.aws_default_tags.current.tags, { Name = "${local.name}-app" })
  }

  depends_on = [aws_iam_role_policy.read_app_ref]

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_lb" "app" {
  name               = "${local.name}-alb"
  load_balancer_type = "application"
  internal           = true
  security_groups    = [aws_security_group.alb.id]
  subnets            = module.vpc.private_subnets

  drop_invalid_header_fields = true
  enable_deletion_protection = local.is_prod
}

resource "aws_lb_target_group" "app" {
  name     = "${local.name}-app"
  port     = var.app_port
  protocol = "HTTP"
  vpc_id   = module.vpc.vpc_id

  deregistration_delay = 30

  health_check {
    path                = var.health_check_path
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

resource "aws_autoscaling_group" "app" {
  name                = "${local.name}-app"
  vpc_zone_identifier = module.vpc.private_subnets
  min_size            = var.asg_min_size
  max_size            = var.asg_max_size

  target_group_arns = [aws_lb_target_group.app.arn]

  health_check_type         = "ELB"
  health_check_grace_period = 300
  default_instance_warmup   = 120

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 100
      on_demand_allocation_strategy            = "prioritized"
    }

    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.app[local.type_arch[var.instance_types[0]]].id
        version            = aws_launch_template.app[local.type_arch[var.instance_types[0]]].latest_version
      }

      dynamic "override" {
        for_each = var.instance_types
        content {
          instance_type = override.value

          launch_template_specification {
            launch_template_id = aws_launch_template.app[local.type_arch[override.value]].id
            version            = aws_launch_template.app[local.type_arch[override.value]].latest_version
          }
        }
      }
    }
  }

  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 50
      skip_matching          = true
    }
  }

  enabled_metrics = [
    "GroupDesiredCapacity",
    "GroupInServiceInstances",
    "GroupPendingInstances",
    "GroupTerminatingInstances",
    "GroupTotalInstances",
  ]
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "cpu-target-tracking"
  autoscaling_group_name = aws_autoscaling_group.app.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.cpu_target_percent
  }
}
