variable "subscription_id" {
  description = "Azure subscription to deploy into."
  type        = string
}

variable "location" {
  description = "Azure region for every resource."
  type        = string
  default     = "centralus"
}

variable "project" {
  description = "Short project name used in resource names."
  type        = string
  default     = "journal"
}

variable "environment" {
  description = "Environment name used in resource names."
  type        = string
  default     = "dev"
}

variable "budget_email" {
  description = "Address that receives budget alerts."
  type        = string
}

variable "alert_email" {
  description = "Address that receives monitoring alerts. Defaults to budget_email."
  type        = string
  default     = null
}

variable "budget_amount" {
  description = "Monthly budget in USD for this project's two resource groups (the main group and the AKS node group)."
  type        = number
  default     = 75
}

variable "github_oidc_subject_prefix" {
  description = <<-EOT
    Start of the OIDC subject GitHub Actions presents for this repository.
    The repo uses immutable subjects (owner and repo IDs), so this is not
    simply repo:<owner>/<repo>. Check with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub
  EOT
  type        = string
  default     = "repo:briansalazar-tech@76605767/journal-starter@1398762610"
}

variable "github_environment" {
  description = "GitHub environment the deploy job runs in. Jobs that declare an environment present an environment subject instead of a branch subject."
  type        = string
  default     = "production"
}

variable "aks_node_size" {
  description = "VM size of the single system node pool."
  type        = string
  default     = "Standard_B2s" # 2 vCPU, 4 GiB: the smallest size AKS accepts for a system pool
}

variable "aks_node_count" {
  description = "Number of nodes."
  type        = number
  default     = 1
}

variable "k8s_namespace" {
  description = "Namespace the API runs in."
  type        = string
  default     = "journal"
}

variable "secrets_version" {
  description = <<-EOT
    Generation of the PostgreSQL passwords. They are ephemeral (never stored in
    state) and written only when this number changes; bump it to rotate both
    passwords, then re-run the schema Job so the app role picks up the new one.
  EOT
  type        = number
  default     = 1
}
