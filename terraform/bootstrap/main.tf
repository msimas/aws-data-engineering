# Bootstrap stack: long-lived resources that must exist BEFORE the main stack is applied.
#
# Today that is the ECR repository for the jobs image. Keeping it out of the main stack lets
# you (or CI) build and push an image first and then apply the main stack with its tag, and
# lets `terraform destroy` of the main stack keep the images.
#
#   cd terraform/bootstrap && terraform init && terraform apply     # once
#   ../../container/build.sh "$(terraform output -raw repository_url)" <tag>
#   cd .. && terraform apply -var container_image_tag=<tag>          # main stack

locals {
  repository_name = "${var.project_name}-${var.environment}-jobs"
}

resource "aws_ecr_repository" "jobs" {
  name                 = local.repository_name
  image_tag_mutability = "MUTABLE" # build.sh tags uncommitted builds "<sha>-dirty" and may re-push them
  force_delete         = var.force_delete

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "jobs" {
  repository = aws_ecr_repository.jobs.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the ${var.image_retention_count} most recent images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = var.image_retention_count }
      action       = { type = "expire" }
    }]
  })
}
