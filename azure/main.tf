locals {
  source_dir = abspath("${path.module}/..")

  # The tag changes with the sources: a change builds a new image and deploys a new revision
  source_files = concat(
    ["Dockerfile", "requirements.txt"],
    [for file in sort(fileset(local.source_dir, "app/**/*.py")) : file],
  )
  image_tag = substr(sha256(join("", [for file in local.source_files : "${file}:${filesha256("${local.source_dir}/${file}")}"])), 0, 12)
  image     = "${azurerm_container_registry.this.login_server}/task-management:${local.image_tag}"
}

# The names of the registry and of the database server are unique across Azure
resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

resource "azurerm_resource_group" "this" {
  name     = var.resource_group_name
  location = var.location
}

# --- Image ---

resource "azurerm_container_registry" "this" {
  name                = "acrtasks${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  sku                 = "Basic"
  admin_enabled       = false
}

# Built by Azure, for amd64, with the login of the az CLI
resource "terraform_data" "image" {
  triggers_replace = [local.image_tag]

  lifecycle {
    # A new registry is empty, even with the same name
    replace_triggered_by = [azurerm_container_registry.this]
  }

  provisioner "local-exec" {
    working_dir = local.source_dir
    command     = "az acr build --subscription \"$SUBSCRIPTION\" --registry \"$REGISTRY\" --image \"task-management:$TAG\" --build-arg \"VERSION=$TAG\" --platform linux/amd64 ."
    environment = {
      SUBSCRIPTION = var.subscription_id
      REGISTRY     = azurerm_container_registry.this.name
      TAG          = local.image_tag
    }
  }
}

# --- Database ---

resource "random_password" "postgres" {
  length = 32
  # It goes into a URL
  special     = false
  min_lower   = 1
  min_upper   = 1
  min_numeric = 1
}

resource "azurerm_postgresql_flexible_server" "this" {
  # With the region: Azure keeps the name of a server it refused, for this region only
  name                          = "psql-tasks-${var.location}-${random_string.suffix.result}"
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  version                       = "16"
  sku_name                      = var.postgres_sku
  storage_mb                    = var.postgres_storage_gb * 1024
  backup_retention_days         = 7
  administrator_login           = "taskuser"
  administrator_password        = random_password.postgres.result
  public_network_access_enabled = true

  lifecycle {
    # Chosen by Azure
    ignore_changes = [zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "this" {
  name      = "taskdb"
  server_id = azurerm_postgresql_flexible_server.this.id
}

# 0.0.0.0 means "any Azure service", other customers included: only the password and TLS protect the database.
# Fine for test data. Otherwise, use a private network.
resource "azurerm_postgresql_flexible_server_firewall_rule" "azure" {
  name             = "allow-azure-services"
  server_id        = azurerm_postgresql_flexible_server.this.id
  start_ip_address = "0.0.0.0"
  end_ip_address   = "0.0.0.0"
}

# --- API ---

resource "random_password" "basic_auth" {
  length  = 32
  special = false
}

resource "azurerm_user_assigned_identity" "api" {
  name                = "id-tasks-api"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
}

resource "azurerm_role_assignment" "pull" {
  scope                = azurerm_container_registry.this.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_container_app_environment" "this" {
  name                = "cae-tasks"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location

  lifecycle {
    # Azure adds the Consumption profile by itself
    ignore_changes = [workload_profile]
  }
}

resource "azurerm_container_app" "api" {
  name                         = "ca-tasks-api"
  resource_group_name          = azurerm_resource_group.this.name
  container_app_environment_id = azurerm_container_app_environment.this.id
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.api.id]
  }

  registry {
    server   = azurerm_container_registry.this.login_server
    identity = azurerm_user_assigned_identity.api.id
  }

  secret {
    name  = "database-url"
    value = "postgresql://${azurerm_postgresql_flexible_server.this.administrator_login}:${random_password.postgres.result}@${azurerm_postgresql_flexible_server.this.fqdn}:5432/${azurerm_postgresql_flexible_server_database.this.name}?sslmode=require"
  }

  secret {
    name  = "basic-auth-password"
    value = random_password.basic_auth.result
  }

  ingress {
    external_enabled           = true
    target_port                = 8000
    allow_insecure_connections = false

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = var.min_replicas
    max_replicas = var.max_replicas

    container {
      name   = "api"
      image  = local.image
      cpu    = 0.5
      memory = "1Gi"

      env {
        name        = "DATABASE_URL"
        secret_name = "database-url"
      }
      dynamic "env" {
        for_each = {
          JWT_ISSUER        = "https://login.microsoftonline.com/${data.azuread_client_config.current.tenant_id}/v2.0"
          JWT_AUDIENCE      = azuread_application.api.client_id
          JWT_JWK_URL       = "https://login.microsoftonline.com/${data.azuread_client_config.current.tenant_id}/discovery/v2.0/keys"
          JWT_SCOPE_CLAIMS  = "scp"
          JWT_ROLE_CLAIMS   = "roles"
          JWT_SUBJECT_CLAIM = "oid"
          JWT_NAME_CLAIMS   = "email,preferred_username,upn"
          ADMIN_ROLE        = local.admin_role
        }
        content {
          name  = env.key
          value = env.value
        }
      }
      env {
        name  = "BASIC_AUTH_USERNAME"
        value = var.basic_auth_username
      }
      env {
        name        = "BASIC_AUTH_PASSWORD"
        secret_name = "basic-auth-password"
      }

      startup_probe {
        transport               = "HTTP"
        port                    = 8000
        path                    = "/health/live"
        interval_seconds        = 3
        failure_count_threshold = 10
      }
      liveness_probe {
        transport = "HTTP"
        port      = 8000
        path      = "/health/live"
      }
      readiness_probe {
        transport = "HTTP"
        port      = 8000
        path      = "/health/ready"
      }
    }
  }

  # The application creates its tables when it starts
  depends_on = [
    terraform_data.image,
    azurerm_role_assignment.pull,
    azurerm_postgresql_flexible_server_firewall_rule.azure,
  ]
}
