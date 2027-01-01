# Deploy on Azure

Deploys the API on Container Apps, PostgreSQL Flexible Server (B1ms) and a Container Registry, all in the resource group `rg-tasks`.
`terraform.tfvars` sets the region, the replicas of the API and the size of PostgreSQL.

Workstation: `terraform` and `az`. The account needs the role Owner on the subscription, or Contributor and User Access Administrator.

```bash
az login
cp terraform.tfvars.example terraform.tfvars      # then set the subscription
terraform init
terraform apply
```

Azure builds the image during `apply`. A change in `app/`, in `requirements.txt` or in the `Dockerfile` builds and deploys a new one at the next `apply`.

```bash
curl -u "$(terraform output -raw basic_auth_username):$(terraform output -raw basic_auth_password)" "$(terraform output -raw api_url)/tasks"
```

With `min_replicas = 0`, the API costs nothing without traffic, but the first request then takes about 50 seconds.

## Entra ID

`apply` also creates, in the tenant of the az CLI:

- `task-management-api`: the API, with the scopes `tasks:read` and `tasks:write` and the role `tasks-admin`;
- `task-management-client`: a client that logs people in with the authorization code flow and PKCE. It has no secret;
- two test users: `tasks-test-user`, who reaches their own tasks, and `tasks-test-admin`, who has the role and reaches the tasks of everyone.

It needs the rights to create applications and users, and to grant permissions.

```bash
TOKEN=$(./get_token.py user)      # or admin
curl -H "Authorization: Bearer $TOKEN" "$(terraform output -raw api_url)/tasks"
```

`get_token.py` fills in the login page by itself, without a browser. If Entra ID asks for MFA, register each test user
once at https://mysignins.microsoft.com/security-info with another authenticator application, then put its secret in `test_users_totp.json`:
`{"user": "...", "admin": "..."}`. Git ignores this file.

## Delete

`terraform destroy` deletes everything, the data included, and stops the costs.

