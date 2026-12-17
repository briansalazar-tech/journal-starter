# One budget across both groups this project spends money in: the main group
# and the node group AKS manages (VM, disk, load balancer, outbound IP).
# Budgets only notify; they never stop anything. Cost data lags 8-24 hours.
#
# Azure rejects any update to a monthly budget whose start date is in an
# earlier month ("Start date ... should not be prior to current month"). To
# change this budget after its first month, replace it instead:
#   terraform apply -replace=azurerm_consumption_budget_subscription.project

resource "azurerm_consumption_budget_subscription" "project" {
  name            = "budget-${local.name}"
  subscription_id = "/subscriptions/${var.subscription_id}"
  amount          = var.budget_amount
  time_grain      = "Monthly"

  time_period {
    start_date = formatdate("YYYY-MM-01'T'00:00:00Z", timestamp())
  }

  filter {
    dimension {
      name   = "ResourceGroupName"
      values = [azurerm_resource_group.main.name, azurerm_kubernetes_cluster.main.node_resource_group]
    }
  }

  dynamic "notification" {
    for_each = {
      actual-50    = { threshold = 50, type = "Actual" }
      actual-80    = { threshold = 80, type = "Actual" }
      actual-100   = { threshold = 100, type = "Actual" }
      forecast-100 = { threshold = 100, type = "Forecasted" }
    }
    content {
      enabled        = true
      operator       = "GreaterThanOrEqualTo"
      threshold      = notification.value.threshold
      threshold_type = notification.value.type
      contact_emails = [var.budget_email]
    }
  }

  lifecycle {
    # The start date is set once, at creation.
    ignore_changes = [time_period]
  }
}
