"""Access control with the tokens of several IdPs. The tokens are signed here: no IdP and no database."""

import time
from types import SimpleNamespace

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from fastapi import HTTPException
from starlette.requests import Request

from app import auth
from app.config import Settings

KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
OTHER_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)

KEYCLOAK = {
    "jwt_issuer": "https://keycloak.example.com/realms/demo",
    "jwt_audience": "demo.tasks",
    "jwt_jwk_url": "https://unused.example.com",
}
KEYCLOAK_TOKEN = {
    "iss": KEYCLOAK["jwt_issuer"],
    "aud": KEYCLOAK["jwt_audience"],
    "sub": "kc-user",
    "email": "ana@example.com",
    "preferred_username": "ana",
    "azp": "portal",
    "scope": "openid tasks:read",
}

TENANT = "11111111-1111-1111-1111-111111111111"
ENTRA = {
    "jwt_issuer": f"https://login.microsoftonline.com/{TENANT}/v2.0",
    "jwt_audience": "22222222-2222-2222-2222-222222222222",
    "jwt_jwk_url": "https://unused.example.com",
    "jwt_scope_claims": "scp,roles",
    "jwt_role_claims": "roles",
    "jwt_subject_claim": "oid",
}
ENTRA_TOKEN = {
    "iss": ENTRA["jwt_issuer"],
    "aud": ENTRA["jwt_audience"],
    "sub": "pairwise-subject",
    "oid": "33333333-3333-3333-3333-333333333333",
    "tid": TENANT,
    "preferred_username": "ana@example.com",
    "azp": "44444444-4444-4444-4444-444444444444",
    "scp": "tasks:read tasks:write",
    "ver": "2.0",
}


@pytest.fixture
def resolve(monkeypatch):
    """Resolve a token with the settings of an IdP"""
    monkeypatch.setattr(
        auth, "_get_jwk_client", lambda: SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=KEY.public_key()))
    )

    def call(idp: dict, token: dict, key=KEY, scope=None, **changes):
        settings = Settings(_env_file=None, **idp)
        monkeypatch.setattr(auth, "get_settings", lambda: settings)
        claims = {"exp": int(time.time()) + 60, **token, **changes}
        claims = {name: value for name, value in claims.items() if value is not None}
        header = f"Bearer {jwt.encode(claims, key, algorithm='RS256')}".encode()
        request = Request({"type": "http", "headers": [(b"authorization", header)]})
        return auth.require_scope(scope)(request) if scope else auth._resolve_auth(request)

    return call


def test_keycloak_user(resolve):
    scopes, caller = resolve(KEYCLOAK, KEYCLOAK_TOKEN)
    assert "tasks:read" in scopes and "tasks:write" not in scopes
    assert caller == auth.Caller(is_admin=False, subject="kc-user", name="ana@example.com", agents=("portal",))


@pytest.mark.parametrize(
    "claims",
    [
        {"realm_access": {"roles": ["tasks-admin"]}},
        # The audience contains a dot
        {"resource_access": {"demo.tasks": {"roles": ["tasks-admin"]}}},
    ],
)
def test_keycloak_admin(resolve, claims):
    assert resolve(KEYCLOAK, KEYCLOAK_TOKEN, **claims)[1].is_admin


def test_keycloak_ignores_other_roles(resolve):
    other_client = {"resource_access": {"other": {"roles": ["tasks-admin"]}}}
    assert not resolve(KEYCLOAK, KEYCLOAK_TOKEN, **other_client)[1].is_admin
    assert not resolve(KEYCLOAK, KEYCLOAK_TOKEN, roles=["tasks-admin"])[1].is_admin


def test_entra_user(resolve):
    scopes, caller = resolve(ENTRA, ENTRA_TOKEN)
    assert scopes == {"tasks:read", "tasks:write"}
    assert caller == auth.Caller(
        is_admin=False, subject=ENTRA_TOKEN["oid"], name="ana@example.com", agents=(ENTRA_TOKEN["azp"],)
    )


def test_entra_admin(resolve):
    assert resolve(ENTRA, ENTRA_TOKEN, roles=["tasks-admin"])[1].is_admin
    assert not resolve(ENTRA, ENTRA_TOKEN, roles=["other"])[1].is_admin


def test_entra_client_credentials(resolve):
    """No user: the permissions are roles"""
    token = {"scp": None, "preferred_username": None}
    scopes, caller = resolve(ENTRA, ENTRA_TOKEN, roles=["tasks:read"], **token)
    assert scopes == {"tasks:read"}
    assert caller == auth.Caller(is_admin=False, subject=ENTRA_TOKEN["oid"], name=ENTRA_TOKEN["oid"], agents=(ENTRA_TOKEN["azp"],))
    assert resolve(ENTRA, ENTRA_TOKEN, **token)[0] == set()


def test_entra_roles_of_a_user_are_not_scopes(resolve):
    assert resolve(ENTRA, ENTRA_TOKEN, scp="tasks:read", roles=["tasks:write"])[0] == {"tasks:read"}


def test_entra_without_optional_claims(resolve):
    assert resolve(ENTRA, ENTRA_TOKEN, preferred_username=None)[1].name == ENTRA_TOKEN["oid"]


def test_claim_named_by_a_url(resolve):
    idp = {**KEYCLOAK, "jwt_role_claims": "https://example.com/roles"}
    assert resolve(idp, KEYCLOAK_TOKEN, **{"https://example.com/roles": ["tasks-admin"]})[1].is_admin


def test_empty_settings_mean_the_default_ones():
    names = ("jwt_scope_claims", "jwt_role_claims", "jwt_subject_claim", "jwt_name_claims")
    empty, default = Settings(_env_file=None, **{name: "" for name in names}), Settings(_env_file=None)
    assert all(getattr(empty, name) == getattr(default, name) for name in names)


def test_missing_scope(resolve):
    assert resolve(ENTRA, ENTRA_TOKEN, scope="tasks:write", scp="tasks:read tasks:write").subject == ENTRA_TOKEN["oid"]
    with pytest.raises(HTTPException) as error:
        resolve(ENTRA, ENTRA_TOKEN, scope="tasks:write", scp="tasks:read")
    assert error.value.status_code == 403


@pytest.mark.parametrize(
    "changes",
    [
        {"oid": None},
        {"aud": "api://another"},
        # The issuer of the v1.0 tokens
        {"iss": f"https://sts.windows.net/{TENANT}/"},
        {"exp": 1},
        {"key": OTHER_KEY},
    ],
)
def test_entra_refused(resolve, changes):
    with pytest.raises(HTTPException) as error:
        resolve(ENTRA, ENTRA_TOKEN, **changes)
    assert error.value.status_code == 401
