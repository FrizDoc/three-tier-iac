provider "aws" {
  region = var.aws_region

  # Applied to every resource automatically - no need for tags blocks everywhere
  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

# CloudFront is a global service whose WAF web ACLs (scope CLOUDFRONT) must live in us-east-1
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
