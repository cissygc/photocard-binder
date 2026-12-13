# Applied once by the owner, before any other resource exists.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 6.0" }
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" }
  }
  # Remote state. The very first apply uses a local override, see README.
  backend "azurerm" {
    resource_group_name = "rg-photocards-ops"
    container_name      = "tfstate"
    key                 = "budgets.tfstate"
    use_azuread_auth    = true
    # storage_account_name is passed with -backend-config
  }
}

provider "aws" {
  region = "eu-north-1"
}

provider "azurerm" {
  features {}
  subscription_id                 = var.azure_subscription_id
  resource_provider_registrations = "none"
}

variable "azure_subscription_id" { type = string }
variable "alert_email" { type = string }

resource "aws_budgets_budget" "monthly" {
  name         = "photocards-monthly"
  budget_type  = "COST"
  limit_amount = "5"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [50, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}

resource "azurerm_consumption_budget_subscription" "monthly" {
  name            = "photocards-monthly"
  subscription_id = "/subscriptions/${var.azure_subscription_id}"
  amount          = 5
  time_grain      = "Monthly"

  time_period {
    start_date = "2026-12-01T00:00:00Z"
  }

  dynamic "notification" {
    for_each = [50, 100]
    content {
      operator       = "GreaterThan"
      threshold      = notification.value
      contact_emails = [var.alert_email]
    }
  }
}
