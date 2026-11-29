"""The signed-in account's cached Claude login, for an unattended run's own app (cloud-chat-proof.py and
cloud-chat-matrix.py on CI).

A Cloud start gives the machine the person's Claude login when cmux holds one for the account
(harness_login.rs `step_and_reason`: a cached login installs on a DEV build with no prompt, and on a Release
build once the one-time consent says yes). The app keeps that login in the login Keychain under the
`cmux-cloud-secret` service, written by `cmux cloud secret set NAME` (CloudCredentialLogin.swift: `name`,
`store`, `load`). CI has no person to run `claude setup-token`, so the run stores the agent test account's
`CLAUDE_CODE_OAUTH_TOKEN` (a repository secret) there itself, the way the app would, and removes it when
it ends. The token is read from the environment only, goes to the CLI on stdin only, and is never printed.

A Cloud start's gate (CloudSetup.refusal) runs a Claude chat only when a connection serves Cloud (Settings >
Cloud: a `claude-token` connection, an API key, the organization's key) or the team's gateway does; a cached
login is not a connection. So the run also adds the token as the person's Claude connection, the way Settings
> Cloud's Set up Claude does (`cmux cloud connect claude --token-stdin`, the token on stdin), and takes it out
again when it ends (`cmux cloud connections --remove ID --keychain-account ACCOUNT`).
"""
from __future__ import annotations

import base64
import hashlib
import json
import subprocess
import time
import urllib.error
import urllib.request

TOKEN_ENV = "CLAUDE_CODE_OAUTH_TOKEN"
# The journey's login pool (claude-login-pool.ts): one `claude setup-token` login per line. The repository's
# CLAUDE_CODE_OAUTH_TOKEN is shared with claude.yml and a dozen journeys; its limit turned proof run 46236449453's
# start-chat (staging and prod, both past every machine step) into "API Error 429 rate limit".
POOL_ENV = "CMUX_JOURNEY_CLAUDE_OAUTH_POOL"
# The journey's own login (a cmux-next-cloud-journey environment secret, cloud-journey-prod's first choice). Proof run
# 46252005432's prod job saw no pool there, only the shared login, which answered 429 ("slot 0 of 1 spent").
JOURNEY_TOKEN_ENV = "CMUX_JOURNEY_CLAUDE_CODE_OAUTH_TOKEN"
ENVS = (POOL_ENV, JOURNEY_TOKEN_ENV, TOKEN_ENV)
PREFLIGHT_URL = "https://api.anthropic.com/v1/messages"
PREFLIGHT_MODEL = "claude-haiku-5-5"


def token_from(env) -> str:
    """The first candidate login (pool, the journey's login, then CLAUDE_CODE_OAUTH_TOKEN), unasked: what `valid` checks at parse time."""
    found = candidates(env)
    return found[0] if found else ""


def candidates(env) -> list[str]:
    """claude-login-pool.ts claudeLoginCandidates: the pool lines, the journey's own login, then CLAUDE_CODE_OAUTH_TOKEN;
    trimmed, each once."""
    out: list[str] = []
    for value in [*str(env.get(POOL_ENV) or "").splitlines(), env.get(JOURNEY_TOKEN_ENV), env.get(TOKEN_ENV)]:
        token = str(value or "").strip()
        if token and not token.startswith("#") and token not in out:
            out.append(token)
    return out


def classify(status: int, headers) -> tuple[str, str]:
    """claude-login-pool.ts classifyLoginProbe: ("ok"|"spent"|"invalid"|"unknown", a reason with no token)."""
    unified = "".join(c for c in str((headers or {}).get("anthropic-ratelimit-unified-status") or "") if c.isalnum() or c in "._-")
    reset = str((headers or {}).get("anthropic-ratelimit-unified-reset") or "")
    reset_words = f" resets {time.strftime('%Y-%m-%dT%H:%MZ', time.gmtime(int(reset)))}" if reset.isdigit() else ""
    if 200 <= status < 300:
        if unified == "rejected":
            return "spent", f"HTTP {status} unified=rejected{reset_words}"
        return "ok", f"HTTP {status}" + (f" unified={unified}" if unified else "")
    if status == 429:
        return "spent", "HTTP 429" + (f" unified={unified}" if unified else "") + reset_words
    if status in (401, 403):
        return "invalid", f"HTTP {status}"
    return "unknown", f"HTTP {status}"


def probe(token: str, timeout: float = 10.0) -> tuple[str, str]:
    """One max_tokens 1 request the way Claude Code signs in. Never raises, never prints the token."""
    request = urllib.request.Request(PREFLIGHT_URL, method="POST", data=json.dumps(
        {"model": PREFLIGHT_MODEL, "max_tokens": 1, "messages": [{"role": "user", "content": "."}]}).encode(), headers={
        "authorization": f"Bearer {token}", "anthropic-beta": "oauth-2025-04-20",
        "anthropic-version": "2023-06-01", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            return classify(answer.status, {k.lower(): v for k, v in answer.headers.items()})
    except urllib.error.HTTPError as error:
        return classify(error.code, {k.lower(): v for k, v in (error.headers or {}).items()})
    except Exception as error:  # network, timeout: the run still uses it, as before the pool
        return "unknown", f"no answer ({type(error).__name__})"


def pick(env, ask=None) -> tuple[str, list[str]]:
    """claude-login-pool.ts pickClaudeLogin: the first ok candidate, else the first unknown one, else "" (every
    one spent or refused). Also one public line per candidate asked: its slot and answer, never the token."""
    ask = ask or probe
    found = candidates(env)
    lines: list[str] = []
    first_unknown = ""
    for slot, token in enumerate(found):
        status, reason = ask(token)
        lines.append(f"slot {slot} of {len(found)} {status} ({reason})")
        if status == "ok":
            return token, lines
        if status == "unknown" and not first_unknown:
            first_unknown = token
    return first_unknown, lines


def valid(token: str) -> bool:
    """CloudCredentialTransfer.validate's Claude rule: a `claude setup-token` login, printable ASCII."""
    return (token.startswith("sk-ant-oat01-") and 32 <= len(token) <= 12_000
            and all(32 < ord(c) < 127 for c in token))


def name(user_id: str, team_id: str | None) -> str:
    """CloudCredentialLogin.name for Claude: the first 12 bytes of sha256("user:team-or-personal:"), in hex."""
    scope = hashlib.sha256(f"{user_id}:{team_id or 'personal'}:".encode()).digest()[:12].hex()
    return f"CLAUDE_TRANSFER_{scope}"


def names(status: dict) -> list[str]:
    """The entries a start reads for the account `auth.status` names: its team's, then its personal scope.
    Empty when the status names no user."""
    user_id = status.get("user_id")
    if not isinstance(user_id, str) or not user_id:
        return []
    team = status.get("team_id") if isinstance(status.get("team_id"), str) and status.get("team_id") else None
    return list(dict.fromkeys([name(user_id, team), name(user_id, None)]))


def envelope(token: str, now: float | None = None) -> str:
    """CloudCredentialLogin.store's envelope: {"created": T, "credential": BASE64}."""
    return json.dumps({"created": now if now is not None else time.time(),
                       "credential": base64.b64encode(token.encode()).decode()}, separators=(",", ":"))


def store(cli: str, env: dict, entry: str, token: str, timeout: int = 70) -> tuple[int, str]:
    """`cmux cloud secret set ENTRY` with the envelope on stdin. (exit code, stderr)."""
    try:
        done = subprocess.run([cli, "cloud", "secret", "set", entry], env=env, input=envelope(token),
                              capture_output=True, text=True, timeout=timeout)
        return done.returncode, done.stderr
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout}s"


def remove(cli: str, env: dict, entry: str, timeout: int = 30) -> tuple[int, str]:
    """`cmux cloud secret rm ENTRY`. (exit code, stderr)."""
    try:
        done = subprocess.run([cli, "cloud", "secret", "rm", entry], env=env, capture_output=True, text=True,
                              timeout=timeout)
        return done.returncode, done.stderr
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout}s"


# A just-launched app answers `cloud list-machines` before its acpmux daemon listens, and a connect verb never
# starts that daemon: the published NIGHTLY's first connect found no daemon at ~/.acpmux/acpmux.sock (tagged run
# 46214019386, proof-prod, 11-29). Ask again while the answer is that one refusal, up to this long.
DAEMON_WAIT_S = 90
NO_DAEMON = "cloud_connect.no_daemon"


def connect(cli: str, env: dict, token: str, label: str, timeout: int = 60,
            daemon_wait: float = DAEMON_WAIT_S, sleep=time.sleep, clock=time.monotonic) -> tuple[int, str, dict | None]:
    """`cmux cloud connect claude --token-stdin --json`: (exit code, stderr, {"id", "account"} to remove later
    or None). The answer names only the Keychain reference, never the token. A `cloud_connect.no_daemon`
    refusal is asked again every 3 s for `daemon_wait` seconds (the app's daemon still starting); its
    stderr then says how long it waited."""
    deadline = clock() + daemon_wait
    waited = 0
    while True:
        try:
            done = subprocess.run([cli, "cloud", "connect", "claude", "--token-stdin", "--label", label, "--json"],
                                  env=env, input=token, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, f"timed out after {timeout}s", None
        if done.returncode == 0 or NO_DAEMON not in (done.stderr or "") or clock() >= deadline:
            break
        waited += 1
        sleep(3)
    if done.returncode != 0 and waited:
        done = subprocess.CompletedProcess(done.args, done.returncode, done.stdout,
                                           f"{done.stderr.rstrip()} (asked {waited + 1} times over {daemon_wait:.0f}s)")
    added = None
    if done.returncode == 0:
        try:
            answer = json.loads(done.stdout)
        except ValueError:
            answer = {}
        if isinstance(answer, dict) and isinstance(answer.get("result"), dict):
            answer = answer["result"]  # the CLI's `{"result": ...}` envelope, where one wraps it
        connection = answer.get("connection") if isinstance(answer, dict) else None
        account = ((answer.get("keychain") or {}).get("account") if isinstance(answer, dict) else None)
        if isinstance(connection, dict) and isinstance(connection.get("id"), str):
            added = {"id": connection["id"], "account": account if isinstance(account, str) else None,
                     "serves_cloud": connection.get("serves_cloud") is True}
    return done.returncode, done.stderr, added


def disconnect(cli: str, env: dict, added: dict, timeout: int = 30) -> tuple[int, str]:
    """`cmux cloud connections --remove ID [--keychain-account ACCOUNT]`. (exit code, stderr)."""
    words = [cli, "cloud", "connections", "--remove", added["id"]]
    if added.get("account"):
        words += ["--keychain-account", added["account"]]
    try:
        done = subprocess.run(words, env=env, capture_output=True, text=True, timeout=timeout)
        return done.returncode, done.stderr
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout}s"
