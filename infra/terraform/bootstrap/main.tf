# Remote state backend for infra/terraform.
#
# Protection, layer by layer:
#   - its own resource group, so tearing down the app's group never takes the
#     state with it
#   - a CanNotDelete lock on the account
#   - no shared keys or SAS: every read and write needs an Entra ID identity
#     holding a data role on the container, and is audited as that identity
#   - no anonymous access, HTTPS only, TLS 1.2 minimum
#   - blob versioning plus 30-day soft delete for blobs and containers, so a
#     bad apply or a deleted state file can be rolled back
#   - state locking is built in: the azurerm backend takes a blob lease for
#     each operation, so two applies can't write at once

data "azurerm_client_config" "current" {}

data "azurerm_subscription" "current" {}

locals {
  # Storage account names are global, 3-24 lowercase letters and digits.
  # Derive a stable suffix from the subscription so the name is unique but
  # the same on every run.
  suffix               = substr(sha1("${data.azurerm_subscription.current.subscription_id}-${var.project}-tfstate"), 0, 6)
  storage_account_name = "st${var.project}tf${local.suffix}"

  tags = {
    project   = var.project
    purpose   = "terraform-state"
    managedBy = "terraform"
  }

  state_principals = setunion(
    [data.azurerm_client_config.current.object_id],
    var.state_readers_writers,
  )
}

resource "azurerm_resource_group" "tfstate" {
  name     = "rg-${var.project}-tfstate"
  location = var.location
  tags     = local.tags
}

resource "azurerm_storage_account" "tfstate" {
  name                = local.storage_account_name
  resource_group_name = azurerm_resource_group.tfstate.name
  location            = azurerm_resource_group.tfstate.location

  account_kind             = "StorageV2"
  account_tier             = "Standard"
  account_replication_type = "LRS" # a few KB of state; versioning covers mistakes

  https_traffic_only_enabled      = true
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  tags = local.tags
}

resource "azurerm_storage_container" "tfstate" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.tfstate.id
  container_access_type = "private"

  # Data-plane role assignments take a minute or two to apply.
  depends_on = [azurerm_role_assignment.state_data]
}

# Account scope (not container) because the container is created through the
# data plane, which needs the role before it exists.
resource "azurerm_role_assignment" "state_data" {
  for_each = local.state_principals

  scope                = azurerm_storage_account.tfstate.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = each.value
}

resource "azurerm_management_lock" "tfstate" {
  name       = "protect-terraform-state"
  scope      = azurerm_storage_account.tfstate.id
  lock_level = "CanNotDelete"
  notes      = "Holds Terraform state. Remove this lock deliberately before deleting."
}
