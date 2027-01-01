"""Access control: JWT bearer tokens and HTTP Basic auth, both scope-based.

JWT tokens are expected to be issued by an external IdP (Keycloak, Auth0,
Entra ID, etc.). Signature, issuer and audience are validated against that
IdP's configuration (JWT_ISSUER / JWT_AUDIENCE / JWT_JWK_URL, set externally
per environment) - this module does not mint or manage tokens itself.

The claims to read depend on the IdP: JWT_SCOPE_CLAIMS, JWT_ROLE_CLAIMS,
JWT_SUBJECT_CLAIM and JWT_NAME_CLAIMS name them. No code is specific to an IdP.

Two scopes are recognized (in a space-delimited string or a list):

- `tasks:read`  grants read-only calls (GET).
- `tasks:write` grants write calls (POST/PUT/DELETE).

With JWT_SCOPE_PREFIX, their names in the token start with this prefix.

A client needs both scopes to have full access - neither implies the other.

As an alternative to a JWT, a request can authenticate with HTTP Basic auth,
using credentials configured externally via the BASIC_AUTH_USERNAME and
BASIC_AUTH_PASSWORD environment variables (typically injected from a
Kubernetes Secret). Valid Basic auth credentials grant the admin role, i.e.
both scopes (full access).

The scopes say what a client can do, the caller says on which tasks: an administrator reaches
all of them, anyone else only the ones they created.
"""

from __future__ import annotations

import base64
import secrets
import ssl
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Optional

import jwt
from fastapi import HTTPException, Request
from jwt import PyJWKClient

from app.config import get_settings

SCOPE_READ = "tasks:read"
SCOPE_WRITE = "tasks:write"

# Enough for any real chain of calls
MAX_AGENTS = 10


def _unauthorized(message: str, scheme: str = "Bearer") -> HTTPException:
    return HTTPException(
        status_code=401,
        detail={"code": "UNAUTHORIZED", "message": message},
        headers={"WWW-Authenticate": scheme},
    )


@lru_cache()
def _get_jwk_client() -> PyJWKClient:
    """Cache the PyJWKClient (and its key cache) across requests."""
    settings = get_settings()
    ca = settings.jwt_ca_file
    context = ssl.create_default_context(cafile=ca if ca and Path(ca).exists() else None)
    return PyJWKClient(settings.jwt_jwk_url, ssl_context=context)


def _read_claim(payload: dict, claim: str):
    """The value of a claim, or None. Its name is first taken as it is, since some IdPs use URLs, then as a path."""
    if claim in payload:
        return payload[claim]
    value = payload
    for key in claim.split("."):
        # Replaced after the split: an audience can contain dots
        key = key.replace("{audience}", get_settings().jwt_audience or "")
        value = value.get(key) if isinstance(value, dict) else None
    return value


def _read_claims(payload: dict, claims: str) -> list:
    """The values of comma-separated claims, without those that the token does not have"""
    values = (_read_claim(payload, claim.strip()) for claim in claims.split(",") if claim.strip())
    return [value for value in values if value is not None]


def _extract_scopes_from_token(payload: dict) -> set[str]:
    settings = get_settings()
    raw = next(iter(_read_claims(payload, settings.jwt_scope_claims)), None)
    if isinstance(raw, str):
        raw = raw.split()
    if not isinstance(raw, (list, tuple)):
        return set()
    prefix = settings.jwt_scope_prefix
    return {str(item)[len(prefix):] for item in raw if str(item).startswith(prefix)}


def _extract_roles_from_token(payload: dict) -> set[str]:
    found: set[str] = set()
    for roles in _read_claims(payload, get_settings().jwt_role_claims):
        if isinstance(roles, str):
            found.add(roles)
        elif isinstance(roles, (list, tuple)):
            found.update(str(role) for role in roles)
    return found


def _decode_token(token: str) -> dict:
    settings = get_settings()
    if not (settings.jwt_issuer and settings.jwt_audience and settings.jwt_jwk_url):
        raise HTTPException(
            status_code=500,
            detail={
                "code": "INTERNAL_ERROR",
                "message": (
                    "JWT auth is not configured: JWT_ISSUER, JWT_AUDIENCE and "
                    "JWT_JWK_URL must all be set."
                ),
            },
        )

    try:
        signing_key = _get_jwk_client().get_signing_key_from_jwt(token)
        return jwt.decode(
            token,
            signing_key.key,
            algorithms=[alg.strip() for alg in settings.jwt_algorithms.split(",")],
            issuer=settings.jwt_issuer,
            audience=settings.jwt_audience,
            leeway=settings.jwt_leeway_seconds,
        )
    except jwt.PyJWTError as exc:
        raise _unauthorized(f"Invalid token: {exc}")


def _check_basic_auth(encoded_credentials: str) -> set[str]:
    settings = get_settings()
    if not (settings.basic_auth_username and settings.basic_auth_password):
        raise _unauthorized("Basic auth is not configured on this server", scheme="Basic")

    try:
        decoded = base64.b64decode(encoded_credentials).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        raise _unauthorized("Invalid Basic auth credentials", scheme="Basic")

    username, _, password = decoded.partition(":")
    username_ok = secrets.compare_digest(username, settings.basic_auth_username)
    password_ok = secrets.compare_digest(password, settings.basic_auth_password)
    if not (username_ok and password_ok):
        raise _unauthorized("Invalid Basic auth credentials", scheme="Basic")

    # Basic auth is the admin role: full access, both scopes.
    return {SCOPE_READ, SCOPE_WRITE}


@dataclass(frozen=True)
class Caller:
    """Who calls the API. Everything comes from the credentials, nothing from the request."""

    is_admin: bool
    # The stable identifier of the person (JWT_SUBJECT_CLAIM). None with Basic auth
    subject: Optional[str] = None
    # What people read: the first of JWT_NAME_CLAIMS
    name: Optional[str] = None
    # The applications between the person and this API, the closest to the person first. Empty with Basic auth
    agents: tuple[str, ...] = ()


def _extract_agents_from_token(payload: dict) -> tuple[str, ...]:
    """The chain of calls: the actors of the `act` claim (RFC 8693, the latest one outside, the earlier ones
    nested inside), then the client the token was issued to. Without `act`, only this client is known."""
    client = payload.get("azp") or payload.get("client_id")
    chain = [client] if isinstance(client, str) else []
    actor = payload.get("act")
    while isinstance(actor, dict) and len(chain) < MAX_AGENTS:
        name = actor.get("client_id") or actor.get("azp") or actor.get("sub")
        if isinstance(name, str) and name not in chain[-1:]:
            chain.append(name)
        actor = actor.get("act")
    return tuple(reversed(chain))


def _resolve_auth(request: Request) -> tuple[set[str], Caller]:
    """Return the granted scopes and the caller. Basic auth is the administrator."""
    auth_header = request.headers.get("authorization", "")
    scheme, _, credentials = auth_header.partition(" ")
    scheme = scheme.lower()

    if scheme == "basic" and credentials:
        return _check_basic_auth(credentials), Caller(is_admin=True)

    if scheme == "bearer" and credentials:
        payload = _decode_token(credentials)
        settings = get_settings()
        subject = _read_claim(payload, settings.jwt_subject_claim)
        if not (subject and isinstance(subject, str)):
            raise _unauthorized(f"Invalid token: it does not say who the caller is ({settings.jwt_subject_claim})")
        names = (name for name in _read_claims(payload, settings.jwt_name_claims) if name and isinstance(name, str))
        return _extract_scopes_from_token(payload), Caller(
            is_admin=settings.admin_role in _extract_roles_from_token(payload),
            subject=subject,
            name=next(names, subject),
            agents=_extract_agents_from_token(payload),
        )

    raise _unauthorized("Missing bearer token or Basic auth credentials")


def require_scope(required_scope: str):
    """FastAPI dependency factory enforcing a minimum scope.

    Accepts either `Authorization: Basic <credentials>` (admin role, both
    scopes) or `Authorization: Bearer <jwt>` (scopes read from the token).
    The dependency returns the Caller: the routes limit what it reaches.
    """

    def dependency(request: Request) -> Caller:
        scopes, caller = _resolve_auth(request)
        if required_scope not in scopes:
            raise HTTPException(
                status_code=403,
                detail={
                    "code": "FORBIDDEN",
                    "message": f"Missing the required scope '{required_scope}'",
                },
            )
        return caller

    return dependency
