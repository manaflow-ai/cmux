#!/usr/bin/env python3
"""Mint this job's tokens from the CI pool Apps (one more GitHub API hour each, beside github.token).

    CI_POOL_APPS='[{"name":..,"app_id":..,"installation_id":..},...]'   (vars.CMUX_CI_POOL_APPS)
    CI_POOL_KEYS='-----BEGIN ... KEY-----...'  every pool's PEM, in CI_POOL_APPS's order (secrets.CMUX_CI_POOL_KEYS)
    CI_POOL_PERMISSIONS='{"actions":"write"}'  what this job's tokens may do (default: read the repo's contents)
    CI_POOL_TOKENS='ghs_... ghs_...'           tokens the key home already minted (secrets.CI_POOL_TOKEN_1, _2)
    python3 scripts/ci/ci_pool_tokens.py

Each token is masked, then written to $GITHUB_ENV: CI_POOL_GH_TOKEN (the first pool, drawn by headroom so runs spread
over the pools) and CI_POOL_GH_TOKEN_SPARES (the rest, space-separated). A job's step reads them as

    GH_TOKEN: ${{ env.CI_POOL_GH_TOKEN || github.token }}
    GH_TOKEN_SPARES: ${{ env.CI_POOL_GH_TOKEN_SPARES }} ${{ github.token }}

so its gh calls go out on a pool first and fall back to github.token (scripts/ci/gh_budget_wait.sh moves a
rate-limited call to the next pool at once). It never fails the job: no pool, a bad key or a refused mint prints one
line and writes nothing, and the step keeps github.token. The pool Apps and their secret are made by leo-workspace
tools/gh-app-new ci-add / ci-create / ci-publish (machines/gh-ci-pools.json).

CI_POOL_TOKENS are the quota-goblin pool Apps' one-repo tokens (leo-workspace machines/gh-app-roles.json
push.actions_secrets CI_POOL_TOKEN_*): the key home mints them, narrowed to manaflow-ai/cmux, and sets the secrets every
15 minutes, so no key is in this repository. Each is checked with GET /rate_limit (free, it counts against no hour):
a dead one (expired, revoked) or one with its hour spent is left out, and the rest join the minted pools.
Leo, 2026-11-25: "honestly, all of these + more warrant some fables and some dictators to drastically fix allllll
our ci." The minted pool never came (no CMUX_CI_POOL_APPS), so until these every wired step ran on
github.token alone and waited out its hour.
"""
from __future__ import annotations

import base64
import json
import os
import random
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
PEM_RE = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S)


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def app_jwt(app_id: int, pem: str, now: int) -> str:
    head = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iat": now - 60, "exp": now + 540, "iss": str(app_id)}).encode())
    with tempfile.NamedTemporaryFile("w", dir=os.environ.get("RUNNER_TEMP"), delete=False) as f:
        os.chmod(f.name, 0o600)
        f.write(pem)
        key = f.name
    try:
        sig = run_bounded(["openssl", "dgst", "-sha256", "-sign", key], input=f"{head}.{body}".encode(),
                             capture_output=True, timeout=20, check=True).stdout
    finally:
        os.unlink(key)
    return f"{head}.{body}.{b64url(sig)}"


def mint(app: dict, pem: str, repo: str, perms: dict, now: int) -> str:
    req = urllib.request.Request(
        f"{API}/app/installations/{int(app['installation_id'])}/access_tokens", method="POST",
        data=json.dumps({"repositories": [repo.split("/", 1)[1]], "permissions": perms}).encode(),
        headers={"Authorization": f"Bearer {app_jwt(int(app['app_id']), pem, now)}",
                 "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"})
    # A write: sent once (gh_http never repeats a POST), with a whole-call deadline.
    _, body, _ = gh_http.request(req, 20, raise_errors=True)
    token = json.loads(body).get("token")
    if not isinstance(token, str) or not token:
        raise ValueError("no token in GitHub's answer")
    return token


def core_left(token: str) -> int:
    """The token's core requests left this hour (GET /rate_limit costs none); raises when GitHub refuses it."""
    req = urllib.request.Request(f"{API}/rate_limit", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28"})
    # Asked again on a passing refusal (gh_http); a 401 (a dead token) raises at once.
    _, body, _ = gh_http.request(req, 10, raise_errors=True)
    core = json.loads(body)["resources"]["core"]
    left = int(core["remaining"])
    try:
        RATE[token] = left / max(60.0, float(core.get("reset") or 0) - time.time())
    except (TypeError, ValueError):
        pass
    return left


# Each probed token's headroom: core calls left per second until its reset. A token with many calls left but an hour
# that resets in seconds is worth less than its count; one that just reset is worth its whole hour.
RATE: dict[str, float] = {}


def spread(tokens: list[tuple[str, str]], seed: int) -> list[tuple[str, str]]:
    """Order tokens for this run: a draw weighted by headroom (RATE), so runs land on each App in proportion to what it
    has left and no App is drained while another sits idle. A token without a reading (a fresh mint) or equal readings:
    the run-id rotation."""
    if not tokens:
        return tokens
    rates = [RATE.get(t) for _, t in tokens]
    if None in rates or len(set(rates)) == 1:
        start = seed % len(tokens)
        return tokens[start:] + tokens[:start]
    rng = random.Random(seed)
    rest, out = list(tokens), []
    while rest:
        weights = [max(RATE[t], 1e-9) for _, t in rest]
        pick = rng.choices(range(len(rest)), weights=weights)[0]
        out.append(rest.pop(pick))
    return out


def given_tokens() -> tuple[list[tuple[str, str]], list[str]]:
    """(live CI_POOL_TOKENS as (name, token), why each other one was left out)."""
    live, said = [], []
    for i, token in enumerate((os.environ.get("CI_POOL_TOKENS") or "").split()):
        name = f"pool token {i + 1}"
        try:
            left = core_left(token)
        except urllib.error.HTTPError as err:
            said.append(f"{name}: HTTP {err.code}")
            continue
        except (OSError, ValueError, KeyError, TypeError) as err:
            said.append(f"{name}: {type(err).__name__}")
            continue
        if left <= 0:
            said.append(f"{name}: hour spent")
            continue
        print(f"::add-mask::{token}")
        live.append((name, token))
    return live, said


def write_env(tokens: list[tuple[str, str]]) -> None:
    env = os.environ.get("GITHUB_ENV")
    if tokens and env:
        tokens = spread(tokens, int(os.environ.get("GITHUB_RUN_ID") or 0))
        with open(env, "a", encoding="utf-8") as f:
            f.write(f"CI_POOL_GH_TOKEN={tokens[0][1]}\n")
            f.write(f"CI_POOL_GH_TOKEN_SPARES={' '.join(t for _, t in tokens[1:])}\n")


def announce(minted: int, given: list[tuple[str, str]], said: list[str]) -> None:
    """A workflow annotation, not only a log line, when a pool token is dead or the job is left on github.token alone.
    RC cmux-tui run 48672197751 on rc/v2.0.0 (2026-12-11): all 5 CI_POOL_TOKENs answered 401 (the key home's refresh had
    failed for an hour), the job fell back to github.token, whose hour was spent, and nothing on the run said so."""
    dead = [s for s in said if "HTTP 401" in s]
    if dead:
        print(f"::warning title=CI pool tokens expired::{', '.join(dead)}: the key home's Actions-secrets refresh "
              "(gh-app-token-secrets) did not renew them; NOW shows secret-refresh-failing or secret-expiring")
    if not minted and not given:
        print("::warning title=CI on github.token::no CI pool token is live"
              + (f" ({', '.join(said)})" if said else "")
              + "; this job's gh calls run on github.token, the repository's one shared hour")


def main() -> int:
    given, given_said = given_tokens()
    try:
        apps = json.loads(os.environ.get("CI_POOL_APPS") or "[]")
    except ValueError:
        apps = None
    pems = PEM_RE.findall(os.environ.get("CI_POOL_KEYS") or "")
    if not apps or not isinstance(apps, list) or not pems or len(pems) != len(apps):
        why = ("no pool App here (CMUX_CI_POOL_APPS or CMUX_CI_POOL_KEYS unset)" if not apps or not pems
               or not isinstance(apps, list) else f"{len(apps)} Apps but {len(pems)} keys")
        write_env(given)
        announce(0, given, given_said)
        print(f"ci pool: {why}; {len(given)} pool tokens live ({', '.join(n for n, _ in given) or 'none'})"
              + (f"; left out: {', '.join(given_said)}" if given_said else "")
              + ("; github.token is the last fallback" if given else "; the job keeps github.token"))
        return 0
    try:
        perms = json.loads(os.environ.get("CI_POOL_PERMISSIONS") or '{"contents":"read"}')
    except ValueError:
        print("ci pool: CI_POOL_PERMISSIONS is not JSON; the job keeps github.token")
        return 0
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    order = range(len(apps))
    now = int(time.time())
    tokens, said = [], []
    for i in order:
        name = str(apps[i].get("name") or f"pool {i + 1}")
        try:
            token = mint(apps[i], pems[i], repo, perms, now)
        except urllib.error.HTTPError as err:
            said.append(f"{name}: HTTP {err.code}")
            continue
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as err:
            said.append(f"{name}: {type(err).__name__}")
            continue
        print(f"::add-mask::{token}")
        tokens.append((name, token))
    write_env(tokens + given)
    announce(len(tokens), given, given_said + said)
    print(f"ci pool: {len(tokens)} of {len(apps)} pools minted ({', '.join(n for n, _ in tokens) or 'none'})"
          + (f"; not minted: {', '.join(said)}" if said else "")
          + f"; {len(given)} pool tokens live" + (f" (left out: {', '.join(given_said)})" if given_said else "")
          + "; github.token is the last fallback")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as err:  # noqa: BLE001 - a mint never fails the job
        print(f"ci pool: stopped ({type(err).__name__}); the job keeps github.token")
        sys.exit(0)
