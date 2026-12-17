# AKS: one small node, Entra ID sign-in with Azure RBAC and no local admin
# account, workload identity, and the Key Vault CSI driver.

resource "azurerm_kubernetes_cluster" "main" {
  name                = local.aks
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  dns_prefix          = local.aks
  node_resource_group = local.node_rg
  sku_tier            = "Free"

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks.id]
  }

  default_node_pool {
    name                        = "system"
    vm_size                     = var.aks_node_size
    node_count                  = var.aks_node_count
    os_disk_type                = "Managed"
    os_disk_size_gb             = 32 # Premium P4, ~$5/month; the 128 GB default is ~$19
    vnet_subnet_id              = azurerm_subnet.aks.id
    temporary_name_for_rotation = "systemtmp"

    upgrade_settings {
      max_surge = "10%"
    }
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    pod_cidr            = "10.244.0.0/16"
    service_cidr        = "10.0.0.0/16"
    dns_service_ip      = "10.0.0.10"
    load_balancer_sku   = "standard"
    outbound_type       = "loadBalancer"
  }

  # Sign-in through Entra ID, authorization through Azure RBAC role
  # assignments (identities.tf), no local admin account to fall back on.
  local_account_disabled            = true
  role_based_access_control_enabled = true
  azure_active_directory_role_based_access_control {
    tenant_id          = data.azurerm_client_config.current.tenant_id
    azure_rbac_enabled = true
  }

  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  key_vault_secrets_provider {
    secret_rotation_enabled = true
  }

  tags = local.tags

  depends_on = [
    azurerm_role_assignment.aks_network_subnet,
    azurerm_subnet_network_security_group_association.aks,
  ]
}
