variable "location" {
  description = "Azure region for the state storage account."
  type        = string
  default     = "centralus"
}

variable "project" {
  description = "Short project name used in resource names."
  type        = string
  default     = "journal"
}

variable "state_readers_writers" {
  description = <<-EOT
    Extra Entra ID object IDs (users, groups or managed identities) that may
    read and write state, for example a CI identity. The identity running
    this configuration is always included.
  EOT
  type        = set(string)
  default     = []
}
