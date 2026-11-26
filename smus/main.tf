# SageMaker Unified Studio on top of the NYC taxi lakehouse.
#
#   IAM-based domain (no IAM Identity Center)
#     └─ blueprints: Tooling (added by the domain module), DataLake, [RedshiftServerless]
#        └─ project profile "Lakehouse SQL"
#           └─ project "nyc-taxi-analytics": project role gets read access to our S3 Tables
#
# This is a separate stack because a domain is long-lived and account-scoped. Destroying the
# sample pipeline must not take the domain with it.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Resolves an assumed-role session to its underlying role ARN (or returns the IAM user ARN).
data "aws_iam_session_context" "caller" {
  arn = data.aws_caller_identity.current.arn
}

data "terraform_remote_state" "lakehouse" {
  backend = "local"
  config = {
    path = var.lakehouse_state_path
  }
}

data "aws_vpc" "default" {
  count   = var.vpc_id == null ? 1 : 0
  default = true
}

data "aws_subnets" "default" {
  count = var.subnet_ids == null ? 1 : 0
  filter {
    name   = "vpc-id"
    values = [local.vpc_id]
  }
  filter {
    name   = "availability-zone"
    values = var.availability_zones
  }
}

locals {
  name       = "${var.project_name}-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  vpc_id     = var.vpc_id != null ? var.vpc_id : data.aws_vpc.default[0].id
  subnet_ids = var.subnet_ids != null ? var.subnet_ids : data.aws_subnets.default[0].ids

  lake              = data.terraform_remote_state.lakehouse.outputs
  table_bucket_arn  = local.lake.table_bucket_arn
  table_bucket_name = split("/", local.table_bucket_arn)[1]

  # DataZone makes the project's creator (the Terraform caller) an owner automatically, and
  # adding them again fails with "User is already in the project". Only extra owners are added.
  caller_arn  = data.aws_iam_session_context.caller.issuer_arn
  extra_owner = [for a in var.extra_project_owners : a if a != local.caller_arn]
  owners      = concat([local.caller_arn], local.extra_owner)
  iam_users   = [for a in local.extra_owner : a if can(regex(":user/", a))]
  iam_roles   = [for a in local.extra_owner : a if can(regex(":role/", a))]

  blueprints = merge(
    {
      data_lake = { blueprint_name = "DataLake" }
    },
    var.enable_redshift_serverless ? {
      redshift_serverless = { blueprint_name = "RedshiftServerless" }
    } : {},
  )

  profile_environments = merge(
    {
      # Gives the project its own Glue database + Athena workgroup/connection, and the
      # project's query editor uses that connection.
      "Lakehouse Database" = {
        blueprint       = "DataLake"
        description     = "Glue database and Athena connection for the project"
        deployment_mode = "ON_CREATE"
        parameter_overrides = {
          "glueDbName" = { value = "nyc_taxi_sandbox", is_editable = true }
        }
      }
    },
    var.enable_redshift_serverless ? {
      "OnDemand Redshift Serverless" = {
        blueprint       = "RedshiftServerless"
        description     = "Redshift Serverless workgroup, created on demand by project members"
        deployment_mode = "ON_DEMAND"
        parameter_overrides = {
          "redshiftDbName"        = { value = "dev", is_editable = true }
          "redshiftBaseCapacity"  = { value = "8", is_editable = true }
          "redshiftMaxCapacity"   = { value = "32", is_editable = true }
          "redshiftWorkgroupName" = { value = "nyc-taxi", is_editable = true }
          "connectionName"        = { value = "redshift.serverless", is_editable = true }
          "connectToRMSCatalog"   = { value = "false", is_editable = false }
        }
      }
    } : {},
  )
}

# ---------------------------------------------------------------- lakehouse access for project roles
# SMUS project roles carry the AWS-managed permissions boundary
# SageMakerStudioProjectUserRolePermissionsBoundary. It allows no s3tables:* actions and only
# Lake Formation-governed Glue access. Project roles therefore read S3 Tables through Lake
# Formation grants, not IAM policies. Also, `user_role_policy_arns` on the domain module
# REPLACES the default project policy, and the provisioning role may only attach AWS-managed
# policies, so we leave it unset.

# ---------------------------------------------------------------- domain
module "domain" {
  source = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git?ref=v0.2.1"

  domain_name = local.name
  description = "SageMaker Unified Studio for the ${local.name} lakehouse"
  vpc_id      = local.vpc_id
  subnet_ids  = local.subnet_ids
  enable_sso  = false # IAM-based domain: sign in with IAM users/roles from the AWS console
}

module "blueprints" {
  source   = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git//modules/blueprint?ref=v0.2.1"
  for_each = local.blueprints

  domain_id      = module.domain.domain_id
  blueprint_name = each.value.blueprint_name

  regional_parameters = {
    (local.region) = {
      vpc_id     = local.vpc_id
      subnet_ids = local.subnet_ids
      s3_uri     = "s3://${module.domain.s3_bucket_name}"
    }
  }

  manage_access_role_arn = module.domain.manage_access_role_arn
  provisioning_role_arn  = module.domain.provisioning_role_arn
}

module "project_profile" {
  source = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git//modules/project-profile?ref=v0.2.1"

  domain_id   = module.domain.domain_id
  name        = "Lakehouse SQL"
  description = "SQL analytics on the NYC taxi S3 Tables lakehouse (Athena${var.enable_redshift_serverless ? ", Redshift Serverless" : ""})"

  blueprints             = local.profile_environments
  blueprint_dependencies = [for bp in module.blueprints : bp.entity_id]

  depends_on = [module.blueprints]
}

module "create_project_grant" {
  source = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git//modules/policy-grant-create-project?ref=v0.2.1"

  domain_id           = module.domain.domain_id
  domain_unit_id      = module.domain.domain_root_unit_id
  project_profile_ids = [module.project_profile.project_profile_id]
  all_users           = true
}

module "project" {
  source = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git//modules/project?ref=v0.2.1"

  domain_id           = module.domain.domain_id
  project_name        = "nyc-taxi-analytics"
  project_description = "Explore the curated NYC taxi tables in ${local.table_bucket_name}"
  project_profile_id  = module.project_profile.project_profile_id

  depends_on = [module.create_project_grant, module.domain]
}

module "project_membership" {
  source = "git::https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio.git//modules/project-membership?ref=v0.2.1"

  domain_id  = module.domain.domain_id
  project_id = module.project.project_id
  project_owners = {
    iam_users = local.iam_users
    iam_roles = local.iam_roles
  }
}
