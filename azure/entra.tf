# Entra ID: the application of the API, a client to log in with (authorization code and PKCE), and two test users

data "azuread_client_config" "current" {}

data "azuread_domains" "initial" {
  only_initial = true
}

locals {
  scopes = {
    "tasks:read"  = "Read your tasks"
    "tasks:write" = "Create, change and delete your tasks"
  }
  admin_role = "tasks-admin"

  test_users = {
    user  = { login = "tasks-test-user", name = "Tasks Test User" }
    admin = { login = "tasks-test-admin", name = "Tasks Test Admin" }
  }
}

# --- API: what the tokens are issued for ---

resource "random_uuid" "scope" {
  for_each = local.scopes
}

resource "random_uuid" "admin_role" {}

resource "azuread_application" "api" {
  display_name     = "task-management-api"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  api {
    # With version 1, the issuer and the audience are different
    requested_access_token_version = 2

    dynamic "oauth2_permission_scope" {
      for_each = local.scopes
      content {
        id                         = random_uuid.scope[oauth2_permission_scope.key].result
        value                      = oauth2_permission_scope.key
        type                       = "User"
        admin_consent_display_name = oauth2_permission_scope.value
        admin_consent_description  = oauth2_permission_scope.value
        user_consent_display_name  = oauth2_permission_scope.value
        user_consent_description   = oauth2_permission_scope.value
      }
    }
  }

  app_role {
    id                   = random_uuid.admin_role.result
    value                = local.admin_role
    display_name         = "Tasks administrator"
    description          = "Reach the tasks of everyone"
    allowed_member_types = ["User"]
  }

  # The name of the person, for the field creator
  optional_claims {
    dynamic "access_token" {
      for_each = ["email", "preferred_username", "upn"]
      content {
        name = access_token.value
      }
    }
  }

  lifecycle {
    # Managed by azuread_application_identifier_uri
    ignore_changes = [identifier_uris]
  }
}

resource "azuread_application_identifier_uri" "api" {
  application_id = azuread_application.api.id
  identifier_uri = "api://${azuread_application.api.client_id}"
}

resource "azuread_service_principal" "api" {
  client_id = azuread_application.api.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

# --- Client: authorization code with PKCE, so no secret ---

resource "azuread_application" "client" {
  display_name     = "task-management-client"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  public_client {
    redirect_uris = [var.redirect_uri]
  }

  required_resource_access {
    resource_app_id = azuread_application.api.client_id

    dynamic "resource_access" {
      for_each = random_uuid.scope
      content {
        id   = resource_access.value.result
        type = "Scope"
      }
    }
  }
}

resource "azuread_service_principal" "client" {
  client_id = azuread_application.client.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

# For everyone: no consent screen
resource "azuread_service_principal_delegated_permission_grant" "client" {
  service_principal_object_id          = azuread_service_principal.client.object_id
  resource_service_principal_object_id = azuread_service_principal.api.object_id
  claim_values                         = keys(local.scopes)
}

# --- Test users ---

resource "random_password" "test_user" {
  for_each = local.test_users

  length      = 24
  min_lower   = 1
  min_upper   = 1
  min_numeric = 1
  special     = false
}

resource "azuread_user" "test" {
  for_each = local.test_users

  user_principal_name   = "${each.value.login}@${data.azuread_domains.initial.domains[0].domain_name}"
  display_name          = each.value.name
  password              = random_password.test_user[each.key].result
  force_password_change = false
}

resource "azuread_app_role_assignment" "admin" {
  app_role_id         = azuread_service_principal.api.app_role_ids[local.admin_role]
  principal_object_id = azuread_user.test["admin"].object_id
  resource_object_id  = azuread_service_principal.api.object_id
}
