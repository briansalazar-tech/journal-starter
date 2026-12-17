data "azurerm_client_config" "current" {}

locals {
  name = "${var.project}-${var.environment}"

  # Stable 5-character suffix for names that must be globally unique. Salted
  # with "tf" so it differs from the old CLI deployment, whose Key Vault name
  # is still reserved while it sits soft-deleted.
  suffix = substr(sha1("${var.subscription_id}-${local.name}-tf"), 0, 5)

  resource_group = "rg-${local.name}"
  node_rg        = "rg-${local.name}-aks-nodes"
  acr            = "acr${var.project}${var.environment}${local.suffix}"
  key_vault      = "kv-${local.name}-${local.suffix}"
  pg_server      = "psql-${local.name}-${local.suffix}"
  aks            = "aks-${local.name}"
  dns_label      = "${local.name}-${local.suffix}"

  pg_database = "career_journal"
  pg_admin    = "journaladmin"
  pg_app_user = "journal_app"

  # Kubernetes ServiceAccounts that sign in to Entra ID through workload identity.
  k8s_app_service_account     = "journal-api"
  k8s_db_init_service_account = "journal-db-init"

  me = data.azurerm_client_config.current.object_id

  tags = {
    project   = var.project
    env       = var.environment
    managedBy = "terraform"
  }
}

resource "azurerm_resource_group" "main" {
  name     = local.resource_group
  location = var.location
  tags     = local.tags
}
