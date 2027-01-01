output "api_url" {
  description = "Address of the API. Its documentation is at /docs"
  value       = "https://${azurerm_container_app.api.ingress[0].fqdn}"
}

output "basic_auth_username" {
  value = var.basic_auth_username
}

output "basic_auth_password" {
  value     = random_password.basic_auth.result
  sensitive = true
}

output "oidc" {
  description = "What a client needs to log in with the authorization code flow"
  value = {
    authorize_url = "https://login.microsoftonline.com/${data.azuread_client_config.current.tenant_id}/oauth2/v2.0/authorize"
    token_url     = "https://login.microsoftonline.com/${data.azuread_client_config.current.tenant_id}/oauth2/v2.0/token"
    client_id     = azuread_application.client.client_id
    redirect_uri  = var.redirect_uri
    scopes        = [for scope in keys(local.scopes) : "${azuread_application_identifier_uri.api.identifier_uri}/${scope}"]
  }
}

output "test_users" {
  value = { for key, user in azuread_user.test : key => user.user_principal_name }
}

output "test_user_passwords" {
  value     = { for key, password in random_password.test_user : key => password.result }
  sensitive = true
}
