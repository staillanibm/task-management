variable "subscription_id" {
  description = "Azure subscription to deploy to"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group, created and deleted by this configuration"
  type        = string
  default     = "rg-tasks"
}

variable "location" {
  description = "Azure region of all the resources. Some subscriptions cannot create a B1ms PostgreSQL in francecentral (SkuNotAvailable)"
  type        = string
  default     = "westeurope"
}

variable "basic_auth_username" {
  description = "Administrator of the API. Its password is generated"
  type        = string
  default     = "admin"
}

variable "min_replicas" {
  description = "Replicas of the API without traffic. 0: no compute cost, but a slow first request (about 50 s)"
  type        = number
  default     = 1
}

variable "max_replicas" {
  description = "Replicas of the API under load"
  type        = number
  default     = 1

  validation {
    condition     = var.max_replicas >= 1 && var.max_replicas >= var.min_replicas
    error_message = "max_replicas must be at least 1, and at least min_replicas."
  }
}

variable "postgres_sku" {
  description = "Size of PostgreSQL: B_Standard_B1ms (1 vCore, 2 GiB), B_Standard_B2s (2 vCores, 4 GiB), GP_Standard_D2ds_v5 (2 vCores, 8 GiB)..."
  type        = string
  default     = "B_Standard_B1ms"
}

variable "postgres_storage_gb" {
  description = "Disk of PostgreSQL. It can grow, never shrink"
  type        = number
  default     = 32

  validation {
    condition     = contains([32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384], var.postgres_storage_gb)
    error_message = "postgres_storage_gb must be a power of 2, from 32 to 16384."
  }
}

variable "redirect_uri" {
  description = "Where Entra ID sends the code after the login. Nothing listens there: get_token.py reads the redirection"
  type        = string
  default     = "http://localhost:8400/callback"
}
