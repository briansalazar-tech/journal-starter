# Values the Kubernetes manifests and the GitHub workflow need. None are
# secret: client IDs and names identify things but grant nothing on their own.

output "resource_group" {
  value = azurerm_resource_group.main.name
}

output "tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "acr_name" {
  value = azurerm_container_registry.main.name
}

output "acr_login_server" {
  value = azurerm_container_registry.main.login_server
}

output "aks_name" {
  value = azurerm_kubernetes_cluster.main.name
}

output "key_vault_name" {
  value = azurerm_key_vault.main.name
}

output "postgres_fqdn" {
  value = azurerm_postgresql_flexible_server.main.fqdn
}

output "postgres_database" {
  value = local.pg_database
}

output "app_identity_client_id" {
  value = azurerm_user_assigned_identity.workload["app"].client_id
}

output "db_init_identity_client_id" {
  value = azurerm_user_assigned_identity.workload["dbinit"].client_id
}

output "github_client_id" {
  description = "Goes in the AZURE_CLIENT_ID GitHub secret."
  value       = azurerm_user_assigned_identity.github.client_id
}

output "gateway_public_ip_name" {
  value = azurerm_public_ip.gateway.name
}

output "gateway_ip" {
  value = azurerm_public_ip.gateway.ip_address
}

output "production_url" {
  value = "https://${azurerm_public_ip.gateway.fqdn}"
}
