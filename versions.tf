terraform {
  required_version = ">= 1.10" # needed for S3-native state locking

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    bucket       = "frizdoc-reporter-tfstate" # same name as in bootstrap/main.tf
    key          = "three-tier/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true # state lock lives in S3, no DynamoDB table needed
  }
}
