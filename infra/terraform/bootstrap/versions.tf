terraform {
  required_version = ">= 1.9"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }

  # No backend block: this configuration creates the backend, so its own
  # (small) state stays local in terraform.tfstate, which .gitignore excludes.
  # If it is ever lost, `terraform import` the resources back; nothing here
  # holds data of its own.
}

provider "azurerm" {
  features {}

  # The account allows no shared keys (see main.tf), so the provider must use
  # Entra ID for blob data operations such as creating the container.
  storage_use_azuread = true
}
