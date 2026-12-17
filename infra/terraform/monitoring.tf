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

# ---- Alerting ---------------------------------------------------------------

# Who hears about problems. The common alert schema gives every alert the same
# email layout and payload, whatever its source.
resource "azurerm_monitor_action_group" "owner" {
  name                = "ag-${local.name}-owner"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = "journal-ops" # max 12 characters; shown in SMS and email
  tags                = local.tags

  email_receiver {
    name                    = "owner"
    email_address           = coalesce(var.alert_email, var.budget_email)
    use_common_alert_schema = true
  }
}

# A problem users feel: the API answering with server errors. Every request
# the API serves is recorded in App Insights by the OpenTelemetry exporter, so
# any 5xx in a 5-minute window fires (severity 1, "Error"). The alert resolves
# itself after a clean window.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "server_errors" {
  name                = "alert-${local.name}-server-errors"
  display_name        = "Journal API is returning server errors"
  description         = "One or more requests to the Journal API returned HTTP 5xx in the last 5 minutes. Check App Insights > Failures, then the request's trace and logs."
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  scopes              = [azurerm_application_insights.main.id]
  severity            = 1

  evaluation_frequency = "PT5M"
  window_duration      = "PT5M"

  criteria {
    query                   = <<-KQL
      requests
      | where toint(resultCode) >= 500
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0

    # One row per failing operation, so the email lists what broke.
    dimension {
      name     = "operation_Name"
      operator = "Include"
      values   = ["*"]
    }

    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  auto_mitigation_enabled = true

  action {
    action_groups = [azurerm_monitor_action_group.owner.id]
  }

  tags = local.tags
}
