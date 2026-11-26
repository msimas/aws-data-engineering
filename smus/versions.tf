terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = ">= 1.89.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.8.1"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.13.1"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      Stack       = "smus"
      ManagedBy   = "terraform"
    }
  }
}

provider "awscc" {
  region = var.aws_region
}
