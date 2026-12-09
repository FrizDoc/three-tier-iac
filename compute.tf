# ---------- Step 5: Compute (ALB + Auto Scaling group) ----------
# Internet -> ALB (public subnets) -> target group -> ASG instances (private subnets)

# --- Instance types and their CPU architectures ---
# The ASG can use any type in var.instance_types (in priority order), so one type running
# out of capacity in an AZ doesn't stop it launching. Types can mix Graviton (arm64) and
# Intel/AMD (x86_64), so there is one AMI and one launch template per architecture.

data "aws_ec2_instance_type" "app" {
  for_each      = toset(var.instance_types)
  instance_type = each.key
}

locals {
  # e.g. { "t4g.micro" = "arm64", "t3a.micro" = "x86_64" }
  type_arch = {
    for t, d in data.aws_ec2_instance_type.app :
    t => contains(d.supported_architectures, "arm64") ? "arm64" : "x86_64"
  }
  app_archs = toset(values(local.type_arch))
}

# AWS publishes the newest AL2023 AMI ID under this public SSM parameter. When AWS releases
# a new AMI, the next plan updates the launch template and apply rolls the instances
# (instance refresh), which is how OS patches reach the fleet.
data "aws_ssm_parameter" "al2023" {
  for_each = local.app_archs
  name     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${each.key}"
}

data "aws_default_tags" "current" {}

# --- Launch templates: what every app instance looks like (one per architecture) ---

# The launch template used to be a single resource; this tells Terraform the existing
# one is now the "arm64" entry, so it is kept instead of destroyed and recreated.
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
  # No instance_type here: the ASG's mixed instances policy picks it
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

  # IMDSv2 only: metadata requests need a session token, which blocks SSRF-style
  # credential theft. Hop limit 1 = only the instance itself can reach IMDS.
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

  # default_tags don't reach instances launched by an ASG, so copy them on explicitly
  tag_specifications {
    resource_type = "instance"
    tags          = merge(data.aws_default_tags.current.tags, { Name = "${local.name}-app" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(data.aws_default_tags.current.tags, { Name = "${local.name}-app" })
  }

  # Instances read the app SHA from SSM at boot: the permission must exist before any launch
  depends_on = [aws_iam_role_policy.read_app_ref]

  lifecycle {
    create_before_destroy = true
  }
}

# --- Load balancer ---

# Internal ALB in the private subnets: no public IP, no internet route in.
# The only way in from outside is CloudFront, through its VPC origin (edge.tf).
resource "aws_lb" "app" {
  name               = "${local.name}-alb"
  load_balancer_type = "application"
  internal           = true
  security_groups    = [aws_security_group.alb.id]
  subnets            = module.vpc.private_subnets

  drop_invalid_header_fields = true # reject malformed headers (request smuggling protection)
  enable_deletion_protection = local.is_prod
}

resource "aws_lb_target_group" "app" {
  name     = "${local.name}-app"
  port     = var.app_port
  protocol = "HTTP"
  vpc_id   = module.vpc.vpc_id

  # Wait 30 s for in-flight requests before removing an instance (default 300 s slows deploys)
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

# Plain HTTP is fine here: it only carries CloudFront -> ALB traffic inside the VPC.
# Viewers always use HTTPS to CloudFront (HTTP is redirected there).
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

# --- Auto Scaling group ---

resource "aws_autoscaling_group" "app" {
  name                = "${local.name}-app"
  vpc_zone_identifier = module.vpc.private_subnets
  min_size            = var.asg_min_size
  max_size            = var.asg_max_size
  # desired_capacity deliberately unset: it starts at min_size, then the scaling
  # policy owns it. Setting it here would fight the policy on every apply.

  target_group_arns = [aws_lb_target_group.app.arn]

  # Replace instances the ALB marks unhealthy, not only ones whose VM has died.
  # The grace period gives user_data time to install and start the app first.
  health_check_type         = "ELB"
  health_check_grace_period = 300
  default_instance_warmup   = 120

  mixed_instances_policy {
    instances_distribution {
      # All on-demand (no Spot). "prioritized" = try var.instance_types in list order
      # in each AZ, and fall back to the next type when one has no capacity.
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 100
      on_demand_allocation_strategy            = "prioritized"
    }

    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.app[local.type_arch[var.instance_types[0]]].id
        version            = aws_launch_template.app[local.type_arch[var.instance_types[0]]].latest_version
      }

      # Each type boots from the launch template (and AMI) matching its architecture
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

  # New launch template version (new AMI, new app_git_ref, changed user_data) ->
  # replace instances one at a time, keeping at least half of them in service
  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 50
      skip_matching          = true
    }
  }

  # Free 1-minute ASG metrics (instance counts) in CloudWatch
  enabled_metrics = [
    "GroupDesiredCapacity",
    "GroupInServiceInstances",
    "GroupPendingInstances",
    "GroupTerminatingInstances",
    "GroupTotalInstances",
  ]
}

# Add or remove instances to keep average CPU near the target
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
