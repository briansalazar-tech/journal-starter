resource "azurerm_container_registry" "main" {
  name                = local.acr
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Basic" # ~$5/month, 10 GB included
  admin_enabled       = false   # pushes and pulls use Entra identities only
  tags                = local.tags
}
