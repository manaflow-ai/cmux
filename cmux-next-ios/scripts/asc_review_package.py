#!/usr/bin/env python3
"""Keep the App Store Connect review package in step with cmux-next-ios/AppStoreReview.

cmux-next-ios ships under the production App Store record and replaces the
classic app as an update. This script and the package it reads sit beside the
app they describe, and every path is taken from this file's own location, so a
workflow on any branch can check out feat-cmux-next anywhere and run
`python3 <checkout>/cmux-next-ios/scripts/asc_review_package.py ...`.

Subcommands, all through the public App Store Connect API with the CI key:

  sync-notes          Render AppStoreReview/review-notes-asc.txt (--config
                      TestFlight: review-notes-asc-internal.txt) and write it to
                      the version's App Review notes. The demo account, public
                      inbox and contact come from App Store Connect (a value
                      it has no field for would come from the environment,
                      REVIEW_ENV_VALUES; none today). Any placeholder left empty
                      fails the run before anything is written, so live values
                      never live in git and unfilled notes never reach a
                      reviewer. Template lines starting with "##" are notes for
                      maintainers and are dropped.
  sync-listing        Set every locale of the version to the Support URL in
                      metadata/version/<version>/en-US.json, then read them back
                      and fail on any locale that still differs (a locale left
                      on the home page is a Guideline 1.5 rejection).
  preflight           Before a submission (ios-review-gate.yml's asc-validate job), read-only
                      in App Store Connect: the version's App Review Information names
                      the demo account the app gives the demo to, production sign-in
                      sends that address a code (a reviewer who deleted the account
                      gets it back by signing in again: sign-up is open, and the app
                      gives the demo by address), and the age rating answers are the
                      ones AppStoreReview/age-rating.json records. --out writes
                      {"issues": [...]} for app_review_gate.py report; --source-root
                      reads the judged source as data; --no-send-code sends no code.

--version defaults to MARKETING_VERSION in cmux-next-ios/project.yml (the
AppStore configuration's; `--config TestFlight --app 6791408425` reads cmux
INTERNAL's, the base one). The rest
of the listing (description, subtitle, keywords, promotional text) is pushed with
`asc metadata apply --dir cmux-next-ios/AppStoreReview/metadata`.

Auth: ASC_API_KEY_ID, ASC_API_ISSUER_ID and ASC_API_KEY_PATH or
ASC_API_KEY_P8_BASE64 (the production lane's names), or ASC_KEY_ID, ASC_ISSUER_ID
and ASC_PRIVATE_KEY_PATH (the INTERNAL builder's names). The JWT is signed with
openssl, so no Python package is installed next to the key.

The app's subscriptions (cmux Go, Pro and Max) are set up in App Store Connect,
not by this script; the notes only tell App Review where they are.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import http.client
import socket
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

OFFICIAL_API_BASE = "https://api.appstoreconnect.apple.com"
IOS_DIR = Path(__file__).resolve().parents[1]
PROJECT_YML = IOS_DIR / "project.yml"
REVIEW_DIR = IOS_DIR / "AppStoreReview"
DEFAULT_NOTES_TEMPLATE = REVIEW_DIR / "review-notes-asc.txt"
# Each configuration's record gets its own notes: cmux INTERNAL (TestFlight)
# sells nothing, so its notes promise no purchase (app_review_gate.py
# iap.review-notes, lane internal-submission).
NOTES_TEMPLATES = {"AppStore": DEFAULT_NOTES_TEMPLATE, "TestFlight": REVIEW_DIR / "review-notes-asc-internal.txt"}
METADATA_DIR = REVIEW_DIR / "metadata"
VERSION_METADATA_DIR = METADATA_DIR / "version"
NOTES_LIMIT = 4000
PLACEHOLDER = re.compile(r"\{\{([A-Z_]+)\}\}")
TEMPLATE_COMMENT = re.compile(r"^##.*(?:\n|$)", re.MULTILINE)
MAILINATOR_URL = re.compile(r"https?://(?:www\.)?mailinator\.com/[^\s)]+", re.IGNORECASE)
# Placeholders App Store Connect has no field for, by the environment variable
# that carries each. None today: the review path opens the demo account's Hosted
# Chief, which Home shows as Chief whatever it is named (#40831).
REVIEW_ENV_VALUES: dict[str, str] = {}


class PackageError(RuntimeError):
    pass


def note(message: str) -> None:
    print(f"asc-review-package: {message}", file=sys.stderr)


_MARKETING_VERSION = re.compile(r"^\s*MARKETING_VERSION:\s*\"?([0-9][0-9.]*)\"?\s*$", re.MULTILINE)


def marketing_version(project_yml: Path = PROJECT_YML, config: str = "AppStore") -> str:
    """The App Store version: the configuration's MARKETING_VERSION
    (`settings: configs: <config>:` in project.yml), else the base one. The
    App Store record (config AppStore) has its own; cmux INTERNAL (config
    TestFlight, app 6791408425) keeps the base version (app_review_gate.py
    `version --lane appstore|internal-submission` reads the same)."""
    text = project_yml.read_text(encoding="utf-8")
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line != f"    {config}:":
            continue
        block = []
        for follow in lines[i + 1:]:
            if follow.strip() and len(follow) - len(follow.lstrip()) <= 4:
                break
            block.append(follow)
        match = _MARKETING_VERSION.search("\n".join(block))
        if match:
            return match.group(1)
        break
    match = _MARKETING_VERSION.search(text)
    if not match:
        raise PackageError(f"{project_yml}: no MARKETING_VERSION")
    return match.group(1)


# --- auth ------------------------------------------------------------------


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _der_to_raw(der: bytes) -> bytes:
    """ECDSA DER signature to the JWS r||s form (32 bytes each)."""
    if len(der) < 8 or der[0] != 0x30:
        raise PackageError("openssl returned no DER signature")
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    out = b""
    for _ in range(2):
        if der[i] != 0x02:
            raise PackageError("openssl returned no DER integer")
        n = der[i + 1]
        value = der[i + 2:i + 2 + n].lstrip(b"\x00")
        if len(value) > 32:
            raise PackageError("signature integer too long for P-256")
        out += value.rjust(32, b"\x00")
        i += 2 + n
    return out


def _env(*names: str) -> str:
    for name in names:
        value = (os.environ.get(name) or "").strip()
        if value:
            return value
    return ""


def asc_token(now: int | None = None) -> str:
    key_id = _env("ASC_API_KEY_ID", "ASC_KEY_ID")
    issuer = _env("ASC_API_ISSUER_ID", "ASC_ISSUER_ID")
    key_path = _env("ASC_API_KEY_PATH", "ASC_PRIVATE_KEY_PATH")
    key_b64 = _env("ASC_API_KEY_P8_BASE64")
    if not key_id or not issuer or not (key_path or key_b64):
        raise PackageError("App Store Connect key missing: set ASC_API_KEY_ID, ASC_API_ISSUER_ID and ASC_API_KEY_PATH or ASC_API_KEY_P8_BASE64")
    now = int(now if now is not None else time.time())
    header = _b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}, separators=(",", ":")).encode())
    claims = _b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"},
                                separators=(",", ":")).encode())
    signing_input = f"{header}.{claims}".encode()
    with tempfile.TemporaryDirectory() as tmp:
        if not key_path:
            key_path = os.path.join(tmp, "key.p8")
            fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(base64.b64decode(key_b64))
        signed = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=signing_input,
                                capture_output=True, check=False)
    if signed.returncode != 0:
        raise PackageError("openssl could not sign the App Store Connect token")
    return f"{header}.{claims}.{_b64url(_der_to_raw(signed.stdout))}"


def _asc_error_code(body: Any) -> str:
    errors = body.get("errors") if isinstance(body, dict) else None
    if isinstance(errors, list) and errors and isinstance(errors[0], dict):
        return str(errors[0].get("code") or "unknown")
    return "unknown"


# --- API -------------------------------------------------------------------


def api_base() -> str:
    override = os.environ.get("CMUX_ASC_API_BASE_URL")
    if not override:
        return OFFICIAL_API_BASE
    host = urllib.parse.urlsplit(override).hostname
    if host not in {"127.0.0.1", "::1", "localhost"}:
        raise PackageError("CMUX_ASC_API_BASE_URL is restricted to loopback tests")
    return override.rstrip("/")


_STDLIB_URLOPEN = urllib.request.urlopen
_PROXY_ENV_KEYS = ("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")


def _can_use_keepalive() -> bool:
    if urllib.request.urlopen is not _STDLIB_URLOPEN:
        return False
    return not any(os.environ.get(k) for k in _PROXY_ENV_KEYS)


def _tune_socket(conn: http.client.HTTPConnection) -> None:
    sock = getattr(conn, "sock", None)
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    if hasattr(socket, "TCP_QUICKACK"):
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)
        except OSError:
            pass


class Api:
    def __init__(self, token: str | None = None) -> None:
        self._token = token
        self.base = api_base()
        self.timeout = int(os.environ.get("ASC_TIMEOUT_SECONDS", "60"))
        self._conn: http.client.HTTPConnection | None = None
        self._conn_origin: tuple[str, str, int | None] | None = None

    def close(self) -> None:
        conn = getattr(self, "_conn", None)
        if conn is not None:
            try:
                conn.close()
            except OSError:
                pass
            self._conn = None
            self._conn_origin = None

    def __del__(self) -> None:
        self.close()

    def token(self) -> str:
        if self._token is None:
            self._token = os.environ.get("CMUX_ASC_TEST_TOKEN") if self.base != OFFICIAL_API_BASE else None
            if not self._token:
                self._token = asc_token()
        return self._token

    def _keepalive_request(self, method: str, path: str, data: bytes | None, headers: dict[str, str]) -> tuple[int, bytes]:
        parts = urllib.parse.urlsplit(self.base + path)
        scheme = parts.scheme.lower()
        host = parts.hostname or ""
        port = parts.port
        target = (parts.path or "/") + ("?" + parts.query if parts.query else "")
        origin = (scheme, host, port)
        for attempt in range(2):
            if self._conn is None or self._conn_origin != origin:
                self.close()
                cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
                self._conn = cls(host, port=port, timeout=self.timeout)
                self._conn_origin = origin
            conn = self._conn
            try:
                if conn.sock is None:
                    conn.connect()
                    _tune_socket(conn)
                conn.request(method, target, body=data, headers=headers)
                resp = conn.getresponse()
                if hasattr(socket, "TCP_QUICKACK"):
                    _tune_socket(conn)
                raw = resp.read()
                status = resp.status
                if resp.will_close:
                    self.close()
                return status, raw
            except (http.client.RemoteDisconnected, http.client.BadStatusLine, ConnectionResetError, BrokenPipeError):
                self.close()
                if attempt == 0:
                    continue
                raise
            except Exception:
                self.close()
                raise
        raise PackageError(f"{method} {path.split('?')[0]} did not answer")

    def request(self, method: str, path: str, body: Any = None) -> Any:
        data = None if body is None else json.dumps(body).encode()
        headers = {
            "Authorization": "Bearer " + self.token(),
            "Content-Type": "application/json",
            "Connection": "keep-alive",
        }
        if _can_use_keepalive():
            try:
                status, raw = self._keepalive_request(method, path, data, headers)
            except OSError as error:
                raise urllib.error.URLError(error) from None
            if 200 <= status < 300:
                return json.loads(raw) if raw else {}
            try:
                code = _asc_error_code(json.loads(raw or b"{}"))
            except ValueError:
                code = "unknown"
            # Only the status and Apple's scalar code: error bodies can echo detail.
            raise PackageError(f"{method} {path.split('?')[0]} -> HTTP {status} ({code})") from None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", headers["Authorization"])
        req.add_header("Content-Type", headers["Content-Type"])
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as error:
            try:
                code = _asc_error_code(json.loads(error.read() or b"{}"))
            except ValueError:
                code = "unknown"
            # Only the status and Apple's scalar code: error bodies can echo detail.
            raise PackageError(f"{method} {path.split('?')[0]} -> HTTP {error.code} ({code})") from None

    def get(self, path: str) -> Any:
        return self.request("GET", path)

    def get_all(self, path: str) -> list[dict]:
        items: list[dict] = []
        url = path
        for _ in range(50):
            body = self.get(url)
            items.extend(body.get("data") or [])
            nxt = (body.get("links") or {}).get("next")
            if not nxt:
                return items
            parts = urllib.parse.urlsplit(nxt)
            url = parts.path + ("?" + parts.query if parts.query else "")
        raise PackageError(f"too many pages at {path.split('?')[0]}")


def version_id(api: Api, app: str, version: str) -> str:
    query = urllib.parse.urlencode({"filter[versionString]": version, "filter[platform]": "IOS", "limit": "5"})
    data = api.get(f"/v1/apps/{app}/appStoreVersions?{query}").get("data") or []
    if not data:
        raise PackageError(f"App Store version {version} not found for app {app}")
    return data[0]["id"]


# --- sync-notes --------------------------------------------------------------


def render_notes(template: str, detail: dict, env: dict[str, str] | None = None) -> str:
    env = os.environ if env is None else env
    template = TEMPLATE_COMMENT.sub("", template)
    demo = (detail.get("demoAccountName") or "").strip()
    inbox = ""
    if demo.lower().endswith("@mailinator.com"):
        # The current demo account decides its inbox; notes from an earlier
        # account must never send the reviewer to the old one.
        local = demo.split("@", 1)[0]
        inbox = "https://www.mailinator.com/v4/public/inboxes.jsp?" + urllib.parse.urlencode({"to": local})
    else:
        match = MAILINATOR_URL.search(detail.get("notes") or "")
        if match:
            inbox = match.group(0).rstrip(".,")
    values = {
        "DEMO_ACCOUNT_EMAIL": demo,
        "MAILINATOR_PUBLIC_INBOX_URL": inbox,
        "REVIEW_CONTACT_EMAIL": (detail.get("contactEmail") or "").strip(),
        "REVIEW_CONTACT_PHONE": (detail.get("contactPhone") or "").strip(),
    }
    for name, variable in REVIEW_ENV_VALUES.items():
        values[name] = (env.get(variable) or "").strip()
    used = set(PLACEHOLDER.findall(template))
    unknown = sorted(used - set(values))
    if unknown:
        raise PackageError(f"{', '.join(unknown)}: no source for these placeholders in the notes template")
    missing = sorted(name for name in used if not values[name])
    if missing:
        where = [
            f"{name} (set {REVIEW_ENV_VALUES[name]})" if name in REVIEW_ENV_VALUES
            else f"{name} (fill it in App Store Connect App Review Information)"
            for name in missing
        ]
        raise PackageError("App Review notes are not written while these are empty: " + ", ".join(where))
    notes = PLACEHOLDER.sub(lambda m: values[m.group(1)], template).strip() + "\n"
    if len(notes) > NOTES_LIMIT:
        raise PackageError(f"rendered notes are {len(notes)} characters; App Store Connect allows {NOTES_LIMIT}")
    return notes


def sync_notes(api: Api, app: str, version: str, template_path: Path, dry_run: bool) -> bool:
    vid = version_id(api, app, version)
    body = api.get(f"/v1/appStoreVersions/{vid}/appStoreReviewDetail")
    data = body.get("data")
    if not data:
        raise PackageError(f"version {version} has no App Review Information; fill it in App Store Connect")
    detail = data.get("attributes") or {}
    notes = render_notes(template_path.read_text(encoding="utf-8"), detail)
    if (detail.get("notes") or "").strip() == notes.strip():
        note("App Review notes already match the repository")
        return False
    if dry_run:
        note("App Review notes differ from the repository (dry run, not written)")
        return True
    api.request("PATCH", f"/v1/appStoreReviewDetails/{data['id']}", {
        "data": {"type": "appStoreReviewDetails", "id": data["id"], "attributes": {"notes": notes}},
    })
    note(f"App Review notes for {version} written from {template_path.name}")
    return True


# --- sync-listing ------------------------------------------------------------


def version_listing(version: str, metadata_dir: Path = VERSION_METADATA_DIR) -> dict:
    """The en-US listing in git: its supportUrl applies to every locale."""
    path = metadata_dir / version / "en-US.json"
    try:
        listing = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise PackageError(f"{path}: cannot read the listing ({error})") from None
    url = (listing.get("supportUrl") or "").strip()
    if not url.startswith("https://"):
        raise PackageError(f"{path}: supportUrl must be an https URL, got {url!r}")
    return listing


def sync_listing(api: Api, app: str, version: str, listing: dict, dry_run: bool) -> list[str]:
    support_url = listing["supportUrl"].strip()
    vid = version_id(api, app, version)
    path = f"/v1/appStoreVersions/{vid}/appStoreVersionLocalizations?limit=50"
    localizations = api.get_all(path)
    if not localizations:
        raise PackageError(f"version {version} has no localizations")
    for item in localizations:
        attrs = item.get("attributes") or {}
        locale = attrs.get("locale") or item["id"]
        if (attrs.get("supportUrl") or "").strip() == support_url:
            continue
        if dry_run:
            note(f"{locale}: supportUrl differs from the repository (dry run, not written)")
            continue
        api.request("PATCH", f"/v1/appStoreVersionLocalizations/{item['id']}", {
            "data": {"type": "appStoreVersionLocalizations", "id": item["id"], "attributes": {"supportUrl": support_url}},
        })
        note(f"{locale}: supportUrl written from the repository")
    # Read back after a write too: a write that did not take fails here.
    current = localizations if dry_run else api.get_all(path)
    wrong = []
    for item in current:
        attrs = item.get("attributes") or {}
        if (attrs.get("supportUrl") or "").strip() != support_url:
            wrong.append(f"{attrs.get('locale') or item['id']} supportUrl is {attrs.get('supportUrl')!r}, not {support_url}")
    for line in wrong:
        note("BLOCKING: " + line)
    if not wrong:
        note(f"all {len(current)} locale(s) of {version} use Support URL {support_url}")
    return wrong


# --- preflight ---------------------------------------------------------------

# Production sign-in (Stack Auth), as the App Store build signs in: AuthConfig.swift's
# productionProjectId and the magic-link callback (tests/test_asc_review_package.py checks both
# against Packages/Shared/CmuxAuthRuntime). Production takes no publishable client key.
STACK_API_BASE = "https://api.stack-auth.com"
STACK_PRODUCTION_PROJECT_ID = "9790718f-14cd-4f7e-824d-eaf527a82b82"
STACK_CALLBACK_URL = "https://cmux.com/auth/callback"
# The app gives the review demo to this address (CmuxMobileAuthModel.reviewDemoAccountEmail).
DEMO_ACCOUNT_SOURCE = "CmuxMobileKit/Sources/CmuxMobileAuth/CmuxMobileAuthModel.swift"
DEMO_ACCOUNT_CONSTANT = re.compile(r'\breviewDemoAccountEmail\s*=\s*"([^"]+)"')
AGE_RATING_RECORD = "AppStoreReview/age-rating.json"
# A reviewer may be signing in now: a new code would be the newest email in the public inbox,
# the one the notes tell the reviewer to type.
REVIEWER_SIGNING_IN_STATES = frozenset({"WAITING_FOR_REVIEW", "IN_REVIEW"})


def stack_base() -> str:
    override = os.environ.get("CMUX_STACK_API_BASE_URL")
    if not override:
        return STACK_API_BASE
    if urllib.parse.urlsplit(override).hostname not in {"127.0.0.1", "::1", "localhost"}:
        raise PackageError("CMUX_STACK_API_BASE_URL is restricted to loopback tests")
    return override.rstrip("/")


def app_demo_account(source_root: Path) -> str:
    """The address the app gives the review demo to, read from the judged source as data."""
    path = source_root / "cmux-next-ios" / DEMO_ACCOUNT_SOURCE
    try:
        match = DEMO_ACCOUNT_CONSTANT.search(path.read_text(encoding="utf-8"))
    except OSError as error:
        raise PackageError(f"cannot read {DEMO_ACCOUNT_SOURCE} ({error.strerror})") from None
    if not match:
        raise PackageError(f"{DEMO_ACCOUNT_SOURCE} names no reviewDemoAccountEmail")
    return match.group(1).strip().lower()


def send_sign_in_code(email: str, timeout: int) -> tuple[bool, str]:
    """Production sign-in emails `email` a code, as "Continue with email" does: (sent, why not).
    Sign-up is open, so a deleted demo account gets a code too and is made again by the sign-in."""
    body = json.dumps({"email": email, "callback_url": STACK_CALLBACK_URL}).encode()
    req = urllib.request.Request(stack_base() + "/api/v1/auth/otp/send-sign-in-code", data=body, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("X-Stack-Project-Id", STACK_PRODUCTION_PROJECT_ID)
    req.add_header("X-Stack-Access-Type", "client")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            answer = json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as error:
        try:
            code = str((json.loads(error.read() or b"{}") or {}).get("code") or "unknown")
        except ValueError:
            code = "unknown"
        # Only the status and Stack's scalar code: the body could echo the request.
        return False, f"HTTP {error.code} ({code})"
    except (urllib.error.URLError, TimeoutError, ValueError) as error:
        return False, f"no answer ({type(error).__name__})"
    if not isinstance(answer, dict) or not answer.get("nonce"):
        return False, "an answer without a nonce"
    return True, ""


def preflight(api: Api, app: str, version: str, source_root: Path, send_code: bool) -> dict:
    """Read-only in App Store Connect: the version's App Review Information names the demo account
    the app gives the demo to, production sign-in sends that address a code (skipped with
    send_code False, and while a reviewer may be signing in), and App Store Connect's age rating
    answers are the ones AppStoreReview/age-rating.json records. Returns {"issues": [...],
    "checked": [...]}, each issue with a severity app_review_gate.py report reads ("error" blocks)."""
    issues: list[dict] = []
    checked: list[str] = []

    def issue(code: str, message: str, severity: str = "error") -> None:
        issues.append({"severity": severity, "code": code, "message": message, "resource": app})

    # The demo account (2.1): named in App Store Connect, the one the app knows, and able to sign in.
    query = urllib.parse.urlencode({"filter[versionString]": version, "filter[platform]": "IOS", "limit": "5"})
    versions = api.get(f"/v1/apps/{app}/appStoreVersions?{query}").get("data") or []
    if not versions:
        issue("review.demo_account.version", f"App Store version {version} not found for app {app}")
    else:
        vid = versions[0]["id"]
        state = str((versions[0].get("attributes") or {}).get("appStoreState") or "")
        detail = (api.get(f"/v1/appStoreVersions/{vid}/appStoreReviewDetail").get("data") or {}).get("attributes") or {}
        named = str(detail.get("demoAccountName") or "").strip().lower()
        expected = app_demo_account(source_root)
        checked.append("review.demo_account")
        if not detail.get("demoAccountRequired") or not named:
            issue("review.demo_account.missing",
                  f"version {version}'s App Review Information gives no demo account; the reviewer cannot sign in")
        elif named != expected:
            issue("review.demo_account.unknown",
                  f"App Store Connect's demo account is {named}, but the app gives the review demo only to "
                  f"{expected} (CmuxMobileAuthModel.reviewDemoAccountEmail): the reviewer would get an empty account")
        elif not send_code:
            issue("review.demo_account.sign_in", "the demo account's sign-in was not tried (--no-send-code)", "info")
        elif state in REVIEWER_SIGNING_IN_STATES:
            issue("review.demo_account.sign_in",
                  f"the demo account's sign-in was not tried: version {version} is {state}, and a new code would be "
                  "the newest email in the inbox the reviewer reads", "info")
        else:
            checked.append("review.demo_account.sign_in")
            sent, why = send_sign_in_code(named, api.timeout)
            if not sent:
                issue("review.demo_account.sign_in",
                      f"production sign-in sent {named} no code ({why}): the reviewer cannot sign in to the demo account")
    # The age rating (2.3.6): App Store Connect's answers are the recorded ones.
    record_path = source_root / "cmux-next-ios" / AGE_RATING_RECORD
    try:
        recorded = json.loads(record_path.read_text(encoding="utf-8"))["answers"]
    except (OSError, ValueError, KeyError, TypeError):
        recorded = None
    if not isinstance(recorded, dict):
        issue("age_rating.unrecorded", f"cmux-next-ios/{AGE_RATING_RECORD} records no answers")
    else:
        infos = api.get(f"/v1/apps/{app}/appInfos").get("data") or []
        # The app info a submission edits: not the one already live, when there are two.
        info = next((i for i in infos if (i.get("attributes") or {}).get("state") != "READY_FOR_DISTRIBUTION"),
                    infos[0] if infos else None)
        live = (api.get(f"/v1/appInfos/{info['id']}/ageRatingDeclaration").get("data") or {}).get("attributes") if info else None
        checked.append("age_rating")
        if not isinstance(live, dict):
            issue("age_rating.unread", f"app {app} has no age rating declaration in App Store Connect")
        else:
            for key in sorted(live):
                if key not in recorded:
                    issue("age_rating.unrecorded",
                          f"App Store Connect answers {key}={live[key]!r}, which cmux-next-ios/{AGE_RATING_RECORD} does not record")
                elif live[key] != recorded[key]:
                    issue("age_rating.mismatch",
                          f"App Store Connect answers {key}={live[key]!r}, but cmux-next-ios/{AGE_RATING_RECORD} records "
                          f"{recorded[key]!r}: change one so they agree")
    return {"issues": issues, "checked": checked}


# --- CLI ---------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", default=os.environ.get("ASC_APP_ID", ""))
    parser.add_argument("--config", default="AppStore", choices=("AppStore", "TestFlight"),
                        help="the project.yml configuration whose version is the default --version: AppStore "
                             "(the public record) or TestFlight (cmux INTERNAL, --app 6791408425)")
    sub = parser.add_subparsers(dest="command", required=True)
    notes_p = sub.add_parser("sync-notes")
    notes_p.add_argument("--version", help="App Store version (default: MARKETING_VERSION in project.yml)")
    notes_p.add_argument("--template", type=Path,
                         help="notes template (default: the --config record's, review-notes-asc.txt for AppStore, "
                              "review-notes-asc-internal.txt for TestFlight)")
    notes_p.add_argument("--dry-run", action="store_true")
    support_p = sub.add_parser("sync-listing")
    support_p.add_argument("--version", help="App Store version (default: MARKETING_VERSION in project.yml)")
    support_p.add_argument("--dry-run", action="store_true")
    pre_p = sub.add_parser("preflight")
    pre_p.add_argument("--version", help="App Store version (default: MARKETING_VERSION in project.yml)")
    pre_p.add_argument("--source-root", type=Path, default=IOS_DIR.parent,
                       help="the judged source's checkout, read as data (default: this one)")
    pre_p.add_argument("--out", type=Path, help="write the result here (app_review_gate.py report --asc-validate)")
    pre_p.add_argument("--no-send-code", action="store_true",
                       help="check App Store Connect only; production sign-in emails the demo inbox no code")
    args = parser.parse_args(argv)

    if not re.fullmatch(r"[0-9]+", args.app or ""):
        parser.error("--app must be the numeric App Store Connect app id")
    try:
        version = args.version or marketing_version(config=args.config)
        api = Api()
        if args.command == "sync-notes":
            sync_notes(api, args.app, version, args.template or NOTES_TEMPLATES[args.config], args.dry_run)
            return 0
        if args.command == "sync-listing":
            listing = version_listing(version)
            return 1 if sync_listing(api, args.app, version, listing, args.dry_run) else 0
        if args.command == "preflight":
            result = preflight(api, args.app, version, args.source_root.resolve(), not args.no_send_code)
            for item in result["issues"]:
                note(f"{'BLOCKING' if item['severity'] == 'error' else 'note'}: {item['message']}")
            if not result["issues"]:
                note(f"preflight: {', '.join(result['checked'])} as expected")
            if args.out:
                args.out.write_text(json.dumps(result, indent=2) + "\n")
            return 1 if any(item["severity"] == "error" for item in result["issues"]) else 0
    except PackageError as error:
        note(f"error: {error}")
        if args.command == "preflight" and args.out:
            # The report reads this file: a preflight that could not finish blocks, never passes.
            args.out.write_text(json.dumps({"issues": [{"severity": "error", "code": "review.preflight.failed",
                                                        "message": f"the review preflight did not finish: {error}"}]}) + "\n")
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
