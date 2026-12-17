# Private PostgreSQL Flexible Server: VNet-integrated in snet-db, no public
# endpoint, reachable only from the AKS subnet (see network.tf).
#
# Passwords are ephemeral: generated during apply, written to the server and
# to Key Vault through write-only attributes, and never stored in state or
# plan files. They are (re)written only when var.secrets_version changes.

ephemeral "random_password" "pg_admin" {
  length      = 32
  special     = true
  min_lower   = 1
  min_upper   = 1
  min_numeric = 1
  min_special = 1
  # URL-safe, so no escaping is ever needed.
  override_special = "-_.~"
}

ephemeral "random_password" "pg_app" {
  length           = 32
  special          = true
  min_lower        = 1
  min_upper        = 1
  min_numeric      = 1
  min_special      = 1
  override_special = "-_.~"
}

resource "azurerm_postgresql_flexible_server" "main" {
  name                = local.pg_server
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  version    = "17"
  sku_name   = "B_Standard_B1ms" # Burstable, 1 vCore, 2 GiB, ~$12/month
  storage_mb = 32768             # smallest size

  auto_grow_enabled            = false
  backup_retention_days        = 7
  geo_redundant_backup_enabled = false

  delegated_subnet_id           = azurerm_subnet.db.id
  private_dns_zone_id           = azurerm_private_dns_zone.postgres.id
  public_network_access_enabled = false

  administrator_login               = local.pg_admin
  administrator_password_wo         = ephemeral.random_password.pg_admin.result
  administrator_password_wo_version = var.secrets_version

  authentication {
    password_auth_enabled         = true
    active_directory_auth_enabled = false
  }

  tags = local.tags

  lifecycle {
    # Azure picks a zone with capacity; don't try to move the server later.
    ignore_changes = [zone]
  }

  depends_on = [
    azurerm_private_dns_zone_virtual_network_link.postgres,
    azurerm_subnet_network_security_group_association.db,
  ]
}

resource "azurerm_postgresql_flexible_server_database" "journal" {
  name      = local.pg_database
  server_id = azurerm_postgresql_flexible_server.main.id
  charset   = "UTF8"
  collation = "en_US.utf8"

  lifecycle {
    prevent_destroy = true
  }
}
