# One-time stack, applied by the owner, not by the pipeline.
# It creates what the pipeline itself needs: remote state, OIDC trust and the
# Entra app registrations (a CI identity cannot create those in a university tenant).
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 6.0" }
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" }
    azuread = { source = "hashicorp/azuread", version = "~> 3.0" }
    random  = { source = "hashicorp/random", version = "~> 3.6" }
  }
  # Remote state. The very first apply uses a local override, see README.
  backend "azurerm" {
    resource_group_name = "rg-photocards-ops"
    container_name      = "tfstate"
    key                 = "bootstrap.tfstate"
    use_azuread_auth    = true
    # storage_account_name is passed with -backend-config
  }
}

provider "azurerm" {
  features {}
  subscription_id                 = var.azure_subscription_id
  resource_provider_registrations = "none"
  resource_providers_to_register = [
    "Microsoft.App", "Microsoft.DocumentDB", "Microsoft.Insights", "Microsoft.KeyVault",
    "Microsoft.ManagedIdentity", "Microsoft.OperationalInsights", "Microsoft.Storage", "Microsoft.Web",
  ]
}

provider "azuread" {}

provider "aws" {
  region = var.aws_region
}

variable "azure_subscription_id" { type = string }
variable "location" {
  type    = string
  default = "germanywestcentral"
}
variable "aws_region" {
  type    = string
  default = "eu-north-1"
}
variable "github_subject_prefix" {
  type        = string
  description = "OIDC subject prefix of the repository, e.g. repo:owner/name"
}
variable "redirect_uris" {
  type        = list(string)
  description = "Front end URLs allowed as sign-in redirect (add the Azure URL after the first deploy)"
  default     = ["http://localhost:5173/"]
}

data "azurerm_client_config" "me" {}
data "azuread_client_config" "me" {}
data "aws_caller_identity" "me" {}

resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

# ---------- Azure: resource groups and Terraform state ----------
resource "azurerm_resource_group" "app" {
  name     = "rg-photocards"
  location = var.location
}

resource "azurerm_resource_group" "ops" {
  name     = "rg-photocards-ops"
  location = var.location
}

resource "azurerm_storage_account" "state" {
  name                            = "pctfstate${random_string.suffix.result}"
  resource_group_name             = azurerm_resource_group.ops.name
  location                        = var.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  allow_nested_items_to_be_public = false
  min_tls_version                 = "TLS1_2"
}

resource "azurerm_storage_container" "state" {
  name               = "tfstate"
  storage_account_id = azurerm_storage_account.state.id
}

# ---------- Azure: identity used by GitHub Actions (OIDC, no secret) ----------
resource "azurerm_user_assigned_identity" "ci" {
  name                = "id-photocards-ci"
  resource_group_name = azurerm_resource_group.ops.name
  location            = var.location
}

resource "azurerm_federated_identity_credential" "ci" {
  for_each = {
    main = "${var.github_subject_prefix}:ref:refs/heads/main"
    pr   = "${var.github_subject_prefix}:pull_request"
  }
  name                = "github-${each.key}"
  resource_group_name = azurerm_resource_group.ops.name
  parent_id           = azurerm_user_assigned_identity.ci.id
  issuer              = "https://token.actions.githubusercontent.com"
  audience            = ["api://AzureADTokenExchange"]
  subject             = each.value
}

locals {
  deployers = {
    ci = azurerm_user_assigned_identity.ci.principal_id
    me = data.azurerm_client_config.me.object_id
  }
  app_roles = ["Key Vault Secrets Officer", "Storage Blob Data Contributor"]
  grants    = { for pair in setproduct(keys(local.deployers), local.app_roles) : "${pair[0]}-${pair[1]}" => pair }
}

resource "azurerm_role_assignment" "ci_owner" {
  scope                = azurerm_resource_group.app.id
  role_definition_name = "Owner"
  principal_id         = azurerm_user_assigned_identity.ci.principal_id
}

resource "azurerm_role_assignment" "data" {
  for_each             = local.grants
  scope                = azurerm_resource_group.app.id
  role_definition_name = each.value[1]
  principal_id         = local.deployers[each.value[0]]
}

resource "azurerm_role_assignment" "state" {
  for_each             = local.deployers
  scope                = azurerm_storage_account.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = each.value
}

# ---------- Entra ID app registrations ----------
resource "random_uuid" "scope" {}

resource "azuread_application" "api" {
  display_name     = "photocards-api"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.me.object_id]

  api {
    requested_access_token_version = 2

    oauth2_permission_scope {
      id                         = random_uuid.scope.result
      value                      = "access_as_user"
      type                       = "User"
      admin_consent_display_name = "Access the photocard binder"
      admin_consent_description  = "Manage the signed-in user's photocards"
      user_consent_display_name  = "Access your photocard binder"
      user_consent_description   = "Manage your photocards"
    }
  }

  lifecycle {
    ignore_changes = [identifier_uris]
  }
}

resource "azuread_application_identifier_uri" "api" {
  application_id = azuread_application.api.id
  identifier_uri = "api://${azuread_application.api.client_id}"
}

resource "azuread_service_principal" "api" {
  client_id = azuread_application.api.client_id
  owners    = [data.azuread_client_config.me.object_id]
}

resource "azuread_application" "spa" {
  display_name     = "photocards-web"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.me.object_id]

  single_page_application {
    redirect_uris = var.redirect_uris
  }

  required_resource_access {
    resource_app_id = azuread_application.api.client_id
    resource_access {
      id   = random_uuid.scope.result
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "spa" {
  client_id = azuread_application.spa.client_id
  owners    = [data.azuread_client_config.me.object_id]
}

resource "azuread_application_pre_authorized" "spa" {
  application_id       = azuread_application.api.id
  authorized_client_id = azuread_application.spa.client_id
  permission_ids       = [random_uuid.scope.result]
}

# Audience of the token the Azure API presents to AWS.
resource "azuread_application" "aws_federation" {
  display_name     = "photocards-aws-federation"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.me.object_id]

  lifecycle {
    ignore_changes = [identifier_uris]
  }
}

resource "azuread_application_identifier_uri" "aws_federation" {
  application_id = azuread_application.aws_federation.id
  identifier_uri = "api://${azuread_application.aws_federation.client_id}"
}

resource "azuread_service_principal" "aws_federation" {
  client_id = azuread_application.aws_federation.client_id
  owners    = [data.azuread_client_config.me.object_id]
}

# ---------- AWS: state bucket and GitHub OIDC role ----------
resource "aws_s3_bucket" "state" {
  bucket = "photocards-tfstate-${data.aws_caller_identity.me.account_id}"
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "ci" {
  name = "gh-photocards-ci"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = [
            "${var.github_subject_prefix}:ref:refs/heads/main",
            "${var.github_subject_prefix}:pull_request",
          ]
        }
      }
    }]
  })
}

locals {
  account = data.aws_caller_identity.me.account_id
}

resource "aws_iam_role_policy" "ci" {
  name = "deploy-photocards"
  role = aws_iam_role.ci.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "s3:*", Resource = ["arn:aws:s3:::photocards-*", "arn:aws:s3:::photocards-*/*"] },
      { Effect = "Allow", Action = "lambda:*", Resource = "arn:aws:lambda:${var.aws_region}:${local.account}:function:photocards-*" },
      { Effect = "Allow", Action = "secretsmanager:*", Resource = "arn:aws:secretsmanager:${var.aws_region}:${local.account}:secret:photocards-*" },
      { Effect = "Allow", Action = "iam:*", Resource = [
        "arn:aws:iam::${local.account}:role/photocards-*",
        "arn:aws:iam::${local.account}:oidc-provider/sts.windows.net/*",
      ] },
      { Effect = "Allow", Action = "logs:*", Resource = "arn:aws:logs:${var.aws_region}:${local.account}:log-group:/aws/lambda/photocards-*" },
      { Effect = "Allow", Action = ["logs:DescribeLogGroups", "sts:GetCallerIdentity"], Resource = "*" },
    ]
  })
}

# Values to store as GitHub repository variables (none of them is a secret).
output "github_variables" {
  value = {
    AZURE_CLIENT_ID         = azurerm_user_assigned_identity.ci.client_id
    AZURE_TENANT_ID         = data.azurerm_client_config.me.tenant_id
    AZURE_SUBSCRIPTION_ID   = var.azure_subscription_id
    AWS_CI_ROLE_ARN         = aws_iam_role.ci.arn
    AWS_ACCOUNT_ID          = local.account
    API_CLIENT_ID           = azuread_application.api.client_id
    SPA_CLIENT_ID           = azuread_application.spa.client_id
    AWS_FEDERATION_URI      = "api://${azuread_application.aws_federation.client_id}"
    TFSTATE_STORAGE_ACCOUNT = azurerm_storage_account.state.name
    TFSTATE_BUCKET          = aws_s3_bucket.state.bucket
  }
}
