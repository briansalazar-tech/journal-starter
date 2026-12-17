# One VNet, two subnets:
#   snet-aks  10.20.4.0/24  AKS nodes (pods use an overlay range, so only node IPs live here)
#   snet-db   10.20.1.0/28  PostgreSQL, delegated, no public endpoint
#
# Azure's default NSG rules already deny inbound internet traffic and allow
# traffic within the VNet; the rules below open the one public entry point and
# narrow "within the VNet" to exactly the flow the database needs.

resource "azurerm_virtual_network" "main" {
  name                = "vnet-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  address_space       = ["10.20.0.0/16"]
  tags                = local.tags
}

# ---- AKS --------------------------------------------------------------------

resource "azurerm_network_security_group" "aks" {
  name                = "nsg-${local.name}-aks"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# The Gateway's public entry point: 443 for the API, 80 for the Let's Encrypt
# HTTP-01 challenge and the redirect to HTTPS. The destination is "*" because
# the load balancer keeps its own public IP as the packet's destination.
resource "azurerm_network_security_rule" "aks_web_from_internet" {
  name                        = "Allow-Web-From-Internet"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.aks.name
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_address_prefix       = "Internet"
  source_port_range           = "*"
  destination_address_prefix  = "*"
  destination_port_ranges     = ["80", "443"]
}

resource "azurerm_subnet" "aks" {
  name                 = "snet-aks"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.4.0/24"]

  # Nodes reach ACR, Entra ID and the AI provider through the cluster's
  # load balancer; be explicit as Azure moves new subnets to private-by-default.
  default_outbound_access_enabled = true
}

resource "azurerm_subnet_network_security_group_association" "aks" {
  subnet_id                 = azurerm_subnet.aks.id
  network_security_group_id = azurerm_network_security_group.aks.id
}

# Static public IP for the Gateway, created here rather than by Kubernetes so
# its DNS name (the production URL) exists before anything is deployed and
# survives redeploys of the gateway controller.
resource "azurerm_public_ip" "gateway" {
  name                = "pip-${local.name}-gateway"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Standard"
  allocation_method   = "Static"
  domain_name_label   = local.dns_label
  tags                = local.tags
}

# ---- Database ---------------------------------------------------------------

resource "azurerm_network_security_group" "db" {
  name                = "nsg-${local.name}-db"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

locals {
  db_rules = {
    # With CNI Overlay, pod traffic leaving for the VNet carries its node's IP,
    # so the AKS subnet is the right source for "the API".
    Allow-Postgres-From-AKS = { priority = 100, access = "Allow", protocol = "Tcp", source = "10.20.4.0/24", destination = "10.20.1.0/28", port = "5432" }
    # The server's own nodes talk to each other inside the subnet.
    Allow-Within-Db-Subnet = { priority = 120, access = "Allow", protocol = "*", source = "10.20.1.0/28", destination = "10.20.1.0/28", port = "*" }
    # The VirtualNetwork tag includes Azure's platform address, so allow the
    # load balancer explicitly before the broad deny.
    Allow-AzureLoadBalancer = { priority = 130, access = "Allow", protocol = "*", source = "AzureLoadBalancer", destination = "*", port = "*" }
    Deny-Other-VNet-Inbound = { priority = 4000, access = "Deny", protocol = "*", source = "VirtualNetwork", destination = "*", port = "*" }
  }
}

resource "azurerm_network_security_rule" "db" {
  for_each = local.db_rules

  name                        = each.key
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.db.name
  priority                    = each.value.priority
  direction                   = "Inbound"
  access                      = each.value.access
  protocol                    = each.value.protocol
  source_address_prefix       = each.value.source
  source_port_range           = "*"
  destination_address_prefix  = each.value.destination
  destination_port_range      = each.value.port
}

resource "azurerm_subnet" "db" {
  name                            = "snet-db"
  resource_group_name             = azurerm_resource_group.main.name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["10.20.1.0/28"]
  default_outbound_access_enabled = true # backups to Azure Storage

  # Azure adds this endpoint for the server's backups and WAL archiving;
  # declare it so Terraform doesn't try to take it away on every apply.
  service_endpoints = ["Microsoft.Storage"]

  delegation {
    name = "postgres"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet_network_security_group_association" "db" {
  subnet_id                 = azurerm_subnet.db.id
  network_security_group_id = azurerm_network_security_group.db.id
}

# The server's name resolves to its private IP only inside this VNet.
resource "azurerm_private_dns_zone" "postgres" {
  name                = "${local.name}.private.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  name                  = "link-${azurerm_virtual_network.main.name}"
  resource_group_name   = azurerm_resource_group.main.name
  private_dns_zone_name = azurerm_private_dns_zone.postgres.name
  virtual_network_id    = azurerm_virtual_network.main.id
  registration_enabled  = false
  tags                  = local.tags
}
