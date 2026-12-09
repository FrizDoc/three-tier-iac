resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  infra_repo = "${var.github_owner}/${var.infra_repo}"
  app_repo   = "${var.github_owner}/${var.app_repo}"

  infra_sub    = "repo:${var.github_owner}@${var.github_owner_id}/${var.infra_repo}@${var.infra_repo_id}"
  app_sub      = "repo:${var.github_owner}@${var.github_owner_id}/${var.app_repo}@${var.app_repo_id}"
  state_bucket = "frizdoc-reporter-tfstate"
  state_key    = "three-tier/terraform.tfstate"
}

data "aws_iam_policy_document" "github_trust" {
  for_each = {
    plan   = "${local.infra_sub}:pull_request"
    apply  = "${local.infra_sub}:ref:refs/heads/main"
    deploy = "${local.app_sub}:ref:refs/heads/main"
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value]
    }
  }
}

resource "aws_iam_role" "gha_plan" {
  name                 = "${local.name}-gha-plan"
  description          = "GitHub Actions: terraform plan on pull requests to ${local.infra_repo}"
  assume_role_policy   = data.aws_iam_policy_document.github_trust["plan"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "gha_plan_readonly" {
  role       = aws_iam_role.gha_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "gha_plan_lock" {
  name = "terraform-state-lock"
  role = aws_iam_role.gha_plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "StateLockFile"
      Effect   = "Allow"
      Action   = ["s3:PutObject", "s3:DeleteObject"]
      Resource = "arn:aws:s3:::${local.state_bucket}/${local.state_key}.tflock"
    }]
  })
}

resource "aws_iam_role" "gha_apply" {
  name                 = "${local.name}-gha-apply"
  description          = "GitHub Actions: terraform apply on pushes to main of ${local.infra_repo}"
  assume_role_policy   = data.aws_iam_policy_document.github_trust["apply"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "gha_apply_admin" {
  role       = aws_iam_role.gha_apply.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_ssm_parameter" "app_git_ref" {
  name        = "/${var.project}/${var.environment}/app-git-ref"
  description = "Git ref (commit SHA) of ${local.app_repo} that app servers deploy at boot"
  type        = "String"
  value       = var.app_git_ref

  lifecycle {
    ignore_changes = [value]
  }
}

resource "aws_iam_role" "gha_deploy" {
  name                 = "${local.name}-gha-deploy"
  description          = "GitHub Actions: deploy ${local.app_repo} by setting the app SHA and rolling the ASG"
  assume_role_policy   = data.aws_iam_policy_document.github_trust["deploy"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "gha_deploy" {
  name = "deploy-app"
  role = aws_iam_role.gha_deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "SetAppVersion"
        Effect   = "Allow"
        Action   = ["ssm:PutParameter", "ssm:GetParameter"]
        Resource = aws_ssm_parameter.app_git_ref.arn
      },
      {
        Sid      = "RollFleet"
        Effect   = "Allow"
        Action   = ["autoscaling:StartInstanceRefresh"]
        Resource = aws_autoscaling_group.app.arn
      },
      {
        Sid      = "WatchRollout"
        Effect   = "Allow"
        Action   = ["autoscaling:DescribeInstanceRefreshes", "autoscaling:DescribeAutoScalingGroups"]
        Resource = "*"
      },
    ]
  })
}
