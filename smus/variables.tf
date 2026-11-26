variable "aws_region" {
  description = "Must match the lakehouse stack's region."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Same prefix as the lakehouse stack."
  type        = string
  default     = "nyctaxi-lake"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "lakehouse_state_path" {
  description = "Path to the lakehouse stack's local state. Switch the terraform_remote_state block to the s3 backend once you move state remotely."
  type        = string
  default     = "../terraform.tfstate"
}

variable "vpc_id" {
  description = "VPC for project compute. Null = the default VPC."
  type        = string
  default     = null
}

variable "subnet_ids" {
  description = "Subnets for project compute (2+ AZs). Null = default-VPC subnets in var.availability_zones."
  type        = list(string)
  default     = null
}

variable "availability_zones" {
  description = "AZs to pick default-VPC subnets from. Some AZs (e.g. us-east-1e) lack capacity for SageMaker/Redshift."
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "enable_redshift_serverless" {
  description = "Add an on-demand Redshift Serverless environment to the project profile. Members can create it from the project; it is not provisioned up front."
  type        = bool
  default     = false
}

variable "extra_project_owners" {
  description = "Additional IAM user/role ARNs to add as project owners (the Terraform caller becomes an owner automatically as the project creator)."
  type        = list(string)
  default     = []
}
