# ---------- Step 4: IAM for the app servers ----------
# EC2 instances get permissions from an instance profile (a role the instance assumes),
# so no access keys ever sit on a server. The SDK picks up temporary credentials from IMDS.

data "aws_caller_identity" "current" {}

# Trust policy: only the EC2 service can assume this role
data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "${local.name}-app"
  description        = "Role for ${local.name} app servers"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

# IAM database authentication: lets the instance create login tokens for the
# node_app database user on this one database, and nothing else.
# The resource ID (db-XXXX) is stable for the life of the instance, unlike its name.
data "aws_iam_policy_document" "rds_connect" {
  statement {
    sid     = "ConnectAsNodeApp"
    actions = ["rds-db:connect"]
    resources = [
      "arn:aws:rds-db:${var.aws_region}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.app_db.resource_id}/node_app"
    ]
  }
}

resource "aws_iam_role_policy" "rds_connect" {
  name   = "rds-iam-connect"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.rds_connect.json
}

# Read which app commit to deploy (set by the app repo's deploy workflow, Step 9)
resource "aws_iam_role_policy" "read_app_ref" {
  name = "read-app-git-ref"
  role = aws_iam_role.app.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadAppGitRef"
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = aws_ssm_parameter.app_git_ref.arn
    }]
  })
}

# Session Manager: shell access without SSH keys, a bastion, or an open port 22
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# CloudWatch agent: ship app logs and memory/disk metrics (EC2 doesn't report those by default)
resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

# The launch template (Step 5) references the instance profile, not the role directly
resource "aws_iam_instance_profile" "app" {
  name = "${local.name}-app"
  role = aws_iam_role.app.name
}
