terraform {
  required_version = ">= 1.10"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" }
    random  = { source = "hashicorp/random", version = "~> 3.6" }
  }
  backend "azurerm" {
    resource_group_name = "rg-photocards-ops"
    container_name      = "tfstate"
    key                 = "azure.tfstate"
    use_azuread_auth    = true
    # storage_account_name is passed with -backend-config
  }
}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy = true
    }
  }
  resource_provider_registrations = "none"
}

variable "api_client_id" { type = string }
variable "spa_client_id" { type = string }
variable "aws_federation_uri" { type = string }
variable "aws_account_id" { type = string }
variable "aws_region" {
  type    = string
  default = "eu-north-1"
}

variable "api_location" {
  type        = string
  default     = "austriaeast"
  description = "The student subscription refuses App Service plans in the other allowed regions"
}

data "azurerm_client_config" "current" {}
data "azurerm_resource_group" "app" { name = "rg-photocards" }

resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

locals {
  rg       = data.azurerm_resource_group.app.name
  location = data.azurerm_resource_group.app.location
  suffix   = random_string.suffix.result

  # Names created by the AWS stack; they are predictable, so there is no circular dependency.
  s3_bucket    = "photocards-${var.aws_account_id}-${var.aws_region}"
  aws_role_arn = "arn:aws:iam::${var.aws_account_id}:role/photocards-api"
}

resource "azurerm_user_assigned_identity" "api" {
  name                = "id-photocards-api"
  resource_group_name = local.rg
  location            = local.location
}

# ---------- Front end: static website ----------
resource "azurerm_storage_account" "web" {
  name                     = "pcweb${local.suffix}"
  resource_group_name      = local.rg
  location                 = local.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  min_tls_version          = "TLS1_2"
}

resource "azurerm_storage_account_static_website" "web" {
  storage_account_id = azurerm_storage_account.web.id
  index_document     = "index.html"
  error_404_document = "index.html"
}

# ---------- Database ----------
resource "azurerm_cosmosdb_account" "db" {
  name                         = "cosmos-photocards-${local.suffix}"
  resource_group_name          = local.rg
  location                     = local.location
  offer_type                   = "Standard"
  kind                         = "GlobalDocumentDB"
  free_tier_enabled            = true
  local_authentication_enabled = false

  consistency_policy {
    consistency_level = "Session"
  }

  geo_location {
    location          = local.location
    failover_priority = 0
  }
}

resource "azurerm_cosmosdb_sql_database" "db" {
  name                = "photocards"
  resource_group_name = local.rg
  account_name        = azurerm_cosmosdb_account.db.name
  throughput          = 400
}

resource "azurerm_cosmosdb_sql_container" "cards" {
  name                = "cards"
  resource_group_name = local.rg
  account_name        = azurerm_cosmosdb_account.db.name
  database_name       = azurerm_cosmosdb_sql_database.db.name
  partition_key_paths = ["/userId"]
}

resource "azurerm_cosmosdb_sql_role_assignment" "api" {
  resource_group_name = local.rg
  account_name        = azurerm_cosmosdb_account.db.name
  role_definition_id  = "${azurerm_cosmosdb_account.db.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id        = azurerm_user_assigned_identity.api.principal_id
  scope               = azurerm_cosmosdb_account.db.id
}

# ---------- Secrets ----------
resource "azurerm_key_vault" "kv" {
  name                       = "kv-photocards-${local.suffix}"
  resource_group_name        = local.rg
  location                   = local.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  soft_delete_retention_days = 7
}

resource "random_password" "callback" {
  length  = 48
  special = false
}

resource "azurerm_key_vault_secret" "callback" {
  name         = "callback-secret"
  value        = random_password.callback.result
  key_vault_id = azurerm_key_vault.kv.id
}

resource "azurerm_role_assignment" "api_secrets" {
  scope                = azurerm_key_vault.kv.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

# ---------- Backend: Azure Functions (Flex Consumption, scales to zero) ----------
resource "azurerm_storage_account" "func" {
  name                            = "pcfunc${local.suffix}"
  resource_group_name             = local.rg
  location                        = var.api_location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  allow_nested_items_to_be_public = false
  min_tls_version                 = "TLS1_2"
}

resource "azurerm_storage_container" "deployments" {
  name               = "deployments"
  storage_account_id = azurerm_storage_account.func.id
}

resource "azurerm_role_assignment" "api_storage" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_log_analytics_workspace" "logs" {
  name                = "log-photocards-${local.suffix}"
  resource_group_name = local.rg
  location            = local.location
  retention_in_days   = 30
  daily_quota_gb      = 0.1
}

resource "azurerm_application_insights" "api" {
  name                = "appi-photocards-${local.suffix}"
  resource_group_name = local.rg
  location            = local.location
  workspace_id        = azurerm_log_analytics_workspace.logs.id
  application_type    = "web"
}

resource "azurerm_service_plan" "api" {
  name                = "plan-photocards-api"
  resource_group_name = local.rg
  location            = var.api_location
  os_type             = "Linux"
  sku_name            = "FC1"
}

resource "azurerm_function_app_flex_consumption" "api" {
  name                = "func-photocards-${local.suffix}"
  resource_group_name = local.rg
  location            = var.api_location
  service_plan_id     = azurerm_service_plan.api.id
  https_only          = true

  storage_container_type            = "blobContainer"
  storage_container_endpoint        = "${azurerm_storage_account.func.primary_blob_endpoint}${azurerm_storage_container.deployments.name}"
  storage_authentication_type       = "UserAssignedIdentity"
  storage_user_assigned_identity_id = azurerm_user_assigned_identity.api.id

  runtime_name           = "python"
  runtime_version        = "3.12"
  maximum_instance_count = 40
  instance_memory_in_mb  = 2048

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.api.id]
  }

  # Only identifiers and URLs here; secrets stay in Key Vault.
  app_settings = {
    AzureWebJobsStorage              = ""
    AzureWebJobsStorage__accountName = azurerm_storage_account.func.name
    AzureWebJobsStorage__credential  = "managedidentity"
    AzureWebJobsStorage__clientId    = azurerm_user_assigned_identity.api.client_id

    IDENTITY_CLIENT_ID   = azurerm_user_assigned_identity.api.client_id
    TENANT_ID            = data.azurerm_client_config.current.tenant_id
    API_CLIENT_ID        = var.api_client_id
    COSMOS_ENDPOINT      = azurerm_cosmosdb_account.db.endpoint
    KEY_VAULT_URL        = azurerm_key_vault.kv.vault_uri
    AWS_REGION_NAME      = var.aws_region
    AWS_ROLE_ARN         = local.aws_role_arn
    AWS_FEDERATION_SCOPE = "${var.aws_federation_uri}/.default"
    S3_BUCKET            = local.s3_bucket
  }

  site_config {
    application_insights_connection_string = azurerm_application_insights.api.connection_string

    cors {
      allowed_origins = [trimsuffix(azurerm_storage_account.web.primary_web_endpoint, "/")]
    }
  }

  depends_on = [azurerm_role_assignment.api_storage]
}

output "tenant_id" { value = data.azurerm_client_config.current.tenant_id }
output "spa_client_id" { value = var.spa_client_id }
output "api_client_id" { value = var.api_client_id }
output "aws_federation_uri" { value = var.aws_federation_uri }
output "api_identity_principal_id" { value = azurerm_user_assigned_identity.api.principal_id }
output "function_app_name" { value = azurerm_function_app_flex_consumption.api.name }
output "api_url" { value = "https://${azurerm_function_app_flex_consumption.api.default_hostname}/api" }
output "web_url" { value = azurerm_storage_account.web.primary_web_endpoint }
output "web_storage_account" { value = azurerm_storage_account.web.name }
output "callback_secret" {
  value     = random_password.callback.result
  sensitive = true
}
