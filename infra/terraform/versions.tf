terraform {
  # 1.11+ for ephemeral resources and write-only attributes, which keep the
  # generated database passwords out of state entirely.
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.81"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }

  # Created by infra/terraform/bootstrap. Entra ID auth only (the account has
  # no shared keys); the backend locks state with a blob lease per operation.
  backend "azurerm" {
    resource_group_name  = "rg-journal-tfstate"
    storage_account_name = "stjournaltf73bf91"
    container_name       = "tfstate"
    key                  = "journal-dev.tfstate"
    use_azuread_auth     = true
  }
}

provider "azurerm" {
  subscription_id = var.subscription_id

  features {
    key_vault {
      # Keep a destroyed vault recoverable for its soft-delete window.
      purge_soft_delete_on_destroy = false
    }
    resource_group {
      # Refuse to delete a group that still holds resources Terraform doesn't
      # know about (for example something created by hand in the portal).
      prevent_deletion_if_contains_resources = true
    }
  }
}
