# Key Vault in RBAC mode. Each identity gets "Key Vault Secrets User" on only
# the secrets it reads (see identities.tf), never on the whole vault.

resource "azurerm_key_vault" "main" {
  name                       = local.key_vault
  resource_group_name        = azurerm_resource_group.main.name
  location                   = azurerm_resource_group.main.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  soft_delete_retention_days = 7 # minimum; frees the name a week after a teardown
  purge_protection_enabled   = false
  tags                       = local.tags
}

# Lets whoever runs Terraform write the secrets below.
resource "azurerm_role_assignment" "me_kv_secrets_officer" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = local.me
}

# Data-plane role assignments take a minute to reach Key Vault.
resource "time_sleep" "kv_rbac" {
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.me_kv_secrets_officer]
}

resource "azurerm_key_vault_secret" "pg_admin_password" {
  name             = "pg-admin-password"
  key_vault_id     = azurerm_key_vault.main.id
  value_wo         = ephemeral.random_password.pg_admin.result
  value_wo_version = var.secrets_version
  content_type     = "password"
  depends_on       = [time_sleep.kv_rbac]
}

resource "azurerm_key_vault_secret" "pg_app_password" {
  name             = "pg-app-password"
  key_vault_id     = azurerm_key_vault.main.id
  value_wo         = ephemeral.random_password.pg_app.result
  value_wo_version = var.secrets_version
  content_type     = "password"
  depends_on       = [time_sleep.kv_rbac]
}

# The app's connection string, as the least-privilege journal_app role that
# the schema Job creates. verify-full checks the server certificate against
# the image's CA bundle and that the host name matches.
resource "azurerm_key_vault_secret" "database_url" {
  name = "database-url"
  value_wo = format(
    "postgresql://%s:%s@%s:5432/%s?sslmode=verify-full&sslrootcert=/etc/ssl/certs/ca-certificates.crt",
    local.pg_app_user,
    ephemeral.random_password.pg_app.result,
    azurerm_postgresql_flexible_server.main.fqdn,
    local.pg_database,
  )
  value_wo_version = var.secrets_version
  key_vault_id     = azurerm_key_vault.main.id
  content_type     = "postgresql-url"
  depends_on       = [time_sleep.kv_rbac]
}

# Placeholder only. Set the real key out of band so it never passes through
# Terraform:
#   az keyvault secret set --vault-name <vault> --name openai-api-key --file <path>
# The value is write-only, so Terraform neither stores nor reads it back and
# won't overwrite your key unless this version number changes.
resource "azurerm_key_vault_secret" "openai_api_key" {
  name             = "openai-api-key"
  key_vault_id     = azurerm_key_vault.main.id
  value_wo         = "set-me-with-az-keyvault-secret-set"
  value_wo_version = 1
  content_type     = "api-key"
  depends_on       = [time_sleep.kv_rbac]

  lifecycle {
    # Each `az keyvault secret set` makes a new version with its own metadata
    # (no content type, a file-encoding tag). The key is managed out of band,
    # so don't fight it over labels.
    ignore_changes = [content_type, tags]
  }
}

resource "azurerm_key_vault_secret" "appinsights_connection_string" {
  name         = "applicationinsights-connection-string"
  key_vault_id = azurerm_key_vault.main.id
  value        = azurerm_application_insights.main.connection_string
  content_type = "connection-string"
  depends_on   = [time_sleep.kv_rbac]
}

# Who read which secret, and when.
resource "azurerm_monitor_diagnostic_setting" "kv_audit" {
  name                       = "kv-audit"
  target_resource_id         = azurerm_key_vault.main.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id

  enabled_log {
    category_group = "audit"
  }
}
