# Keep these three in sync with the main stack (../terraform.tfvars): the main stack finds the
# repository by its name, <project_name>-<environment>-jobs.

variable "aws_region" {
  description = "AWS region; must be the main stack's region."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Same as the main stack's project_name."
  type        = string
  default     = "nyctaxi-lake"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-32 chars of lowercase letters, digits and hyphens."
  }
}

variable "environment" {
  description = "Same as the main stack's environment."
  type        = string
  default     = "dev"
}

variable "image_retention_count" {
  description = "How many images to keep in the repository; older ones expire."
  type        = number
  default     = 20
}

variable "force_delete" {
  description = "Allow `terraform destroy` to delete the repository while it still holds images. Set false for real use."
  type        = bool
  default     = true
}
