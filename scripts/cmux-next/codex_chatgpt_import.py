#!/usr/bin/env python3
"""A Codex Cloud chat proof on a real `chatgpt-plan` connection: the agent test account's Codex CLI login
(CODEX_AUTH_JSON, a Codex `auth.json` body) is imported into a fresh acpmux home with acpmux's CI-only
`_acpmux/connections/chatgpt.import` (cmux#49268, cmuxterm-hq#15720), and the app then runs on that home, so its
Cloud start finds a Cloud-serving Codex connection the way a person's ChatGPT sign-in makes one.

Ported from cmuxterm-hq tools/fleet-reconcilers/codex_chatgpt_import.py (hq#19593, the start matrix's Codex rows).
Without it every `agent: codex` proof refused before any machine: "No Cloud connection serves codex yet" (runs
45999014551, 46040021553). A Codex CLI login has `serves_cloud: false`; only a browser sign-in (or this import) makes
a `chatgpt-plan` one.

The import is refused unless the daemon's own environment sets ACPMUX_CI_CHATGPT_IMPORT=1, and the app passes no
such variable to the acpmux it starts (AcpmuxEnvironment.childEnvironment keeps a fixed list). So `prepare`:

1. makes a fresh, private acpmux home under /tmp (short, so its socket path fits macOS's 104 bytes; /tmp is sticky,
   which acpmux's state-folder check requires of every writable ancestor);
2. writes the login to a 0600 file in it and starts an acpmux (`daemon run`) on that home with the switch on, its
   socket its own: CMUX_NEXT_ACPMUX_BIN (the tagged build's in-tree acpmux) when set, else the bundle's own;
3. calls the import over the local unix socket (the only connection the daemon takes it on) and requires a
   `chatgpt-plan` connection that serves Cloud;
4. stops that daemon and removes the login file, so the app's own daemon (started by the app, without the switch) takes
   the home over and reads the stored connection.

The app is then launched with ACPMUX_HOME set to the home; the import also writes the connection's route beside the
settings file (`routes/chatgpt.toml`); `clear` removes it when it was not there before, and the home with it.

acpmux lists a connection only from its route (`server/connections.rs` `list`), and reads routes beside the settings
file its environment names (`routes.rs` `places`: CMUX_NEXT_CONFIG_FILE, else ~/.config/cmux-next/cmux-next.json). The
proof launches the app on its own scratch settings file, so `prepare` takes that file and gives the import daemon the
same CMUX_NEXT_CONFIG_FILE. Without it the import wrote ~/.config/cmux-next/routes/chatgpt.toml, the app's daemon read
<scratch>/routes, listed only the Mac-only `codex-login`, and every Codex start refused "Your Codex login on this Mac
works only on this Mac ... no Cloud connection serves it yet" (staging run 46680355774) with the import ok.
The daemon's first refresh rotates the refresh token, so the stored secret can go stale for later jobs, as it already
does for the journey's Codex row (hq#15720).

Each stage that fails is typed: codex.import_input, codex.import_daemon, codex.import.
"""
from __future__ import annotations

import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SWITCH = "ACPMUX_CI_CHATGPT_IMPORT"
METHOD = "_acpmux/connections/chatgpt.import"
SOCKET_WAIT_S = 30
CALL_TIMEOUT_S = 30
STOP_WAIT_S = 20
# Where acpmux writes a connection's route: beside the settings file (acpmux routes.rs `places`).
ROUTE_NAME = "chatgpt.toml"
# The settings file acpmux reads (cmux-config location.rs CONFIG_OVERRIDE): its routes are beside it.
CONFIG_ENV = "CMUX_NEXT_CONFIG_FILE"


def bundled_acpmux(bundle: Path) -> Path:
    """The acpmux the app runs: the tagged build's in-tree one (CMUX_NEXT_ACPMUX_BIN), else the bundle's own."""
    override = os.environ.get("CMUX_NEXT_ACPMUX_BIN", "").strip()
    return Path(override) if override else bundle / "Contents" / "Resources" / "bin" / "acpmux"


def route_file(home: Path, name: str = ROUTE_NAME, config_file: Path | None = None) -> Path:
    """The route acpmux writes: beside `config_file` when the run names one, else beside the default settings file
    (cmux-config location.rs: `~/.config/cmux-next` on macOS, the Linux default folder elsewhere)."""
    if config_file is not None:
        return Path(config_file).parent / "routes" / name
    folder = "cmux-next" if sys.platform == "darwin" else "cmux"
    return home / ".config" / folder / "routes" / name


# The connection fields a failed Cloud start's evidence keeps from the app's own daemon: no email, label or token.
SEEN_FIELDS = ("id", "kind", "families", "enabled", "signed_in", "sign_in_reason", "serves_cloud", "can_serve_cloud")
# The daemon log lines that say what became of the imported login: its first refresh, a Keychain read.
LOG_WORDS = ("chatgpt", "refresh", "keychain", "codex", "sign")
LOG_KEEP = 20


def daemon_env(acp_home: Path, sock: Path, user_home: Path, config_file: Path | None = None) -> dict[str, str]:
    """The import daemon's environment: the user's basics, its own home and socket, the switch, and the settings file
    the app is launched on (`config_file`), so the route lands where the app's daemon reads routes. No inherited
    CMUX_ or ACPMUX_ variable reaches it."""
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "USER", "LOGNAME", "SHELL", "TMPDIR")}
    env.update(HOME=str(user_home), ACPMUX_HOME=str(acp_home), ACPMUX_SOCKET=str(sock), **{SWITCH: "1"})
    if config_file is not None:
        env[CONFIG_ENV] = str(config_file)
    return env


def rpc(sock: Path, method: str, params: dict, timeout: float = CALL_TIMEOUT_S, connect=None) -> dict:
    """One JSON-RPC call over the daemon's unix socket (newline-delimited); the answer with the call's id."""
    conn = connect(str(sock)) if connect else socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        if not connect:
            conn.settimeout(timeout)
            conn.connect(str(sock))
        stream = conn.makefile("rwb")
        stream.write((json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n").encode())
        stream.flush()
        while True:
            line = stream.readline()
            if not line:
                return {"error": {"message": "the daemon closed the connection without an answer"}}
            try:
                answer = json.loads(line)
            except ValueError:
                continue
            if isinstance(answer, dict) and answer.get("id") == 1:
                return answer
    finally:
        conn.close()


def judge(answer: dict) -> tuple[dict | None, str]:
    """The imported connection, or why the import did not make a Cloud-serving chatgpt-plan one. Never a token."""
    if answer.get("error"):
        err = answer["error"] if isinstance(answer["error"], dict) else {}
        reason = (err.get("data") or {}).get("reason") if isinstance(err.get("data"), dict) else None
        return None, f"{METHOD} refused: {str(err.get('message') or '')[:200]}" + (f" ({reason})" if reason else "")
    conn = (answer.get("result") or {}).get("connection") if isinstance(answer.get("result"), dict) else None
    if not isinstance(conn, dict):
        return None, f"{METHOD} answered no connection"
    if conn.get("kind") != "chatgpt-plan" or conn.get("serves_cloud") is not True:
        return None, (f"{METHOD} made a {conn.get('kind')!r} connection with serves_cloud={conn.get('serves_cloud')!r},"
                      " not a Cloud-serving chatgpt-plan one")
    return {k: conn.get(k) for k in ("id", "kind", "plan", "serves_cloud", "signed_in")}, ""


class Import:
    """One run's import: `prepare` before the app launches, `clear` after it quits."""

    def __init__(self, popen=subprocess.Popen, clock=time.monotonic, sleep=time.sleep, call=rpc, run=subprocess.run,
                 user_home: Path | None = None, tmp_root: str = "/tmp"):
        self.popen, self.clock, self.sleep, self.call, self.run = popen, clock, sleep, call, run
        self.exe: Path | None = None
        self.user_home = user_home or Path.home()
        self.tmp_root = tmp_root
        self.home: Path | None = None
        self.route_existed = True
        # The route names present before the import: the import may write `chatgpt-N.toml` when `chatgpt` is taken
        # (staging run 46178641771 made `chatgpt-2`), and only the one this run wrote is cleared.
        self.routes_before: set[str] = set()
        self.connection: dict | None = None
        # The settings file the app is launched on (CMUX_NEXT_CONFIG_FILE): the import daemon gets it too.
        self.config_file: Path | None = None

    def _fail(self, code: str, said: str) -> dict:
        return {"error_code": code, "error": said}

    def prepare(self, bundle: Path, auth_text: str, config_file: Path | None = None) -> dict:
        """{"home": path, "connection": {...}} on success; {"error_code", "error"} otherwise. `config_file`: the
        CMUX_NEXT_CONFIG_FILE the app is launched with; the import writes its route beside it, where that app's
        daemon lists it. None only for an app launched on the default settings file."""
        if not auth_text.strip():
            return self._fail("codex.import_input", "no Codex login: the job passes no CODEX_AUTH_JSON")
        exe = bundled_acpmux(bundle)
        if not os.access(exe, os.X_OK):
            return self._fail("codex.import_input", f"no executable acpmux at {exe}")
        self.exe = exe
        self.config_file = Path(config_file) if config_file is not None else None
        self.route_existed = self.route(ROUTE_NAME).exists()
        routes = self.route(ROUTE_NAME).parent
        self.routes_before = {p.name for p in routes.glob("*.toml")} if routes.is_dir() else set()
        self.home = Path(tempfile.mkdtemp(prefix="ccp-acp-", dir=self.tmp_root))
        os.chmod(self.home, 0o700)
        secret = self.home / "codex-auth.json"
        fd = os.open(secret, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write(auth_text)
        sock = self.home / "i.sock"
        proc = None
        try:
            try:
                with (self.home / "import-daemon.log").open("wb") as log:  # the child keeps its own copy of the fd
                    proc = self.popen([str(exe), "daemon", "run"], env=daemon_env(self.home, sock, self.user_home, self.config_file),
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log,
                                      start_new_session=True)
            except OSError as err:
                return self._fail("codex.import_daemon", f"starting acpmux failed: {err}")
            deadline = self.clock() + SOCKET_WAIT_S
            while not sock.exists():
                if proc.poll() is not None:
                    return self._fail("codex.import_daemon", f"acpmux exited {proc.returncode} before its socket: "
                                      + self._daemon_said())
                if self.clock() >= deadline:
                    return self._fail("codex.import_daemon", f"acpmux made no socket within {SOCKET_WAIT_S} s: "
                                      + self._daemon_said())
                self.sleep(0.5)
            try:
                answer = self.call(sock, METHOD, {"secret_file": str(secret)})
            except OSError as err:
                return self._fail("codex.import", f"{METHOD} over the socket failed: {err}")
            conn, why = judge(answer)
            if conn is None:
                return self._fail("codex.import", why)
            self.connection = conn
            return {"home": str(self.home), "connection": conn}
        finally:
            secret.unlink(missing_ok=True)
            if proc is not None:
                self._stop(proc)

    def _daemon_said(self) -> str:
        try:
            text = (self.home / "import-daemon.log").read_text(errors="replace") if self.home else ""
        except OSError:
            return "(no log)"
        lines = [line for line in text.splitlines() if line.strip()]
        return (lines[-1] if lines else "(empty log)")[-300:]

    def _stop(self, proc) -> None:
        """Stops the import daemon's own session (start_new_session made its pid the group's id). A pid of 0 or less
        is never signalled as a group: os.killpg(0) is the caller's own group, which would end the probe itself."""
        own_group = isinstance(proc.pid, int) and proc.pid > 0
        if proc.poll() is not None:
            # The daemon exited; a child it left in its session still goes.
            if own_group:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    pass
            return
        try:
            if not own_group:
                raise ProcessLookupError
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            proc.terminate()
        try:
            proc.wait(timeout=STOP_WAIT_S)
        except subprocess.TimeoutExpired:
            try:
                if not own_group:
                    raise ProcessLookupError
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                proc.kill()
            proc.wait(timeout=STOP_WAIT_S)

    def route(self, name: str) -> Path:
        """The route file `name` beside the settings file this run's import and app use."""
        return route_file(self.user_home, name, self.config_file)

    def route_name(self) -> str:
        """The route file this run's import wrote: its connection's id (`chatgpt`, `chatgpt-2`, ...)."""
        conn_id = (self.connection or {}).get("id")
        if isinstance(conn_id, str) and conn_id and "/" not in conn_id and not conn_id.startswith("."):
            return f"{conn_id}.toml"
        return ROUTE_NAME

    def seen(self, call=None) -> dict:
        """What the app's own daemon on the imported home says of its connections, for a Cloud start the gate refused
        ("No Cloud connection serves codex yet", runs 46133860048 and 46178641771 with the import ok): each row's
        readiness fields and the daemon log's lines about the login. Never a token, an email or a label."""
        if self.home is None:
            return {"error": "no imported home"}
        out: dict = {"imported_id": (self.connection or {}).get("id")}
        try:
            answer = (call or self.call)(self.home / "acpmux.sock", "_acpmux/connections", {}, 10)
        except OSError as err:
            answer = {"error": {"message": f"the app's daemon socket: {err}"}}
        if answer.get("error"):
            err = answer["error"] if isinstance(answer["error"], dict) else {}
            out["connections_error"] = str(err.get("message") or "")[:200]
        else:
            rows = (answer.get("result") or {}).get("connections") if isinstance(answer.get("result"), dict) else None
            out["connections"] = [{k: row.get(k) for k in SEEN_FIELDS if k in row}
                                  for row in (rows or []) if isinstance(row, dict)]
        lines = []
        for log in sorted(self.home.glob("*.log")):
            try:
                text = log.read_text(errors="replace")
            except OSError:
                continue
            lines += [f"{log.name}: {line[-300:]}" for line in text.splitlines()
                      if any(word in line.lower() for word in LOG_WORDS)]
        out["log"] = lines[-LOG_KEEP:]
        return out

    def clear(self) -> list[str]:
        """After the app quit: stops whatever daemon still serves the run's home (the app's own outlives it while a
        client or task holds it), then removes the home and, when the run wrote it, the route; what is left."""
        left: list[str] = []
        if self.home is not None and self.exe is not None:
            env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "USER", "LOGNAME")}
            env.update(HOME=str(self.user_home), ACPMUX_HOME=str(self.home))
            try:
                self.run([str(self.exe), "daemon", "shutdown"], env=env, capture_output=True, timeout=30)
            except (OSError, subprocess.TimeoutExpired):
                pass  # none running, or it would not stop: the home's removal below says what is left
        name = self.route_name()
        if name not in self.routes_before and not (name == ROUTE_NAME and self.route_existed):
            try:
                self.route(name).unlink(missing_ok=True)
            except OSError as err:
                left.append(f"route {name}: {err}")
        if self.home is not None:
            shutil.rmtree(self.home, ignore_errors=True)
            if self.home.exists():
                left.append(f"acpmux home {self.home}")
            self.home = None
        return left
