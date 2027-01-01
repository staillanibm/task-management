#!/usr/bin/env python3
"""Get a token for a test user with the authorization code flow and PKCE, without a browser: this script fills in the login
page of Entra ID. Only for test users. That page is not an API: Microsoft can change it.

If Entra ID asks for MFA, the code comes from the secret of the user in test_users_totp.json, which Git ignores.

Usage, in this directory: ./get_token.py user|admin
"""

import base64
import hashlib
import hmac
import http.cookiejar
import json
import re
import secrets
import subprocess
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MAX_PAGES = 8
TOTP_FILE = Path(__file__).with_name("test_users_totp.json")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


opener = urllib.request.build_opener(NoRedirect, urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))


def send(url: str, form: dict | None = None, as_json: bool = False) -> tuple[str, str]:
    """Return the address of the redirection, or an empty string, and the page"""
    headers = {"User-Agent": "Mozilla/5.0"}
    data = None
    if form and as_json:
        data = json.dumps(form).encode()
        headers["Content-Type"] = "application/json"
    elif form:
        data = urllib.parse.urlencode(form).encode()
    request = urllib.request.Request(url, data, headers)
    try:
        with opener.open(request, timeout=30) as response:
            return "", response.read().decode()
    except urllib.error.HTTPError as error:
        location = error.headers.get("Location", "")
        if error.code in (301, 302, 303, 307) and location:
            return urllib.parse.urljoin(url, location), ""
        sys.exit(f"HTTP {error.code} from {urllib.parse.urlsplit(url).netloc}: {error.read().decode()[:500]}")


def read_page(page: str) -> dict:
    """The login pages hold their values in a JavaScript object"""
    start = re.search(r"\$Config\s*=\s*", page)
    if not start:
        sys.exit("The login page of Entra ID is not the expected one")
    return json.JSONDecoder().raw_decode(page, start.end())[0]


def totp(secret: str) -> str:
    """RFC 6238: 6 digits, 30 seconds, SHA-1"""
    secret = secret.replace(" ", "").upper()
    key = base64.b32decode(secret + "=" * (-len(secret) % 8))
    digest = hmac.new(key, struct.pack(">Q", int(time.time()) // 30), hashlib.sha1).digest()
    offset = digest[-1] & 15
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}"


def check_address(url: str, config: dict) -> str:
    """The password and the codes only go to the login server"""
    if urllib.parse.urlsplit(url)[:2] != urllib.parse.urlsplit(config["authorize_url"])[:2]:
        sys.exit(f"Unexpected address: {url}")
    return url


def answer_mfa(values: dict, page_url: str, config: dict, login: str, secret: str) -> dict:
    """Give the code, and return the form that ends the login"""
    method = "PhoneAppOTP"
    if method not in [proof.get("authMethodId") for proof in values.get("arrUserProofs") or []]:
        sys.exit(f"{login} has no authenticator application with codes")
    step = {"Ctx": values["sCtx"], "FlowToken": values["sFT"]}
    begin = {"AuthMethodId": method, "Method": "BeginAuth", "ctx": step["Ctx"], "flowToken": step["FlowToken"]}
    code = totp(secret)
    for address, form in (("urlBeginAuth", begin), ("urlEndAuth", None)):
        if form is None:
            form = {"AuthMethodId": method, "Method": "EndAuth", "SessionId": step["SessionId"], "AdditionalAuthData": code,
                    "Ctx": step["Ctx"], "FlowToken": step["FlowToken"], "PollCount": 1}  # fmt: skip
        url = check_address(urllib.parse.urljoin(page_url, values[address]), config)
        step = json.loads(send(url, form, as_json=True)[1])
        if not step.get("Success"):
            sys.exit(f"MFA of {login} refused: {step.get('ResultValue')} {step.get('Message') or ''}")
    return {"type": "19", "request": step["Ctx"], "flowToken": step["FlowToken"], "canary": values.get("canary", ""),
            "mfaAuthMethod": method, "otc": code, "login": login, "rememberMFA": "false"}  # fmt: skip


def get_code(config: dict, login: str, password: str, secret: str, challenge: str) -> str:
    state = secrets.token_urlsafe(16)
    query = {
        "client_id": config["client_id"],
        "response_type": "code",
        "redirect_uri": config["redirect_uri"],
        "scope": " ".join(config["scopes"]),
        "state": state,
        "code_challenge": challenge,
        "code_challenge_method": "S256",
        "login_hint": login,
    }
    url, form, password_sent = f"{config['authorize_url']}?{urllib.parse.urlencode(query)}", None, False
    mfa_done = False

    for _ in range(MAX_PAGES):
        location, page = send(url, form)
        if location.startswith(config["redirect_uri"] + "?"):
            answer = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(location).query))
            if answer.get("state") != state or "code" not in answer:
                sys.exit(f"Login failed: {answer.get('error_description', 'unexpected answer')}")
            return answer["code"]
        if location:
            url, form = location, None
            continue

        values = read_page(page)
        kind = values.get("pgid", "")
        common = {"ctx": values.get("sCtx", ""), "flowToken": values.get("sFT", ""), "canary": values.get("canary", "")}
        if kind == "ConvergedSignIn" and not password_sent:
            # It already has the error 50058 here: nobody is logged in
            form = {**common, "login": login, "loginfmt": login, "passwd": password, "type": "11", "LoginOptions": "3"}
            password_sent = True
        elif kind == "ConvergedTFA" and secret and not mfa_done:
            form = answer_mfa(values, url, config, login, secret)
            mfa_done = True
        elif kind == "ConvergedTFA" and not secret:
            sys.exit(f"Entra ID asks for MFA: put the secret of {login} in {TOTP_FILE}")
        elif kind == "ConvergedProofUpRedirect":
            sys.exit(f"{login} must first register for MFA, in a browser: https://mysignins.microsoft.com/security-info")
        elif kind == "KmsiInterrupt":
            # "Stay signed in?": no
            form = {**common, "LoginOptions": "0", "type": "28"}
        else:
            code = values.get("sErrorCode")
            reason = values.get("strServiceExceptionMessage") or values.get("sErrTxt") or ""
            sys.exit(f"Login of {login} stopped at the page {kind}: " + (f"AADSTS{code} {reason}" if code else "MFA or another step is required"))
        url = check_address(urllib.parse.urljoin(url, values["urlPost"]), config)
    sys.exit("Too many pages")


def main() -> None:
    result = subprocess.run(["terraform", "output", "-json"], check=True, capture_output=True, text=True)
    outputs = {name: output["value"] for name, output in json.loads(result.stdout).items()}
    config, users = outputs["oidc"], outputs["test_users"]
    if len(sys.argv) != 2 or sys.argv[1] not in users:
        sys.exit(f"Usage: {sys.argv[0]} {'|'.join(users)}")
    user = sys.argv[1]

    verifier = secrets.token_urlsafe(64)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    totp_secrets = json.loads(TOTP_FILE.read_text()) if TOTP_FILE.exists() else {}
    code = get_code(config, users[user], outputs["test_user_passwords"][user], totp_secrets.get(user, ""), challenge)
    _, body = send(
        config["token_url"],
        {
            "client_id": config["client_id"],
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": config["redirect_uri"],
            "code_verifier": verifier,
        },
    )
    print(json.loads(body)["access_token"])


if __name__ == "__main__":
    main()
