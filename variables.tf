# Core variables. Each later step appends the variables it needs.

variable "aws_region" {
  type    = string
  default = "ap-south-1"
}

variable "project" {
  type    = string
  default = "reporter"
}

variable "environment" {
  description = "dev = cost-saving settings, prod = full HA and protection"
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be dev or prod."
  }
}

locals {
  is_prod = var.environment == "prod"
  name    = "${var.project}-${var.environment}" # e.g. reporter-dev
}

# ---------- Step 1: Network ----------

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid CIDR block, e.g. 10.0.0.0/16."
  }
}

variable "az_count" {
  description = "Number of availability zones to spread subnets (and NAT gateways) across"
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "az_count must be 2 or 3 (ALB and Multi-AZ RDS need at least 2)."
  }
}


# ---------- Step 2: Security groups ----------

variable "app_port" {
  description = "Port the Node.js app listens on (the app's PORT env var; its default is 3000)"
  type        = number
  default     = 3000
}


# ---------- Step 3: Database ----------

variable "db_instance_class" {
  description = "RDS instance size. Graviton (t4g) is cheaper than the same-sized t3."
  type        = string
  default     = "db.t4g.small"
}

variable "db_allocated_storage" {
  description = "Starting storage in GB. 20 GB is the RDS minimum for gp3."
  type        = number
  default     = 20

  validation {
    condition     = var.db_allocated_storage >= 20
    error_message = "RDS gp3 storage must be at least 20 GB."
  }
}

variable "db_max_allocated_storage" {
  description = "Storage autoscaling ceiling in GB. RDS grows storage up to this when it runs low."
  type        = number
  default     = 50
}


# ---------- Step 5: Compute ----------

variable "instance_types" {
  description = <<-EOT
    App server types in priority order (cheapest first). The ASG launches the first one with
    capacity in each AZ. Graviton (arm64) and Intel/AMD (x86_64) types can be mixed: each
    gets the matching AMI automatically. More types = less chance of capacity errors.
  EOT
  type        = list(string)
  default     = ["t4g.micro", "t3a.micro", "t3.micro", "t4g.small"]

  validation {
    condition     = length(var.instance_types) > 0
    error_message = "instance_types needs at least one instance type."
  }
}

variable "node_version" {
  description = "Node.js major version from the AL2023 repos (installs nodejs<N> and nodejs<N>-npm)"
  type        = number
  default     = 24
}

variable "app_repo_url" {
  type    = string
  default = "https://github.com/FrizDoc/reporter.git"
}

variable "app_git_ref" {
  description = "Initial value of the app-git-ref SSM parameter. After creation the app repo's deploy workflow owns it."
  type        = string
  default     = "main"
}

variable "health_check_path" {
  type    = string
  default = "/health"
}

variable "asg_min_size" {
  description = "Minimum instances. 2 = one per AZ, so losing an AZ doesn't take the app down."
  type        = number
  default     = 2
}

variable "asg_max_size" {
  type    = number
  default = 4
}

variable "cpu_target_percent" {
  description = "Average CPU the ASG scales to hold"
  type        = number
  default     = 50
}


# ---------- Step 7: Edge ----------

variable "waf_rate_limit" {
  description = "Max requests one IP may send in any 5-minute window before WAF blocks it"
  type        = number
  default     = 1000

  validation {
    condition     = var.waf_rate_limit >= 10
    error_message = "WAF rate limits must be at least 10."
  }
}


# ---------- Step 8: Observability ----------

variable "alarm_email" {
  description = "Email that receives CloudWatch alarm notifications (set in terraform.tfvars, which is gitignored)"
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alarm_email))
    error_message = "alarm_email must be an email address."
  }
}


# ---------- Step 9: CI/CD ----------

variable "github_owner" {
  type    = string
  default = "FrizDoc"
}

variable "infra_repo" {
  description = "GitHub repo holding this Terraform code (plan on PRs, apply on main)"
  type        = string
  default     = "three-tier-iac"
}

variable "github_owner_id" {
  description = "Numeric GitHub user/org ID (gh api users/OWNER --jq .id), part of the OIDC subject"
  type        = number
  default     = 49214167
}

variable "infra_repo_id" {
  description = "Numeric repo ID (gh api repos/OWNER/REPO --jq .id), part of the OIDC subject"
  type        = number
  default     = 1490020693
}

variable "app_repo_id" {
  type    = number
  default = 1489850754
}

variable "app_repo" {
  description = "GitHub repo of the app (deploys on pushes to main)"
  type        = string
  default     = "reporter"
}
