resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = 30   # included in the ingestion price
  daily_quota_gb      = 0.15 # ~4.5 GB/month, inside the 5 GB/month free allowance
  tags                = local.tags
}

# Workspace-based: traces, logs and metrics from the API's OpenTelemetry
# exporter land in the workspace above.
resource "azurerm_application_insights" "main" {
  name                = "appi-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  workspace_id        = azurerm_log_analytics_workspace.main.id
  application_type    = "web"
  tags                = local.tags
}
