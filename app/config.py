from pydantic import field_validator
from pydantic_settings import BaseSettings
from functools import lru_cache
from typing import Optional


class Settings(BaseSettings):
    # Database individual parameters
    postgres_user: str = "taskuser"
    postgres_password: str = "taskpass"
    postgres_host: str = "localhost"
    postgres_port: str = "5432"
    postgres_db: str = "taskdb"

    # Or use a full DATABASE_URL (takes precedence if provided)
    database_url: Optional[str] = None

    # Or a directory with one file per value: host, port, database, username, password and, to check the
    # server, ca.crt. This is a mounted Kubernetes Secret, whose password can change at any time.
    # Takes precedence over the rest.
    database_dir: Optional[str] = None

    # Application settings
    app_name: str = "Task Management API"
    app_version: str = "1.0.0"

    # External IdP configuration: issuer/audience to validate in the token,
    # and the JWKS endpoint used to fetch the signing keys.
    jwt_issuer: Optional[str] = None
    jwt_audience: Optional[str] = None
    jwt_jwk_url: Optional[str] = None
    # The CA of the JWKS endpoint, for a private authority. Ignored if the file does not exist
    jwt_ca_file: Optional[str] = None
    # What the scopes start with in the tokens, when the IdP shares them between several applications
    jwt_scope_prefix: str = ""
    jwt_algorithms: str = "RS256"
    jwt_leeway_seconds: int = 0

    # Where the IdP puts each information in its tokens. The default values are for Keycloak. Comma-separated claims,
    # with dots to go inside an object; `{audience}` is JWT_AUDIENCE. An empty value means the default one.
    # Scopes: the first claim that the token has
    jwt_scope_claims: str = "scope,scp"
    # Roles: those of all the claims
    jwt_role_claims: str = "realm_access.roles,resource_access.{audience}.roles"
    # The owner of the tasks: one claim, stable and never reassigned. Changing it makes people lose their tasks
    jwt_subject_claim: str = "sub"
    # What people read: the first claim that the token has, otherwise the subject
    jwt_name_claims: str = "email,preferred_username"

    # Role that a token needs, in one of the claims JWT_ROLE_CLAIMS, to reach the tasks of everyone.
    # Basic auth is always admin.
    admin_role: str = "tasks-admin"

    # Optional HTTP Basic auth credentials, provided via external configuration
    # (e.g. a Kubernetes Secret). Valid credentials grant the admin role, i.e.
    # both scopes (full access).
    basic_auth_username: Optional[str] = None
    basic_auth_password: Optional[str] = None

    @field_validator("jwt_scope_claims", "jwt_role_claims", "jwt_subject_claim", "jwt_name_claims")
    @classmethod
    def _default_if_empty(cls, value: str, info) -> str:
        return value.strip() or cls.model_fields[info.field_name].default

    class Config:
        env_file = ".env"

    def get_database_url(self) -> str:
        """Construct database URL from individual parameters or use DATABASE_URL if provided"""
        if self.database_url:
            return self.database_url
        return f"postgresql://{self.postgres_user}:{self.postgres_password}@{self.postgres_host}:{self.postgres_port}/{self.postgres_db}"


@lru_cache()
def get_settings():
    return Settings()
