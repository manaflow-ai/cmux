#!/usr/bin/env python3
"""A Codex that answers from the shared model stub (tests/fixtures/model-stub), for the cloud move matrix.

cloud-journey's --model stub setup, for a chat that moves: no real model and no real login in CI (Leo, 11-30:
"id rather we just remove all the true calls to models"). The same three pieces as cloud-journey.ts:
  - model_stub.py on 127.0.0.1, a free port, scripted by cloud-move-matrix-stub.json (the matrix's prompts);
  - a made-up ChatGPT sign-in (auth.json), as stubCodexAuth: unsigned JWTs with an expiry far ahead and a fresh
    last_refresh, so Codex never refreshes it against OpenAI;
  - config.toml pointed at the stub by codex_stub_config.py, the program cloud-journey runs (codexStubConfig()).

  codex-stub-home.py pick-home HOME WORK  print the folder the stub's Codex goes in: HOME/.codex, unless that holds a
                                         real login or config (then WORK/codex-home)
  codex-stub-home.py local HOME LOGDIR   start the stub on this Mac and fill HOME (a CODEX_HOME); prints "port PORT pid PID"
  codex-stub-home.py claude-remote       the same for Claude Code: the stub, and ~/.claude/settings.json pointing at it
                                         (ANTHROPIC_BASE_URL on the machine's own port, an apiKeyHelper that prints a made-up key)
  codex-stub-home.py remote              print a sh program that does the same on a Cloud machine, in /home/cmux/.codex
                                         (run it with `cmux vm exec MACHINE -- sh -c PROGRAM`; it prints "@@port PORT")
  codex-stub-home.py cloud-login APP     the same made-up sign-in, imported as a Cloud-serving `chatgpt-plan` connection
                                         into the acpmux home in ACPMUX_HOME (routes beside CMUX_NEXT_CONFIG_FILE), before
                                         the app starts; prints "cloud-login ok {...}" or "cloud-login refused CODE: WHY"
  codex-stub-home.py bridge-login        emit the synthetic Codex credential for the standalone Cloud bridge command
"""
import base64
import json
import os
import signal
import re
import secrets
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STUB = ROOT / "tests/fixtures/model-stub/model_stub.py"
CONFIG = ROOT / "tests/fixtures/model-stub/codex_stub_config.py"
SCRIPT = ROOT / "scripts/measure/cloud-move-matrix-stub.json"


def auth_json(seed: str = "") -> str:
    """stubCodexAuth (scripts/cmux-next/cloud-journey.ts), in Python."""
    seed = seed or secrets.token_hex(16)
    now = datetime.now(timezone.utc)
    b64 = lambda o: base64.urlsafe_b64encode(json.dumps(o, separators=(",", ":")).encode()).decode().rstrip("=")
    # aud: the Codex CLI client id, which acpmux's chatgpt.import requires of an id_token (chatgpt/import.rs).
    # sub: acpmux's id_token reader refuses a token with none (chatgpt/jwt.rs NoSubject; cloud-move-matrix run 48451245315).
    claims = {"sub": f"journeystub|{seed[:8]}", "email": "journey-stub@cmux.invalid", "aud": ["app_EMoamEEZ73f0CkXaXp7hrann"], "exp": int((now + timedelta(days=30)).timestamp()),
              "https://api.openai.com/auth": {"chatgpt_plan_type": "pro", "chatgpt_account_id": "acct_journeystub",
                                              "chatgpt_user_id": f"user_{seed[:8]}"}}
    jwt = lambda extra: f"{b64({'alg': 'none', 'typ': 'JWT'})}.{b64({**claims, **extra})}.journeystub"
    return json.dumps({"OPENAI_API_KEY": None, "tokens": {"id_token": jwt({}), "access_token": jwt({"jti": f"journeystub-{seed}"}),
                       "refresh_token": f"journeystub-refresh-{seed}", "account_id": "acct_journeystub"},
                       "last_refresh": now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"})


def is_stub_auth(path: Path) -> bool:
    """An auth.json this file wrote: its made-up account (auth_json), never a person's sign-in."""
    try:
        tokens = json.loads(path.read_text()).get("tokens") or {}
    except (OSError, ValueError, AttributeError):
        return False
    return isinstance(tokens, dict) and tokens.get("account_id") == "acct_journeystub"


def pick_home(home: Path, work: Path) -> Path:
    """A move reads the Codex transcript under $HOME/.codex/sessions (cloud-ts move-git.ts findTranscript), not under
    a profile's CODEX_HOME, so the stub's Codex goes in $HOME/.codex. A folder holding a real login or config (a
    person's Mac) is never touched: the stub gets WORK/codex-home and its moves fail "no codex transcript". The
    stub's own sign-in from an earlier run is not a real one: a display user's home persists across runs
    (cmuxci-gui-01, runs 48453062037 and 48533421420 wrote it), and calling it real sent every later run there to
    the scratch folder (run 48553792792: "no codex transcript for session ... under /Users/cmuxci-gui-01")."""
    codex = home / ".codex"
    auth, config = codex / "auth.json", codex / "config.toml"
    if not auth.exists() and not config.exists():
        return codex
    if auth.exists() and is_stub_auth(auth):
        return codex
    return work / "codex-home"


def own_sqlite_home(config: Path) -> Path:
    """Codex keeps its state database in `sqlite_home` (default: CODEX_HOME). The stub's CODEX_HOME is $HOME/.codex,
    which persists across runs and is the home every other Codex on the Mac opens too, so a database a newer Codex
    migrated stops this run's: run 48716557019's codex 0.156.1 never answered initialize ("failed to initialize sqlite
    state runtime under ..."), and every codex row failed before it started. This run's Codex gets a database of its
    own, made new."""
    fresh = Path(tempfile.mkdtemp(prefix="cmm-codex-sqlite-"))
    lines = [line for line in config.read_text().splitlines() if not re.match(r"\s*sqlite_home\s*=", line)]
    config.write_text("\n".join([f"sqlite_home = {json.dumps(str(fresh))}", *lines]) + "\n")
    return fresh


def local(home: Path, logdir: Path) -> int:
    home.mkdir(parents=True, exist_ok=True)
    logdir.mkdir(parents=True, exist_ok=True)
    ready = logdir / "codex-stub.ready"
    ready.unlink(missing_ok=True)
    out = open(logdir / "codex-stub.out", "ab")
    p = subprocess.Popen([sys.executable, "-I", str(STUB), "--port", "0", "--script", str(SCRIPT), "--nonce", "cmm",
                          "--log", str(logdir / "codex-stub.log"), "--ready-file", str(ready)],
                         stdin=subprocess.DEVNULL, stdout=out, stderr=out, start_new_session=True)
    for _ in range(100):
        if ready.exists() and ready.stat().st_size:
            break
        if p.poll() is not None:
            print(f"stub exited {p.returncode}", file=sys.stderr)
            try:
                os.killpg(p.pid, signal.SIGKILL)  # what the exited stub left in its own group
            except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
                pass
            return 1
        time.sleep(0.1)
    else:
        print("stub not ready in 10 s", file=sys.stderr)
        try:
            os.killpg(p.pid, signal.SIGKILL)  # its own group (start_new_session): its children too
        except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
            pass
        return 1
    port = str(json.loads(ready.read_text())["port"])
    (home / "auth.json").write_text(auth_json())
    os.chmod(home / "auth.json", 0o600)
    r = subprocess.run([sys.executable, "-I", "-", port, str(home / "config.toml")], input=CONFIG.read_text(),
                       text=True, capture_output=True)
    if "stub-ready" not in r.stdout:
        print(f"config: {r.stdout[-200:]} {r.stderr[-200:]}", file=sys.stderr)
        try:
            os.killpg(p.pid, signal.SIGKILL)  # its own group (start_new_session): its children too
        except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
            pass
        return 1
    own_sqlite_home(home / "config.toml")
    print(f"port {port} pid {p.pid}")
    return 0


def remote() -> str:
    """A sh program for a Cloud machine: the files go in as base64 (no fs write on the CLI), then cloud-journey's steps."""
    d = "/home/cmux/.cmux"
    files = {f"{d}/cmm-model-stub.py": STUB.read_bytes(), f"{d}/cmm-model-stub.json": SCRIPT.read_bytes(),
             f"{d}/cmm-codex-stub-config.py": CONFIG.read_bytes(), "/home/cmux/.codex/auth.json": auth_json().encode()}
    lines = ["set -e", f"mkdir -p {d} /home/cmux/.codex"]
    lines += [f"printf %s '{base64.b64encode(data).decode()}' | base64 -d > '{path}'" for path, data in files.items()]
    lines += [
        "chmod 600 /home/cmux/.codex/auth.json",
        # An earlier run's stub on this machine (its pid file, and only while that pid still runs it) goes first.
        f"old=$(cat {d}/cmm-model-stub.pid 2>/dev/null || true); "
        f"[ -n \"$old\" ] && grep -qa cmm-model-stub.py \"/proc/$old/cmdline\" 2>/dev/null && kill \"$old\" || true",
        f"rm -f {d}/cmm-model-stub.ready",
        f"(nohup python3 {d}/cmm-model-stub.py --port 0 --script {d}/cmm-model-stub.json --nonce cmm "
        f"--log {d}/cmm-model-stub.log --ready-file {d}/cmm-model-stub.ready >{d}/cmm-model-stub.out 2>&1 & "
        f"echo $! >{d}/cmm-model-stub.pid)",
        f"for i in $(seq 50); do [ -s {d}/cmm-model-stub.ready ] && break; sleep 0.2; done",
        f"port=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"port\"])' {d}/cmm-model-stub.ready)",
        "curl -fsS -m 2 \"http://127.0.0.1:$port/__stub/info\" | grep -q cmm",
        "echo \"@@port $port\"",
        f"python3 {d}/cmm-codex-stub-config.py \"$port\" /home/cmux/.codex/config.toml",
    ]
    return "\n".join(lines) + "\n"


def claude_remote() -> str:
    """A sh program for a Cloud machine: the stub (as `remote`), then Claude Code's settings pointing at it. A Claude
    that moved there answers from the stub (Anthropic Messages, tests/fixtures/model-stub), with no real key or model."""
    d = "/home/cmux/.cmux"
    lines = remote().splitlines()
    cut = next(i for i, line in enumerate(lines) if line.startswith("python3 ") and "codex-stub-config" in line)
    lines = [l for l in lines[:cut] if "auth.json" not in l and "/.codex" not in l or l.startswith("mkdir")]
    lines += [
        "mkdir -p /home/cmux/.claude",
        # The machine's own settings are kept once, before the first stubbed run writes over them.
        "[ -f /home/cmux/.claude/settings.json ] && [ ! -e /home/cmux/.claude/settings.json.cmm-orig ] && "
        "cp /home/cmux/.claude/settings.json /home/cmux/.claude/settings.json.cmm-orig || true",
        "printf '{\"apiKeyHelper\":\"echo cmm-stub-key\",\"env\":{\"ANTHROPIC_BASE_URL\":\"http://127.0.0.1:%s\","
        "\"ANTHROPIC_MODEL\":\"stub-sonnet\"}}\n' \"$port\" > /home/cmux/.claude/settings.json",
        f"echo claude-stub-ready >> {d}/cmm-model-stub.out",
    ]
    return "\n".join(lines) + "\n"


def cloud_login(app: Path) -> int:
    """The stub sign-in as the copy's Cloud Codex login. Without it every Codex move to Cloud was refused before any
    machine (run 48257106572: 9 of 10 Local to Cloud moves "team unreachable ... not signed in", model_login 0 ms): the
    bridge's model login asks the daemon for a Cloud-serving codex connection and the copy had none, since a Codex CLI
    login never serves Cloud. acpmux's CI-only `_acpmux/connections/chatgpt.import` makes one from a Codex auth.json
    (scripts/cmux-next/codex_chatgpt_import.py, the start matrix's route); here the auth.json is the stub's own, so no
    real account reaches CI. The import daemon runs on the copy's acpmux home with its own short socket, and stops
    before the app starts its own daemon there, which then lists the stored connection."""
    sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
    import tempfile
    import codex_chatgpt_import as cci
    acp_home = Path(os.environ.get("ACPMUX_HOME", ""))
    config = os.environ.get("CMUX_NEXT_CONFIG_FILE") or None
    if not acp_home.is_absolute():
        print("cloud-login refused codex.import_input: no ACPMUX_HOME (eval the copy's cli-env first)")
        return 1
    acp_home.mkdir(parents=True, exist_ok=True)
    exe = cci.bundled_acpmux(app)
    if not os.access(exe, os.X_OK):
        print(f"cloud-login refused codex.import_input: no executable acpmux at {exe}")
        return 1
    tmp = Path(tempfile.mkdtemp(prefix="cmm-imp-", dir="/tmp"))
    os.chmod(tmp, 0o700)
    secret, sock, log_path = tmp / "auth.json", tmp / "i.sock", tmp / "import-daemon.log"
    fd = os.open(secret, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(auth_json())
    proc = None
    imp = cci.Import()
    try:
        with log_path.open("wb") as log:
            proc = subprocess.Popen([str(exe), "daemon", "run"],
                                    env=cci.daemon_env(acp_home, sock, Path.home(), Path(config) if config else None),
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
        deadline = time.monotonic() + cci.SOCKET_WAIT_S
        while not sock.exists():
            if proc.poll() is not None or time.monotonic() >= deadline:
                said = [l for l in log_path.read_text(errors="replace").splitlines() if l.strip()]
                print(f"cloud-login refused codex.import_daemon: acpmux made no socket (exit {proc.poll()}): "
                      f"{(said[-1] if said else '(empty log)')[-300:]}")
                return 1
            time.sleep(0.3)
        conn, why = cci.judge(cci.rpc(sock, cci.METHOD, {"secret_file": str(secret)}))
        if conn is None:
            print(f"cloud-login refused codex.import: {why}")
            return 1
        print(f"cloud-login ok {json.dumps(conn)}")
        return 0
    except OSError as err:
        print(f"cloud-login refused codex.import_daemon: {err}")
        return 1
    finally:
        secret.unlink(missing_ok=True)
        if proc is not None:
            imp._stop(proc)
        sock.unlink(missing_ok=True)


def main(argv: list) -> int:
    if len(argv) == 3 and argv[0] == "pick-home":
        print(pick_home(Path(argv[1]), Path(argv[2])))
        return 0
    if len(argv) == 3 and argv[0] == "local":
        return local(Path(argv[1]), Path(argv[2]))
    if len(argv) == 2 and argv[0] == "cloud-login":
        return cloud_login(Path(argv[1]))
    if argv == ["bridge-login"]:
        if os.environ.get("CMUX_CLOUD_V2_AGENT") != "codex":
            return 1
        tokens = json.loads(auth_json())["tokens"]
        print(json.dumps({"env": {"CMUX_CHATGPT_ACCESS_TOKEN": tokens["access_token"],
                                  "CMUX_CHATGPT_ACCOUNT_ID": tokens["account_id"]}}))
        return 0
    if argv == ["remote"]:
        sys.stdout.write(remote())
        return 0
    if argv == ["claude-remote"]:
        sys.stdout.write(claude_remote())
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
