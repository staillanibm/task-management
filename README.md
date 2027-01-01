# Task Management API

A FastAPI-based task management microservice with PostgreSQL database.

## Features

- RESTful API for task management (CRUD operations)
- PostgreSQL database with automatic schema creation
- Docker containerization
- API filtering and pagination
- UUID-based task identification
- Automatic timestamp management

## Project Structure

```
TaskManagement/
├── app/
│   ├── __init__.py
│   ├── main.py           # FastAPI application and endpoints
│   ├── models.py         # SQLAlchemy database models
│   ├── schemas.py        # Pydantic schemas for validation
│   ├── database.py       # Database connection setup
│   └── config.py         # Configuration management
├── db/
│   └── init.sql          # Database initialization script
├── k8s/                  # Kubernetes manifests, with and without a self-service
├── openshift/            # Manifests and Makefile for OpenShift, with its own registry
├── Makefile              # make help
├── Dockerfile            # Container definition for the API
├── docker-compose.yml    # Full stack orchestration
├── requirements.txt      # Python dependencies
├── .env.example          # Example environment variables
└── task-management-api.yaml  # OpenAPI specification
```

## Getting Started

### Prerequisites

- Docker
- Docker Compose

### Running the Application

1. Start the complete stack:
```bash
docker-compose up --build
```

This will:
- Start a PostgreSQL database on port 5432
- Run database migrations automatically
- Start the FastAPI application on port 8000

2. Access the API:
- API Base URL: http://localhost:8000
- Interactive API Documentation: http://localhost:8000/docs
- Alternative API Documentation: http://localhost:8000/redoc

### API Endpoints

- `GET /tasks` - Retrieve a list of tasks (with filtering and pagination)
  - Query parameters: `assignee`, `status`, `pageSize`, `offset`
- `POST /tasks` - Create a new task
- `GET /tasks/{taskId}` - Retrieve a specific task
- `PUT /tasks/{taskId}` - Update a task
- `DELETE /tasks/{taskId}` - Delete a task

### Task Status Values

- `todo` - Task is pending
- `inprogress` - Task is being worked on
- `blocked` - Task is blocked
- `done` - Task is completed
- `cancelled` - Task is cancelled

### Example API Calls

Create a task:
```bash
curl -X POST http://localhost:8000/tasks \
  -H "Content-Type: application/json" \
  -d '{
    "creator": "john.doe@example.com",
    "assignee": "jane.smith@example.com",
    "status": "todo",
    "description": "Implement new feature",
    "targetDate": "2026-01-20T10:00:00"
  }'
```

List tasks:
```bash
curl http://localhost:8000/tasks?status=todo&pageSize=10
```

### Development

To run locally without Docker:

1. Create a virtual environment:
```bash
python -m venv venv
source venv/bin/activate  # On Windows: venv\Scripts\activate
```

2. Install dependencies:
```bash
pip install -r requirements.txt
```

3. Set up environment variables:
```bash
cp .env.example .env
# Edit .env with your local database URL
```

4. Run the application:
```bash
uvicorn app.main:app --reload
```

### Tests

```bash
pip install -r requirements.txt -r requirements-dev.txt
pytest
```

They check the access control with tokens of Keycloak and of Entra ID signed on the spot: no IdP and no database.
The scripts of `tests/` call a running API.

### Stopping the Application

```bash
docker-compose down
```

To remove volumes as well:
```bash
docker-compose down -v
```

## Deploy on Kubernetes

The same commands work with and without the self-service of a platform:

```bash
cp project.env.example project.env && chmod 600 project.env      # then set the values
make image          # then make import for k3s on this machine, or make push for a registry
make deploy         # runs make precheck first
make postcheck      # creates a task, then deletes it
```

Git ignores `project.env`. Workstation: `kubectl`, `flux`, `jq`, `curl`, `make`, and `docker` to build the image.

| | `SELFSERVICE=false` | `SELFSERVICE=true` |
|---|---|---|
| Namespace | Created by `make deploy` | The `Project` `TASKS_NAMESPACE`. `make deploy` creates it if you have the right to, otherwise an administrator does |
| Database | The PostgreSQL of `POSTGRES_*`, which already has this database and this user | Requested with a `Database`. Its user changes every day: the API follows without a restart |
| Administrator of the API | `BASIC_AUTH_*`, in a Secret | The password is generated in Vault, at `<TASKS_NAMESPACE>/app`, with the service account that the self-service gives to the project |
| Tokens | Those of `JWT_*`, if set | Those of `JWT_*`, with the scopes `<project>.tasks:read` and `<project>.tasks:write` of the requested `OidcClient` |
| Address | `TASKS_HOSTNAME`, on a Gateway | The same, but only `<project>.<domain of the projects>` is accepted |

The needs of the cluster are a Gateway if `TASKS_HOSTNAME` is set and, with `SELFSERVICE=true`, a platform that has the types `Project`,
`Database` and `OidcClient` of `selfservice.platform`.

With `SELFSERVICE=true`, a program calls the API with the client id and the client secret of the Secret `tasks-oidc`: it asks for a token
with `grant_type=client_credentials` and `scope=<project>.tasks:read`. A person logs in through
the same client, at an address of `OIDC_REDIRECT_URIS`. To reach the tasks of everyone, a person needs the role `ADMIN_ROLE`: the client has
it, and an administrator gives it in Keycloak (Users > Role mapping > Client roles).

`make destroy CONFIRM=yes` deletes the API. The data, the namespace and the project stay.

On OpenShift, with its internal registry and a Route: `make -C openshift help`.

## Configuration

Environment variables can be configured in `.env` file:

- `DATABASE_URL` - PostgreSQL connection string. Or `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DB`, `POSTGRES_USER` and `POSTGRES_PASSWORD`
- `JWT_SCOPE_PREFIX` - What the scopes start with in the tokens, when several applications share the identity provider
- `DATABASE_DIR` - Takes precedence: a directory with the files `host`, `port`, `database`, `username`, `password`, and `ca.crt` to check the
  server. They are read again for each new connection
- `APP_NAME` - Application name
- `APP_VERSION` - Application version

`GET /health/live` answers when the application runs, `GET /health/ready` when it also reaches the database.

### Authentication

Access control is scope-based. Two scopes are recognized - neither implies the
other, so full access requires both:

- `tasks:read` - read-only calls (`GET /tasks`, `GET /tasks/{taskId}`)
- `tasks:write` - write calls (`POST /tasks`, `PUT /tasks/{taskId}`, `DELETE /tasks/{taskId}`)

Two authentication methods are supported:

**JWT bearer token**, validated against an external IdP (issuer, audience, and
JWKS endpoint are configured per environment, not managed by this API):

- `JWT_ISSUER` - expected `iss` claim
- `JWT_AUDIENCE` - expected `aud` claim
- `JWT_JWK_URL` - JWKS endpoint used to fetch/verify signing keys
- `JWT_CA_FILE` - CA of the JWKS endpoint, for a private authority
- `JWT_ALGORITHMS` - comma-separated allowed signing algorithms (default: `RS256`)
- `JWT_LEEWAY_SECONDS` - clock skew leeway in seconds (default: `0`)

Requests carry `Authorization: Bearer <token>`.

The claims to read are configurable, so that any OpenID Connect IdP works without a change in the code. A dot goes inside an object,
`{audience}` is `JWT_AUDIENCE`, and an empty value means the default one:

| Variable | Default (Keycloak) | Microsoft Entra ID | Use |
|---|---|---|---|
| `JWT_SCOPE_CLAIMS` | `scope,scp` | `scp,roles` | Granted scopes: the first claim present |
| `JWT_ROLE_CLAIMS` | `realm_access.roles,resource_access.{audience}.roles` | `roles` | Roles, of all the claims |
| `JWT_SUBJECT_CLAIM` | `sub` | `oid` | Owner of the tasks |
| `JWT_NAME_CLAIMS` | `email,preferred_username` | the same | Name to show: the first claim present |

Choose `JWT_SUBJECT_CLAIM` before the first task: with another claim, people no longer reach the tasks they created.

For Entra ID, with v2.0 access tokens (`requestedAccessTokenVersion` = 2 in the manifest of the application):

```bash
JWT_ISSUER=https://login.microsoftonline.com/<tenant id>/v2.0
JWT_AUDIENCE=<client id of the API>
JWT_JWK_URL=https://login.microsoftonline.com/<tenant id>/discovery/v2.0/keys
JWT_SCOPE_CLAIMS=scp,roles
JWT_ROLE_CLAIMS=roles
JWT_SUBJECT_CLAIM=oid
```

A token without a user (client credentials) has no `scp`: its permissions are application roles named `tasks:read` and `tasks:write`, in `roles`.

`oid` is the same for all the applications of the tenant, while `sub` changes from one to another. `email` and `preferred_username` are
optional claims, to add to the application.

**HTTP Basic auth**, with credentials provided via external configuration (a
Kubernetes Secret in production):

- `BASIC_AUTH_USERNAME` - the expected username
- `BASIC_AUTH_PASSWORD` - the expected password

Requests carry `Authorization: Basic <base64(username:password)>`. Valid
credentials grant the admin role, i.e. both scopes (full access).

### Who reaches which tasks

| Caller | Sees, changes and deletes |
|---|---|
| Administrator: the role `ADMIN_ROLE` in the token, or Basic auth | All the tasks |
| Anyone else | Only the tasks they created. The others answer 404, as if they did not exist |

The scopes still apply: `tasks:read` to read, `tasks:write` to change and delete. The assignee of a task gets no access to it.

With a token, who creates a task comes from the token only, never from the request:

- the owner is the claim `JWT_SUBJECT_CLAIM`. `creator` shows the first of `JWT_NAME_CLAIMS`;
- `agentChain` lists the applications between the person and the API, the closest to the person first: the actors of the claim `act`
  (RFC 8693), then the client the token was issued to (`azp`). `agent` is the first of them.

The chain is as complete as the token. Many identity providers leave `act` out when they exchange a token: only the last application is known.

The tasks of a version before 1.3.0 have no owner: only the administrators reach them.

## Database Schema

The `tasks` table includes:
- `id` (UUID) - Primary key
- `creator` (String) - Task creator
- `creator_id` (String) - Claim `JWT_SUBJECT_CLAIM` of the creator: the owner of the task
- `agents` (JSON) - Applications the creator went through
- `assignee` (String) - Task assignee
- `status` (Enum) - Task status
- `target_date` (DateTime) - Target completion date
- `description` (Text) - Task description
- `comment` (Text) - Additional comments
- `created_at` (DateTime) - Creation timestamp
- `updated_at` (DateTime) - Last update timestamp

Indexes are created on `creator_id`, `assignee`, `status`, and `created_at` for optimal query performance.
