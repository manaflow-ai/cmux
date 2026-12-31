"""The Cloud chat proof's model stub (cloud-chat-proof.py --model-stub).

Leo, 2026-11-29: "honestly can't we just simulate the response tho" / "like we dont need to check if anthropic is up
or down so"; 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a handle on
what kinds of tools and folders they expect at this point".

Everything in the proof stays real (the account's sign-in, the published app, the folder copy, the machine, the agent
start, the reply read back, the kill) except the model endpoint: the shared model stub (tests/fixtures/model-stub) on
the machine's loopback, the one cloud-journey.ts runs. The stub plays the turn a real agent makes for the proof's
prompt (a shell read of the folder's file, the browser on the machine, a reply built only from those tool results),
so the reply still proves the folder reached the agent and the browser ran there, and the stub's log proves the login
the proof passed reached the agent process (each model request's credential SHA-256).

The login is made up, so no real credential exists: a `claude setup-token` shape for Claude, unsigned ChatGPT JWTs
for Codex (cloud-journey.ts stubCodexAuth's shape).
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import signal
import re
import secrets
import shlex
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STUB_PY = ROOT / "tests/fixtures/model-stub/model_stub.py"
CODEX_CONFIG = ROOT / "tests/fixtures/model-stub/codex_stub_config.py"
GUEST_HOME = "/home/cmux"
GUEST_DIR = "/home/cmux/.cmux"
STUB_FILE = f"{GUEST_DIR}/proof-model-stub.py"
SCRIPT_FILE = f"{GUEST_DIR}/proof-model-stub.json"
LOG_FILE = f"{GUEST_DIR}/proof-model-stub.log"
READY_FILE = f"{GUEST_DIR}/proof-model-stub.ready"
# Codex's OAuth client: acpmux's CODEX_CLIENT_ID (cmux-tui/crates/acpmux/src/chatgpt/mod.rs); a test pins the two.
CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
ACPMUX_CODEX_CLIENT_RS = ROOT / "cmux-tui/crates/acpmux/src/chatgpt/mod.rs"
# acpmux saves a Claude login with this prefix without asking Anthropic (key_check.rs
# MODEL_STUB_CLAUDE_TOKEN_PREFIX; a test pins the two), so the made-up login can be added as a connection.
CLAUDE_LOGIN_PREFIX = "sk-ant-oat01-proofstub"
ACPMUX_KEY_CHECK_RS = ROOT / "cmux-tui/crates/acpmux/src/key_check.rs"
# Where a Cloud machine records each agent's own-or-team choice (acpmux codex_cloud_auth.rs CHOICE_DIR under the
# guest's home; cloud-journey.ts GUEST_AGENT_AUTH_DIR; a test pins the three). Named once, so set_guest_home
# moves it without a second literal (check-state-roots.sh counts each).
CHOICE_UNDER_HOME = ".config/cmux/agent-auth"
CLAUDE_CHOICE_DIR = f"/home/cmux/{CHOICE_UNDER_HOME}"


def claude_login() -> str:
    """A made-up `claude setup-token` login (claude_login_cache.valid's shape)."""
    return CLAUDE_LOGIN_PREFIX + secrets.token_hex(24)


def codex_login(now: float | None = None) -> str:
    """A made-up Codex ChatGPT sign-in (auth.json), cloud-journey.ts stubCodexAuth's shape."""
    seed = secrets.token_hex(16)
    now = time.time() if now is None else now

    def b64(o: object) -> str:
        return base64.urlsafe_b64encode(json.dumps(o, separators=(",", ":")).encode()).decode().rstrip("=")

    # acpmux's import (cmux-tui/crates/acpmux/src/chatgpt/import.rs, jwt::unverified) takes only an ID token whose
    # `aud` names Codex's OAuth client and which has a `sub`; without them every staging and prod proof stopped at
    # "import codex chatgpt connection: chatgpt.wrong_client" (run 46450289766) once #69707 put the nightly on this stub.
    claims = {"aud": CODEX_CLIENT_ID, "sub": f"proofstub|user_{seed[:8]}",
              "email": "proof-stub@cmux.invalid", "exp": int(now) + 30 * 86400,
              "https://api.openai.com/auth": {"chatgpt_plan_type": "pro", "chatgpt_account_id": "acct_proofstub",
                                              "chatgpt_user_id": f"user_{seed[:8]}"}}

    def jwt(extra: dict) -> str:
        return f"{b64({'alg': 'none', 'typ': 'JWT'})}.{b64({**claims, **extra})}.proofstub"

    return json.dumps({"OPENAI_API_KEY": None,
                       "tokens": {"id_token": jwt({}), "access_token": jwt({"jti": f"proofstub-{seed}"}),
                                  "refresh_token": f"proofstub-refresh-{seed}", "account_id": "acct_proofstub"},
                       "last_refresh": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))})



def machine_create_input(name: str) -> str:
    messages = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "cloud-chat-proof", "version": "1"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
         "params": {"name": "machine_create", "arguments": {"name": name}}},
    ]
    return "".join(json.dumps(m) + "\n" for m in messages)


def machine_create_result(returncode: int, stdout: str, stderr: str) -> tuple[int, str, str]:
    for line in stdout.splitlines():
        try:
            response = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(response, dict) or response.get("id") != 2:
            continue
        if response.get("error"):
            return returncode or 1, "", json.dumps(response["error"])
        result = response.get("result")
        if not isinstance(result, dict):
            break
        answer = result.get("structuredContent")
        if not isinstance(answer, dict):
            break
        if result.get("isError") or answer.get("error"):
            return returncode or 1, "", json.dumps(answer.get("error") or answer)
        return returncode, json.dumps(answer), stderr
    return returncode or 1, "", stderr or "machine_create returned no structured reply"


def create_machine(bridge: str, env: dict, name: str, timeout: int = 900) -> tuple[int, str, str]:
    """Allocate the fixture without starting an agent before its model endpoint exists.

    The published bridge exposes machine_create through its full MCP catalog. This uses
    the same app token and backend as the chat, including the server's machine admission.
    """
    try:
        done = subprocess.run([bridge, "mcp", "--all"], env=env, capture_output=True, text=True,
                              input=machine_create_input(name), timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "", f"machine_create timed out after {timeout}s"
    except OSError as err:
        return 127, "", f"no Cloud v2 command line in the app: {err}"
    return machine_create_result(done.returncode, done.stdout, done.stderr)


def bearer(claude: bool, login: str) -> str:
    """What the agent sends the model endpoint for LOGIN: Claude's token, Codex's ChatGPT access token."""
    return login if claude else json.loads(login)["tokens"]["access_token"]


def browser_shell(browser_url: str) -> str:
    """The shell that opens the page in the machine's browser and prints the title the browser rendered.

    agent-browser first; when it is missing or reads no title, each headless Chromium the machine ships. Run
    48136781935 prod: the machine profile had no agent-browser. Runs 48498004674 (staging) and its prod leg: the
    browser step navigated but read no title, every day since the fallback landed, and the reason was nowhere,
    because agent-browser present but failing never reached Chromium, and Chromium in a machine's container takes no
    sandbox (`--no-sandbox`). The page's title only: example.com has no h1 any more (2026-12-08). With no title the
    step prints "no browser read the page" and each browser's last error lines and exits non-zero, so the proof
    fails on it and its events say why. Each browser is bounded (`timeout 90` where the machine has it), so one that
    hangs leaves the next one its turn."""
    url = shlex.quote(browser_url)
    return (f"u={url}; t=; l=$(mktemp -d); to=; command -v timeout >/dev/null 2>&1 && to='timeout 90'; "
            "if command -v agent-browser >/dev/null 2>&1; then "
            "$to agent-browser open \"$u\" >\"$l/agent-browser\" 2>&1 && "
            "t=$($to agent-browser get title 2>>\"$l/agent-browser\" | head -n 1); fi; "
            "for c in chromium-browser chromium google-chrome; do [ -n \"$t\" ] && break; "
            "command -v \"$c\" >/dev/null 2>&1 || continue; d=$(mktemp -d); "
            "dom=$($to \"$c\" --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --user-data-dir=\"$d\" "
            "--dump-dom \"$u\" 2>\"$l/$c\" | tr '\\n' ' '); rm -rf \"$d\"; "
            "t=$(printf '%s\\n' \"$dom\" | grep -o '<title>[^<]*' | sed 's/^<title>//' | head -n 1); done; "
            "if [ -n \"$t\" ]; then rm -rf \"$l\"; printf '%s\\n' \"$t\"; else echo 'no browser read the page'; "
            "for f in \"$l\"/*; do [ -f \"$f\" ] && { echo \"${f##*/}:\"; tail -n 4 \"$f\"; }; done; "
            "rm -rf \"$l\"; exit 1; fi")


def script(browser_url: str, marker: str, folder_file: str | None,
           empty_file: str | None = None, empty_word: str | None = None, *, codex: bool = False) -> dict:
    """The turn a real agent makes for the proof's prompt, as stub steps: the folder's file read by shell (Claude's
    Bash, Codex's exec_command), the page opened and read with agent-browser, then the one-line reply built only from
    those tool results. A folder that never arrived or a browser that never ran leaves the word or the title out of
    the reply, and the proof's own reply and browser-event checks fail on it."""
    steps: list[dict] = []
    if folder_file:
        steps.append({"shell": f"cat {shlex.quote(folder_file)}"})
    if empty_file:
        # --empty-folder: what a real agent does for its this_folder ask: learn its working folder, call this_folder
        # (the cmux-cloud-repos MCP tool) with it, write the word's file there, and say projected= as the tool said.
        steps.append({"shell": "pwd"})
        steps.append({"tool": {"name_match": "this_folder$", "input": {"path": "{{result.0~^\\s*(/\\S*)}}"}}})
        steps.append({"shell": f"printf '%s\\n' {shlex.quote(empty_word or '')} > {shlex.quote(empty_file)} && "
                               "grep -q 'is a live projection' <<'CMUX_THIS_FOLDER'\n{{result.1}}\nCMUX_THIS_FOLDER\n"
                               "[ $? -eq 0 ] && echo projected=true || echo projected=false"})
    steps.append({"shell": browser_shell(browser_url)})
    b = len(steps) - 1
    # The stub renderer strips the result before matching. A title on its own has no trailing newline.
    reply = f"{marker} title={{{{result.{b}~^([^\\r\\n]+)}}}}"
    if folder_file:
        reply += " folder={{result.0~(folder[0-9a-f]+)}}"
    if empty_file:
        reply += "\n{{result.2~(projected=(?:true|false))}} {{result.1~^\\s*(.*?)\\s*$}}"
    if codex:
        # Codex ACP can send a warning as text. Cloud concatenates text chunks verbatim.
        reply = "\n" + reply
    steps.append({"text": reply})
    return {"version": 1, "steps": steps}


def codex_config_program() -> str:
    """cloud-journey.ts codexStubConfig(): the program it reads (tests/fixtures/model-stub/codex_stub_config.py), so the
    journey, the move matrix and the proof point Codex the same way."""
    return CODEX_CONFIG.read_text(encoding="utf-8").rstrip()


# cloud-journey.ts claudeStubSettingsProgram's effect: Claude Code's settings.json env points it at the stub (settings
# env wins over the launch's own). argv: the stub's port, then (claude_key) the made-up login.
#
# With a key, the machine's Claude runs on its own login, the made-up one, and the agent-auth `claude` choice says
# so. A Cloud machine never holds a Claude login from the Mac (acpmux claude_auth.rs compose_cloud): with no sign-in
# of its own and no recorded choice its Claude takes the team route (claude_cloud_auth.rs team_or_own), whose
# `--settings` pins the Cloud service's edge over settings.json, so the stub's base URL was never read and the
# made-up login went to the edge (runs 46915890340, 47139937262, 47364826152: "chat.turn_failed: ... reaches Claude
# through the Cloud service ... 401 OAuth access token is invalid", stub log empty). cloud-journey.ts writes the
# same `own` choice and a key of its own for the same reason.
CLAUDE_SETTINGS_PROGRAM = "\n".join([
    "import json, pathlib, sys",
    "p = pathlib.Path('/home/cmux/.claude/settings.json')",
    "c = json.loads(p.read_text()) if p.exists() else {}",
    "c.setdefault('env', {})['ANTHROPIC_BASE_URL'] = 'http://127.0.0.1:' + sys.argv[1]",
    "if len(sys.argv) > 2 and sys.argv[2]:",
    "    c['env']['ANTHROPIC_API_KEY'] = sys.argv[2]",
    # Cloud v2 hands each session the model route's ANTHROPIC_AUTH_TOKEN (cloud-ts model-route.ts routeEnv); settings
    # env wins over it, so the stub gets the made-up login and the route token goes nowhere.
    "    c['env']['ANTHROPIC_AUTH_TOKEN'] = sys.argv[2]",
    f"    d = pathlib.Path({CLAUDE_CHOICE_DIR!r})",
    "    d.mkdir(parents=True, exist_ok=True)",
    "    (d / 'claude').write_text('own\\n')",
    "p.parent.mkdir(parents=True, exist_ok=True)",
    "p.write_text(json.dumps(c))",
    "print('settings.json base URL: http://127.0.0.1:' + sys.argv[1])",
])


def set_guest_home(home: str) -> None:
    """Point every guest path at HOME: a Cloud v2 machine's home is the one its `cloud exec` says (`$HOME`), not
    always the first Cloud's /home/cmux."""
    global GUEST_HOME, GUEST_DIR, STUB_FILE, SCRIPT_FILE, LOG_FILE, READY_FILE, CLAUDE_CHOICE_DIR
    global CLAUDE_SETTINGS_PROGRAM, LOG_COMMAND
    home = home.rstrip("/") or "/"
    if not home.startswith("/") or any(ch in home for ch in "'\"\\\n"):
        raise ValueError(f"not a guest home: {home!r}")
    CLAUDE_SETTINGS_PROGRAM = CLAUDE_SETTINGS_PROGRAM.replace(GUEST_HOME + "/", home + "/")
    GUEST_HOME = home
    GUEST_DIR = f"{home}/.cmux"
    STUB_FILE = f"{GUEST_DIR}/proof-model-stub.py"
    SCRIPT_FILE = f"{GUEST_DIR}/proof-model-stub.json"
    LOG_FILE = f"{GUEST_DIR}/proof-model-stub.log"
    READY_FILE = f"{GUEST_DIR}/proof-model-stub.ready"
    CLAUDE_CHOICE_DIR = f"{home}/{CHOICE_UNDER_HOME}"
    LOG_COMMAND = f"cat {shlex.quote(LOG_FILE)} 2>/dev/null; true"


# acpmux's claude_token.add asks Anthropic about a pasted Claude token and refuses one it does not know, as it does
# the made-up one (runs 46450242852, 46450289766: "add claude connection: Anthropic refused this Claude token").
# The app's daemon asks this runner's own stub instead (key_check.rs ACPMUX_CI_ANTHROPIC_CHECK_BASE, loopback only),
# whose GET /v1/models answers 200.
CHECK_BASE_ENV = "ACPMUX_CI_ANTHROPIC_CHECK_BASE"


def start_check_stub(home: str, wait_s: float = 15.0) -> tuple[subprocess.Popen | None, str, str]:
    """The runner's own stub for the daemon's Claude token check: (process, base URL, why it did not start)."""
    ready = Path(home, "check-stub.ready")
    errlog = Path(home, "check-stub.err")

    def stderr_tail() -> str:
        try:
            tail = errlog.read_text(encoding="utf-8", errors="replace").strip()[-600:]
        except OSError:
            return ""
        return f": {tail}" if tail else ""

    if not STUB_PY.is_file():
        return None, "", f"the check stub is not checked out: {STUB_PY}"
    try:
        with open(errlog, "wb") as err_f:
            proc = subprocess.Popen([sys.executable, "-I", str(STUB_PY), "--port", "0", "--ready-file", str(ready)],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=err_f,
                                    start_new_session=True)
    except OSError as err:
        return None, "", f"the check stub did not start: {err}"
    deadline = time.monotonic() + wait_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)  # what the exited stub left in its own group
            except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
                pass
            return None, "", f"the check stub exited {proc.returncode}{stderr_tail()}"
        try:
            port = int(json.loads(ready.read_text())["port"])
            return proc, f"http://127.0.0.1:{port}", ""
        except (OSError, ValueError, KeyError, TypeError):
            time.sleep(0.2)
    try:
        os.killpg(proc.pid, signal.SIGKILL)  # its own group (start_new_session): its children too
    except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
        pass
    return None, "", f"the check stub wrote no port in {wait_s:.0f} s{stderr_tail()}"


# The machine's daemon sets the start's team route and delivered login aside while this file names a loopback stub
# (acpmux key_check.rs CI_MODEL_STUB_FILE, under CLAUDE_CHOICE_DIR; a test pins the two): the app picks the team
# route itself for a team account, so without it both agents' made-up logins went to the Cloud service and to
# ChatGPT (401, the stub logged no request) however settings.json and the `own` choice pointed.
CI_MODEL_STUB_FILE = "ci-model-stub"


def ci_marker_command(port: str) -> str:
    """Shell that writes the CI model stub marker for PORT (a number, or "$port" expanded by the shell)."""
    path = shlex.quote(CLAUDE_CHOICE_DIR + "/" + CI_MODEL_STUB_FILE)
    return (f"mkdir -p {shlex.quote(CLAUDE_CHOICE_DIR)} && "
            f"printf 'http://127.0.0.1:%s\\n' \"{port}\" > {path}")


def install_command(claude: bool, nonce: str, turn: dict, claude_key: str = "", codex_auth: str = "") -> str:
    """One shell command for `cmux cloud exec`: write the stub and its script, start it on a free loopback port, check
    it answers with NONCE, and point the agent at it (Claude Code's settings.json ANTHROPIC_BASE_URL, or the journey's
    Codex model provider). CLAUDE_KEY, a made-up login (claude_login), becomes the machine's own Claude key
    (CLAUDE_SETTINGS_PROGRAM); a real login is refused, so none is ever written to a machine. Its last line is
    "stub-ready PORT"."""
    if claude_key and not claude_key.startswith(CLAUDE_LOGIN_PREFIX):
        raise ValueError("install_command takes only the model stub's made-up Claude login")
    if codex_auth and "proofstub" not in json.loads(codex_auth)["tokens"]["access_token"]:
        raise ValueError("install_command takes only the model stub's made-up Codex login")
    stub_b64 = base64.b64encode(STUB_PY.read_bytes()).decode()
    script_b64 = base64.b64encode(json.dumps(turn).encode()).decode()
    q = shlex.quote
    program = CLAUDE_SETTINGS_PROGRAM if claude else codex_config_program()
    program_b64 = base64.b64encode(program.encode()).decode()
    return (
        f"set -e; mkdir -p {q(GUEST_DIR)}; "
        f"printf %s {q(stub_b64)} | base64 -d > {q(STUB_FILE)}; "
        f"printf %s {q(script_b64)} | base64 -d > {q(SCRIPT_FILE)}; "
        f"printf %s {q(program_b64)} | base64 -d > {q(GUEST_DIR + '/proof-model-stub-point.py')}; "
        f"rm -f {q(LOG_FILE)} {q(READY_FILE)}; "
        f"nohup setsid python3 {q(STUB_FILE)} --port 0 --script {q(SCRIPT_FILE)} --nonce {q(nonce)} --log {q(LOG_FILE)} "
        f"--ready-file {q(READY_FILE)} >{q(LOG_FILE + '.out')} 2>&1 </dev/null & "
        f"for i in $(seq 100); do [ -s {q(READY_FILE)} ] && break; sleep 0.2; done; "
        f"port=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"port\"])' {q(READY_FILE)} 2>/dev/null || true); "
        f"if [ -z \"$port\" ] || ! curl -fsS -m 3 \"http://127.0.0.1:$port/__stub/info\" | grep -q {q(nonce)}; then "
        f"echo stub-down; tail -5 {q(LOG_FILE + '.out')}; exit 1; fi; "
        f"python3 {q(GUEST_DIR + '/proof-model-stub-point.py')} \"$port\""
        f"{' ' + q(claude_key) if claude and claude_key else ''}"
        f"{' ' + q(GUEST_HOME + '/.codex/config.toml') if not claude else ''}; "
        # Cloud v2 sends a Codex start no login of the Mac's (--no-model-login): the made-up ChatGPT sign-in is the
        # machine's own, so `requires_openai_auth` sends it to the stub, and the verdict finds it there.
        + (f"mkdir -p {q(GUEST_HOME + '/.codex')} && umask 077 && printf %s {q(base64.b64encode(codex_auth.encode()).decode())}"
           f" | base64 -d > {q(GUEST_HOME + '/.codex/auth.json')}; " if not claude and codex_auth else "")
        + f"{ci_marker_command('$port')}; "
        f"echo \"stub-ready $port\""
    )


def keep_command(port: str, claude_key: str = "") -> str:
    """Run right before the start: "@@stub-kept" when settings.json still points Claude at the stub on PORT (and, with a
    key, the `own` choice stays), else "@@stub-lost" with the file's inode and mtime, then the point program again.
    cloud-journey.ts stubSettingsKeepProgram does the same for the journey (incident hosted#1677: on a warm machine
    whose daemon restarted, settings.json lost the stub's base URL between the stub step and the start). The proof
    had no such step: run 47475882771's turn went to the Cloud edge with the made-up login ("401 OAuth access token
    is invalid") and the stub logged no request."""
    q = shlex.quote
    settings = f"{GUEST_HOME}/.claude/settings.json"
    check = ("import json,sys; c=json.load(open(sys.argv[1])); "
             "sys.exit(0 if (c.get('env') or {}).get('ANTHROPIC_BASE_URL') == 'http://127.0.0.1:' + sys.argv[2] else 1)")
    own = f" && grep -qx own {q(CLAUDE_CHOICE_DIR + '/claude')} 2>/dev/null" if claude_key else ""
    return (f"if python3 -I -c {q(check)} {q(settings)} {q(port)} 2>/dev/null{own}; then echo @@stub-kept; "
            f"else echo \"@@stub-lost settings.json $(stat -c '%i %Y' {q(settings)} 2>/dev/null || echo missing)\"; "
            f"python3 {q(GUEST_DIR + '/proof-model-stub-point.py')} {q(port)}"
            f"{' ' + q(claude_key) if claude_key else ''}; fi")


def codex_keep_command(port: str) -> str:
    """keep_command for Codex: "@@stub-kept" when config.toml still names the stub's provider on PORT, the CI stub
    marker holds and auth.json is still the made-up sign-in, else "@@stub-lost" with what changed, then the point
    program and the marker again. Run 48545134288 (staging codex) had no such step: its turn ended "Your access token
    could not be refreshed" with the stub logging no request, and nothing said which of the three had moved."""
    q = shlex.quote
    config = f"{GUEST_HOME}/.codex/config.toml"
    auth = f"{GUEST_HOME}/.codex/auth.json"
    marker = f"{CLAUDE_CHOICE_DIR}/{CI_MODEL_STUB_FILE}"
    check = ("import sys; t=open(sys.argv[1]).read(); "
             "sys.exit(0 if 'model_provider = \"journeystub\"' in t and "
             "'base_url = \"http://127.0.0.1:' + sys.argv[2] + '/v1\"' in t else 1)")
    return (f"lost=''; python3 -I -c {q(check)} {q(config)} {q(port)} 2>/dev/null || lost=\"$lost config.toml\"; "
            f"grep -qx {q('http://127.0.0.1:' + port)} {q(marker)} 2>/dev/null || lost=\"$lost ci-model-stub\"; "
            f"grep -q proofstub {q(auth)} 2>/dev/null || lost=\"$lost auth.json\"; "
            f"if [ -z \"$lost\" ]; then echo @@stub-kept; else echo \"@@stub-lost$lost\"; "
            f"python3 {q(GUEST_DIR + '/proof-model-stub-point.py')} {q(port)} {q(config)} && "
            f"{ci_marker_command(q(port))} && echo 'config.toml base URL: '{q(port)}; fi")


def kept(stdout: str) -> bool:
    """keep_command's output: the stub was still named, or was lost and pointed back."""
    return "@@stub-kept" in stdout or ("@@stub-lost" in stdout and
                                       ("settings.json base URL: " in stdout or "config.toml base URL: " in stdout))


LOG_COMMAND = f"cat {shlex.quote(LOG_FILE)} 2>/dev/null; true"


def request_rows(log_text: str) -> list[dict]:
    rows = []
    for line in log_text.splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(row, dict) and row.get("method") == "POST" and "step" in row:
            rows.append(row)
    return rows


def codex_call_success(log_text: str) -> dict[str, bool]:
    """After the route is verified, read explicit exits for tool calls issued by this stub."""
    turns = [row for row in request_rows(log_text) if row.get("protocol") == "openai" and not row.get("side")]
    issued = {row["issued_call_id"] for row in turns if isinstance(row.get("issued_call_id"), str)}
    exits: dict[str, set[int]] = {}
    for row in turns:
        receipts = row.get("exec_exits")
        if isinstance(receipts, list):
            for receipt in receipts:
                if isinstance(receipt, list) and len(receipt) == 2 and isinstance(receipt[0], str) and type(receipt[1]) is int:
                    call_id, code = receipt
                    exits.setdefault(call_id, set()).add(code)
    return {call_id: codes == {0} for call_id, codes in exits.items() if call_id in issued}


def verdict(log_text: str, want_bearer: str) -> tuple[bool, str, dict]:
    """The stub log's answer: the agent's model requests (not its side requests) reached the stub, each carrying the
    login the proof passed. (ok, plain cause, summary)."""
    rows = request_rows(log_text)
    turns = [r for r in rows if not r.get("side")]
    want = hashlib.sha256(want_bearer.encode()).hexdigest()
    carried = [r for r in turns if r.get("cred_sha256") == want]
    summary = {"requests": len(rows), "turn_requests": len(turns), "carried_login": len(carried),
               "protocols": sorted({str(r.get("protocol")) for r in turns})}
    if not turns:
        return False, ("the model stub logged no model request: the agent's turn went to another model route "
                       "(settings.json or config.toml lost the stub, or the launch overrode it)"), summary
    if len(carried) != len(turns):
        return False, (f"{len(turns) - len(carried)} of {len(turns)} model request(s) did not carry the login the "
                       "proof passed: the credential never reached the agent process"), summary
    return True, f"{len(turns)} model request(s) reached the stub, each with the login the proof passed", summary
