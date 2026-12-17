# Identities and who may do what. Every grant is scoped to the narrowest
# resource that works.
#
#   id-journal-dev-aks      AKS control plane: place nodes in snet-aks, attach the Gateway IP
#   kubelet (AKS-managed)   pull images from ACR
#   id-journal-dev-app      the API's pods: read 3 secrets
#   id-journal-dev-dbinit   the schema Job: read the 2 database passwords
#   id-journal-github       CI: push images, deploy into one namespace
#   you                     cluster admin (secrets officer is in keyvault.tf)

# ---- AKS control plane ------------------------------------------------------

resource "azurerm_user_assigned_identity" "aks" {
  name                = "id-${local.name}-aks"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

resource "azurerm_role_assignment" "aks_network_subnet" {
  scope                = azurerm_subnet.aks.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

# The Gateway's LoadBalancer Service uses this IP, which lives outside the
# node resource group, so the control plane needs rights on it.
resource "azurerm_role_assignment" "aks_network_gateway_ip" {
  scope                = azurerm_public_ip.gateway.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

# ---- Nodes pull images ------------------------------------------------------

resource "azurerm_role_assignment" "kubelet_acr_pull" {
  scope                            = azurerm_container_registry.main.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_kubernetes_cluster.main.kubelet_identity[0].object_id
  skip_service_principal_aad_check = true
}

# ---- Workload identities ----------------------------------------------------

locals {
  workload_identities = {
    app = {
      service_account = local.k8s_app_service_account
      secrets = {
        database-url                          = azurerm_key_vault_secret.database_url.resource_versionless_id
        openai-api-key                        = azurerm_key_vault_secret.openai_api_key.resource_versionless_id
        applicationinsights-connection-string = azurerm_key_vault_secret.appinsights_connection_string.resource_versionless_id
      }
    }
    dbinit = {
      service_account = local.k8s_db_init_service_account
      secrets = {
        pg-admin-password = azurerm_key_vault_secret.pg_admin_password.resource_versionless_id
        pg-app-password   = azurerm_key_vault_secret.pg_app_password.resource_versionless_id
      }
    }
  }

  workload_secret_grants = merge([
    for identity, cfg in local.workload_identities : {
      for secret, scope in cfg.secrets : "${identity}/${secret}" => {
        identity = identity
        scope    = scope
      }
    }
  ]...)
}

resource "azurerm_user_assigned_identity" "workload" {
  for_each = local.workload_identities

  name                = "id-${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# Tokens the cluster issues to this ServiceAccount are accepted by Entra ID
# as the identity: no client secret anywhere.
resource "azurerm_federated_identity_credential" "workload" {
  for_each = local.workload_identities

  name                      = "aks-${var.k8s_namespace}-${each.value.service_account}"
  user_assigned_identity_id = azurerm_user_assigned_identity.workload[each.key].id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.main.oidc_issuer_url
  subject                   = "system:serviceaccount:${var.k8s_namespace}:${each.value.service_account}"
}

resource "azurerm_role_assignment" "workload_secrets" {
  for_each = local.workload_secret_grants

  scope                = each.value.scope
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.workload[each.value.identity].principal_id
}

# ---- GitHub Actions ---------------------------------------------------------

resource "azurerm_user_assigned_identity" "github" {
  name                = "id-${var.project}-github"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# GitHub's OIDC subject depends on the job: a job without an environment
# presents the branch ref (build), a job with one presents the environment
# (deploy). Only these two are trusted; pull requests and other branches get
# no Azure access.
resource "azurerm_federated_identity_credential" "github" {
  for_each = {
    main-branch = "${var.github_oidc_subject_prefix}:ref:refs/heads/main"
    environment = "${var.github_oidc_subject_prefix}:environment:${var.github_environment}"
  }

  name                      = "github-${each.key}"
  user_assigned_identity_id = azurerm_user_assigned_identity.github.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = each.value
}

resource "azurerm_role_assignment" "github_acr_push" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPush"
  principal_id         = azurerm_user_assigned_identity.github.principal_id
}

# Download a kubeconfig (no permissions inside the cluster by itself)...
resource "azurerm_role_assignment" "github_aks_user" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service Cluster User Role"
  principal_id         = azurerm_user_assigned_identity.github.principal_id
}

# ...and read/write workloads in the app's namespace only.
resource "azurerm_role_assignment" "github_aks_namespace_writer" {
  scope                = "${azurerm_kubernetes_cluster.main.id}/namespaces/${var.k8s_namespace}"
  role_definition_name = "Azure Kubernetes Service RBAC Writer"
  principal_id         = azurerm_user_assigned_identity.github.principal_id
}

# ---- You --------------------------------------------------------------------

resource "azurerm_role_assignment" "me_aks_admin" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = local.me
}
