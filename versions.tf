terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74" # needs aws_glue_catalog + aws_s3tables_* resources
    }
  }

  # Recommended for anything beyond a sandbox: remote state with native S3 locking.
  # backend "s3" {
  #   bucket       = "my-tf-state-bucket"
  #   key          = "aws-data/nyc-taxi-lakehouse.tfstate"
  #   region       = "us-east-1"
  #   use_lockfile = true
  # }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
