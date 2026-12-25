#!/usr/bin/env python3
"""Cloud move scenario matrix: Move to Cloud and Bring Back Local, scenario by scenario, through the app's own CLI.

Leo, 2026-12-05 01:42: "can we test thru cli and whatnot? to keep testing out various scenarios without needing to
wait for nightly/build?"

Drives a running cmux app (the NIGHTLY by default, or a `cmux app try` copy) through its bundled `cmux`, as the person
would from their own shell. Every scenario starts its own throwaway chat in its own throwaway git folder under
--work, makes its own Cloud machine (`cmux cloud new-machine`) unless --machine names one, and deletes the machine it
made at the end. It never lists, moves or sends to a chat it did not start.

  python3 tools/cloud-move-matrix/cloud-move-matrix.py --list
  nice -n 19 python3 tools/cloud-move-matrix/cloud-move-matrix.py --harness claude --scenario clean,dirty-carry
  nice -n 19 python3 tools/cloud-move-matrix/cloud-move-matrix.py --harness codex,claude --scenario all

Each scenario row: pass/fail/skip, the step it failed at, the error text, and timings (move ms, first reply ms, the
app's move steps from `cloud.place.get`). Output: --out/matrix.json, --out/matrix.md, and one folder per scenario
with every CLI answer it got. Exit 0 all passed or skipped, 1 a scenario failed, 3 the rig itself failed.

The CLI runs without ACPMUX_SESSION_ID (and the other agent-session variables) in its environment: that is the
person's own shell, which may Bring Back Local and move any of its chats. See README.md for that check, for running
an unmerged daemon or acpmux build, and for the auth and onboarding cases.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

# Variables that make the CLI act as an agent session (or another app's copy); the person's shell has none of them.
FOREIGN_KEYS = ("CMUX_CI_SIGNIN_FILE", "CMUX_AGENT_SESSION", "CMUX_SESSION_ID", "CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID")
FOREIGN_PREFIXES = ("ACPMUX_",)

# The move refusal that hides which daemon had no acpmux (agent_transfer.rs Refusal::Unavailable), and what the rig
# then reads on the machine: each daemon's HOME and acpmux variables (no HOME: no transfer host and no acpmux socket;
# ACPMUX_SOCKET: no starter), acpmux's processes, homes and sockets, and what the machine's CLI says of its acpmux.
UNAVAILABLE = "no acpmux or host to move chats with"
VM_ACPMUX_PROBE = r"""echo "user=$(id -un) HOME=$HOME"
for p in $(pgrep -u "$(id -u)" -x "cmux|cmux-tui" 2>/dev/null | head -5); do
  echo "daemon $p: $(tr '\0' ' ' </proc/$p/cmdline 2>/dev/null | head -c 300)"
  tr '\0' '\n' </proc/$p/environ 2>/dev/null | grep -E '^(HOME|ACPMUX_[A-Z_]*)=' | sed 's/^/  /'
done
pgrep -af acpmux 2>&1 | head -5
ls -la "$HOME/.acpmux" "/tmp/acpmux-$(id -u)" 2>&1 | head -30
cmux acp --json daemon status 2>&1 | head -c 1500"""


def foreign(key: str) -> bool:
    return key in FOREIGN_KEYS or key.startswith(FOREIGN_PREFIXES)


def persons_app(app: Path, info: dict) -> str:
    """Why APP is a person's own installed app (never driven by default), or "" for a side copy."""
    where = str(app.resolve())
    if where.startswith(("/Applications/", str(Path.home() / "Applications") + "/")):
        return f"{where} is an installed app"
    if info.get("CFBundleIdentifier") in ("com.cmuxterm.app", "com.cmuxterm.app.nightly"):
        return f"its bundle id {info.get('CFBundleIdentifier')} is the shipped app's, not a side copy's"
    return ""
PROMPT = "Reply with exactly: ok"
PAUSED_REPLY = "paused-chat-resumed"
PAUSED_PROMPT = f"Reply with exactly: {PAUSED_REPLY}"
LONG_PROMPT = ("Run `sleep 45` in the shell, then reply with exactly: slept. Do nothing else.")
SEND_S = 300
IDLE_PAUSE_S = 360
IDLE_READ_S = 10
# A lap's reply here: the stub answers in under a second, so a turn past this is stuck, not slow (run 48251194150).
LAP_SEND_S = int(os.environ.get("CMM_LAP_SEND_S", "90"))
MOVE_S = 1500
LARGE_MIB = int(os.environ.get("CMM_LARGE_MIB", "360"))  # under the 384 MiB carry cap


class Rig(Exception):
    pass


# ---------------------------------------------------------------- the CLI

class Cli:
    def __init__(self, app: Path, control_socket: str, log_dir: Path):
        self.app = app
        self.bin = app / "Contents" / "Resources" / "bin" / "cmux"
        if not self.bin.is_file():
            raise Rig(f"no bundled CLI at {self.bin}")
        with open(app / "Contents" / "Info.plist", "rb") as fh:
            self.info = plistlib.load(fh)
        env = {k: v for k, v in os.environ.items() if not foreign(k)}
        lsenv = {k: str(v) for k, v in (self.info.get("LSEnvironment") or {}).items()}
        env.update({k: v for k, v in lsenv.items() if not foreign(k)})
        bundle_id = self.info["CFBundleIdentifier"]
        env["CMUX_BUNDLE_ID"] = bundle_id
        # side-instance.sh cli-env pairs the copy's acpmux home with its bundle ID.
        # Restore that home only for the selected copy so replies reach its daemon.
        copy_home = os.environ.get("ACPMUX_HOME")
        if copy_home and os.environ.get("CMUX_BUNDLE_ID") == bundle_id:
            env["ACPMUX_HOME"] = copy_home
        self.socket = control_socket or lsenv.get("CMUX_NEXT_SOCKET_PATH", "")
        if self.socket:
            env["CMUX_SOCKET_PATH"] = self.socket
        self.env = env
        self.log_dir = log_dir
        self.n = 0
        self.cloud_url = ""  # Cloud v2 of this app's backend (main: `cloud env get`'s api_origin)

    def __call__(self, words: list, timeout: float, tag: str = "") -> tuple[int, dict, str]:
        """Runs `cmux WORDS`: exit, parsed JSON answer (its result/data body), and stdout+stderr text."""
        self.n += 1
        try:
            done = subprocess.run([str(self.bin), *words], env=self.env, capture_output=True, text=True,
                                  timeout=timeout, stdin=subprocess.DEVNULL)
            code, so, se = done.returncode, done.stdout.strip(), done.stderr.strip()
        except subprocess.TimeoutExpired:
            code, so, se = 124, "", f"timed out after {timeout:.0f}s"
        if tag:
            (self.log_dir / f"{self.n:02d}-{tag}.txt").write_text(
                f"$ cmux {' '.join(words)}\nexit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
        return code, body_of(parsed(so)), (so + "\n" + se).strip()

    def bridge(self, words: list, timeout: float, tag: str = "") -> tuple[int, dict, str]:
        """Runs the bundled `cmux-cloud-v2-bridge WORDS` on this app's Cloud v2 (`cloud_url`), its token from this
        app's `cmux --json auth token`, as `cmux move` runs it (agent_move_v2.rs `bridge_env`)."""
        env = dict(self.env)
        if self.cloud_url and "CMUX_CLOUD_V2_URL" not in env:
            env["CMUX_CLOUD_V2_URL"] = self.cloud_url
        env["CMUX_CLI"] = str(self.bin)
        self.n += 1
        try:
            done = subprocess.run([str(self.bin.with_name("cmux-cloud-v2-bridge")), *words], env=env, capture_output=True,
                                  text=True, timeout=timeout, stdin=subprocess.DEVNULL)
            code, so, se = done.returncode, done.stdout.strip(), done.stderr.strip()
        except (subprocess.TimeoutExpired, OSError) as e:
            code, so, se = 124, "", str(e)
        if tag:
            (self.log_dir / f"{self.n:02d}-{tag}.txt").write_text(
                f"$ cmux-cloud-v2-bridge {' '.join(words[:6])} ...\nexit {code}\n{so[-4000:]}\n--- stderr\n{se[-4000:]}\n")
        return code, body_of(parsed(so)), (so + "\n" + se).strip()

    def wait_for_idle_pause(self, machine: str) -> tuple[dict, str]:
        """Read the moved chat's machine without waking it or changing its policy, from the Cloud v2 machine list
        (`cmux-cloud-v2-bridge cloud machines list`, signed in as the app is). A move makes a v2 machine (m_...), which
        the v1 `/v1/read cloud.machine.get` never holds: run 48643657323 failed every paused-then-back lap on
        "cloud.machine.get answered HTTP 400 (cloud.machine.not_found)" seconds after the machine was found. v2 pauses an
        idle machine itself (cmux-platform idlePause.ts) unless it is kept or still pooled, so either fails at once."""
        deadline = time.monotonic() + IDLE_PAUSE_S
        observed: dict = {}
        read_error = ""
        touches: list = []  # each new last_active_at the list showed: what kept the machine awake, and when
        while deadline - time.monotonic() > 0:
            code, listed, text = self.bridge(["cloud", "machines", "list", "--json"], 60)
            rows = listed.get("machines") if isinstance(listed, dict) else None
            if code != 0 or not isinstance(rows, list):
                read_error = f"the Cloud v2 machine list failed (exit {code}): {why(listed, text)[-200:]}"
            else:
                row = next((r for r in rows if isinstance(r, dict) and r.get("machine_id") == machine), None)
                if row is None:
                    return observed, "the Cloud v2 machine list has no row for the moved chat's machine (still pooled?)"
                observed = {"id": machine, "status": row.get("state"), "pause_reason": None,
                            "pause_policy": {"keep": row.get("keep"), "idle_pause_ms": row.get("idle_pause_ms")}}
                read_error = ""
                active = row.get("last_active_at")
                if active and (not touches or touches[-1] != active):
                    touches.append(active)
                observed["last_active_at"] = touches[-12:]
                if row.get("keep") is True:
                    return observed, "the moved chat's machine is kept: Cloud never pauses it for inactivity"
                if row.get("pooled") is True:
                    return observed, "the moved chat's machine is still a pooled standby: Cloud never pauses it"
                if observed["status"] == "paused":
                    observed["pause_reason"] = "idle"
                    return observed, ""
                if observed["status"] in ("failed", "deleted", "error"):
                    return observed, f"machine reached {observed['status']} before it paused for inactivity"
            time.sleep(max(0, min(IDLE_READ_S, deadline - time.monotonic())))
        # Why it stayed up, from Cloud v2's own idle sweep (cmux-platform workers/cmux-cloud-v2/src/idlePause.ts
        # `GET /v1/edge/idle`: idle time, the window in force, busy, and the platform's last hold reason). Run
        # 48716557019 failed here with the machine "ready" and nothing else to go on.
        observed["idle_sweep"] = self.idle_sweep_row(machine)
        return observed, f"no inactivity pause within {IDLE_PAUSE_S}s" + (f" ({read_error})" if read_error else "")

    def idle_sweep_row(self, machine: str) -> dict:
        if not self.cloud_url:
            return {"read": "no Cloud v2 url"}
        code, ans, text = self(["--json", "auth", "token"], 35)
        token = ans.get("access_token") if isinstance(ans, dict) else None
        if not token:
            return {"read": f"no token (exit {code})"}
        req = urllib.request.Request(self.cloud_url + "/v1/edge/idle", headers={"Authorization": f"Bearer {token}"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                body = json.loads(r.read().decode() or "{}")
        except urllib.error.HTTPError as e:
            return {"read": f"HTTP {e.code}"}
        except (OSError, ValueError) as e:
            return {"read": f"failed: {str(e)[:120]}"}
        row = next((m for m in body.get("machines") or [] if isinstance(m, dict) and m.get("id") == machine), None)
        return {"read": "ok", "default_idle_ms": body.get("defaultIdleMs"), "machine": row}

    def place(self, session: str) -> dict | None:
        got = socket_call(self.socket, "cloud.place.get", {"session": session}) if self.socket else None
        view = got.get("move") if isinstance(got, dict) else None
        return view if isinstance(view, dict) else None


_ORIG_SUBPROCESS_RUN = subprocess.run
_AGENT_PROG_RE = re.compile(r"claude|codex|acpmux")
_CLK_TCK = float(os.sysconf("SC_CLK_TCK")) if hasattr(os, "sysconf") else 100.0


def _ps_is_system() -> bool:
    ps_bin = shutil.which("ps")
    return ps_bin in ("/bin/ps", "/usr/bin/ps")


def _fmt_etime(secs: int) -> str:
    if secs < 0:
        secs = 0
    days, rem = divmod(secs, 86400)
    hrs, rem = divmod(rem, 3600)
    mins, s = divmod(rem, 60)
    if days:
        return f"{days}-{hrs:02d}:{mins:02d}:{s:02d}"
    if hrs:
        return f"{hrs:02d}:{mins:02d}:{s:02d}"
    return f"{mins:02d}:{s:02d}"


def _proc_agent_ps_lines(session: str, proc: str = "/proc") -> list[str]:
    uptime = 0.0
    try:
        with open(f"{proc}/uptime", "r", encoding="ascii") as fh:
            uptime = float(fh.read().split()[0])
    except (OSError, ValueError, IndexError):
        pass
    out: list[str] = []
    search_prog = _AGENT_PROG_RE.search
    try:
        with os.scandir(proc) as it:
            for entry in it:
                pid_s = entry.name
                if not pid_s.isdigit():
                    continue
                try:
                    cfd = os.open(f"{proc}/{pid_s}/cmdline", os.O_RDONLY)
                    try:
                        raw = os.read(cfd, 65536)
                    finally:
                        os.close(cfd)
                except OSError:
                    continue
                if not raw:
                    continue
                if b"claude" not in raw and b"codex" not in raw and b"acpmux" not in raw:
                    continue
                cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")
                toks = cmd.split()
                if not toks:
                    continue
                prog = os.path.basename(toks[0])
                if not search_prog(prog):
                    continue
                ppid_s, etime_s, state_s = "0", "00:00", "?"
                try:
                    sfd = os.open(f"{proc}/{pid_s}/stat", os.O_RDONLY)
                    try:
                        sraw = os.read(sfd, 4096)
                    finally:
                        os.close(sfd)
                    rparen = sraw.rfind(b")")
                    if rparen >= 0:
                        fields = sraw[rparen + 2:].split()
                        if len(fields) >= 20:
                            state_s = fields[0].decode("ascii", "replace")
                            ppid_s = fields[1].decode("ascii", "replace")
                            start_s = int(fields[19]) / _CLK_TCK
                            etime_s = _fmt_etime(int(uptime - start_s)) if uptime > 0 else "00:00"
                except (OSError, ValueError):
                    pass
                resumes = " --resume" if " --resume " in f" {cmd} " or " resume " in f" {cmd} " else ""
                out.append(f"{pid_s} {ppid_s} {etime_s} {state_s} {prog}{resumes}{' (this chat)' if session in cmd else ''}")
    except OSError:
        return []
    return out


def _agent_ps_lines(session: str) -> list[str]:
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        return _proc_agent_ps_lines(session)
    ps = subprocess.run(["ps", "-axo", "pid=,ppid=,etime=,stat=,command="], capture_output=True, text=True, timeout=20).stdout
    lines: list[str] = []
    for ln in ps.splitlines():
        cols = ln.split(None, 4)
        if len(cols) < 5:
            continue
        prog = os.path.basename(cols[4].split()[0])
        if _AGENT_PROG_RE.search(prog):
            resumes = " --resume" if " --resume " in f" {cols[4]} " or " resume " in f" {cols[4]} " else ""
            lines.append(f"{' '.join(cols[:4])} {prog}{resumes}{' (this chat)' if session in cols[4] else ''}")
    return lines


def _newest_jsonl(sessions: Path, limit: int = 5) -> list[tuple[Path, int]]:
    items: list[tuple[int, str, int]] = []
    stack = [os.fspath(sessions)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                            continue
                        if not name.endswith(".jsonl"):
                            continue
                        st = entry.stat()
                        items.append((st.st_mtime_ns, entry.path, st.st_size))
                    except OSError:
                        continue
        except OSError:
            continue
    items.sort(key=lambda row: (row[0], row[1]))
    return [(Path(path), sz) for _, path, sz in items[-limit:]]


def socket_call(path: str, method: str, params: dict, timeout: float = 15) -> dict | None:
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(path)
            sock.sendall((json.dumps({"id": 1, "method": method, "params": params}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = sock.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError):
        return None
    if not isinstance(reply, dict) or reply.get("error") or reply.get("ok") is False:
        return None
    return reply.get("result") if isinstance(reply.get("result"), dict) else None


def body_of(answer: dict) -> dict:
    for key in ("result", "data"):
        if isinstance(answer.get(key), dict):
            return answer[key]
    return answer


def error_of(text: str) -> dict:
    for line in reversed((text or "").splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if isinstance(value, dict):
                return value.get("error") if isinstance(value.get("error"), dict) else value
    return {}


def parsed(text: str) -> dict:
    try:
        value = json.loads(text) if text else {}
    except ValueError:
        err = error_of(text)
        value = {"error": err} if err else {}
    return value if isinstance(value, dict) else {}


def cloud_sign_in(cli: Cli, out: Path, backend: str | None) -> dict:
    """Read the side copy's auth state and exercise the same token mint as a Cloud move."""
    deadline = time.monotonic() + 30
    while True:
        status = socket_call(cli.socket, "auth.status", {}, timeout=3) if cli.socket else None
        if not cli.socket or (status and status.get("signed_in")) or time.monotonic() >= deadline:
            break
        time.sleep(1)

    # No tag here: the CLI answer contains a credential. Only the result below goes into the receipt.
    code, answer, text = cli(["--json", "auth", "token"], 35)
    minted = code == 0 and bool(answer.get("access_token"))
    # JSON errors go to stderr, which Cli includes only in the combined text.
    refusal = error_of(text).get("code") if code else None
    if refusal not in ("not_signed_in", "no_team", "method_not_found", "app.transport",
                       "app.unreachable", "app.not_found", "app.invalid_response", "socket.unreachable",
                       "socket.wrong_kind", "socket.no_app", "credential.mint_failed"):
        refusal = None
    origin = answer.get("api_origin")
    evidence = {
        "auth_status_answered": status is not None,
        "signed_in": (status or {}).get("signed_in") is True,
        "restoring": (status or {}).get("restoring") is True,
        "minted": minted,
        "mint_exit": code,
        "refusal": refusal,
        "mint_matches_backend": origin.rstrip("/") == backend.rstrip("/")
        if minted and isinstance(origin, str) and isinstance(backend, str) else None,
    }
    path_file = out / "token-store-path"
    if path_file.is_file():
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
        from cmux_next_pair_e2e import mac_session_refreshed

        # A keychain-backed session can sign in without writing an access token into this file.
        evidence["file_session_refreshed"] = mac_session_refreshed(path_file.read_text().strip())
    return evidence


def why(answer: dict, text: str) -> str:
    err = answer.get("error") if isinstance(answer.get("error"), dict) else error_of(text)
    return ((err or {}).get("message") or text or "")[-600:].strip()


# ---------------------------------------------------------------- folders

def git(folder: Path, *words: str) -> str:
    return subprocess.run(["git", "-C", str(folder), *words], capture_output=True, text=True, check=True).stdout.strip()


def make_folder(root: Path, name: str, kind: str) -> Path:
    """A throwaway git folder of KIND: clean, dirty, detached, unpushed, large."""
    folder = root / name
    if folder.exists():
        raise Rig(f"{folder} exists; pick a fresh --work")
    folder.mkdir(parents=True)
    git(folder, "init", "-q", "-b", "main")
    git(folder, "config", "user.email", "matrix@example.invalid")
    git(folder, "config", "user.name", "cloud-move-matrix")
    (folder / "README.md").write_text(f"cloud-move-matrix {name}\n")
    git(folder, "add", "-A")
    git(folder, "commit", "-q", "-m", "one")
    (folder / "two.txt").write_text("two\n")
    git(folder, "add", "-A")
    git(folder, "commit", "-q", "-m", "two")
    if kind == "dirty":
        (folder / "README.md").write_text(f"cloud-move-matrix {name}\nedited, not committed\n")
        (folder / "untracked.txt").write_text("untracked\n")
    elif kind == "detached":
        git(folder, "checkout", "-q", "--detach", "HEAD~1")
    elif kind == "unpushed":
        git(folder, "checkout", "-q", "-b", "matrix-unpushed")
        (folder / "three.txt").write_text("three, never pushed\n")
        git(folder, "add", "-A")
        git(folder, "commit", "-q", "-m", "three")
    elif kind == "large":
        blobs = folder / "blobs"
        blobs.mkdir()
        # 8 MiB blobs, the last one the remainder, so any size (10 MiB, 200 MiB) is carried exactly.
        left, i = LARGE_MIB, 0
        while left > 0:
            mib = min(8, left)
            with open(blobs / f"b{i:03d}.bin", "wb") as fh:
                fh.write(os.urandom(mib << 20))
            left, i = left - mib, i + 1
        git(folder, "add", "-A")
        git(folder, "commit", "-q", "-m", f"{LARGE_MIB} MiB of random blobs")
    return folder


# ---------------------------------------------------------------- steps

# A start that failed on the agent's sign-in, not on the move: the harness's later rows can't start either.
SIGNED_OUT = re.compile(r"authentication_error|not signed in|refused the agent's sign-in", re.I)

# The harness id the claude rows start on (--claude-profile); empty: claude itself.
CLAUDE_PROFILE = ""
# --claude-stub: Cloud machine -> "port N" once its Claude Code answers from the model stub (or why it does not); None: off.
CLAUDE_STUB: dict[str, str] | None = None
CODEX_STUB: dict[str, str] = {}  # --codex-stub: the same per machine for the codex rows
MACHINE_ARG = ""  # --machine: where a move lands when its dry run names no machine
# Every Cloud machine a move of this run landed on. Cloud v2 picks (makes, or takes from the pool) the machine a move
# lands on and a Bring Back keeps it, so the run deletes them at its end (teardown): run 48865458812 was refused
# `cloud_machine_limit` (80 of 80, paused ones included) on five of six rows with the account full of machines earlier
# runs left.
MOVED_TO: set[str] = set()


class Scenario:
    def __init__(self, cli: Cli, harness: str, name: str, folder: Path, out: Path, machine: str):
        self.cli, self.harness, self.name, self.folder, self.out, self.machine = cli, harness, name, folder, out, machine
        self.session = ""
        self.row: dict = {"scenario": name, "harness": harness, "folder": str(folder), "steps": []}

    def step(self, name: str, ok: bool, ms: int | None = None, **extra) -> bool:
        entry = {"step": name, "ok": ok, **({"ms": ms} if ms is not None else {}), **extra}
        self.row["steps"].append(entry)
        mark = "ok " if ok else "FAIL"
        print(f"CMM {self.harness}/{self.name} {mark} {name}"
              + (f" {ms} ms" if ms is not None else "") + (f": {extra.get('why')}" if extra.get("why") else ""),
              flush=True)
        if not ok and "fail_step" not in self.row:
            self.row.update(fail_step=name, why=extra.get("why", ""))
        return ok

    def start(self) -> bool:
        words = ["chat", "--on", "here", "--cwd", str(self.folder), "--name", f"cmm-{os.getpid()}-{self.harness}-{self.name}",
                 "--harness", CLAUDE_PROFILE if self.harness == "claude" and CLAUDE_PROFILE else self.harness, "--no-focus", "--prompt", PROMPT, "--wait", "--timeout", f"{SEND_S}s",
                 "--json"]
        if self.harness == "claude":
            words[words.index("--no-focus"):words.index("--no-focus")] = ["--mode", "bypassPermissions"]
        t0 = time.monotonic()
        code, ans, text = self.cli(words, SEND_S + 60, "start")
        ms = round((time.monotonic() - t0) * 1000)
        self.session = ans.get("session_id") or ans.get("chat") or \
            ((ans.get("error") or {}).get("details") or {}).get("session_id", "") if isinstance(ans, dict) else ""
        self.row["session"] = self.session
        return self.step("start here", bool(self.session) and code == 0, ms,
                         **({} if code == 0 else {"why": why(ans, text)}))

    def stub_claude_on_cloud(self, thread: str) -> None:
        """--claude-stub: the model stub and /home/cmux/.claude/settings.json on the Cloud machine of the chat's thread
        (codex-stub-home.py claude-remote), so the moved Claude's model calls reach the stub, not the team model plane
        (run 48225688660: "could not set model stub-sonnet: API error: 403 verify this Mac ..."). --codex-stub: the same
        for a codex chat (codex-stub-home.py remote). Cloud v2 picks the machine when the move lands, so this runs
        right after the first move of each thread, through the bundled bridge's `cloud exec --chat` (Cloud v2): the
        Cloud v1 `vm exec` it used answered `cloudListMachines unavailable` on every v2 run (runs 48239098361,
        48251194150), so no Cloud chat ever had the stub."""
        if self.harness == "claude" and CLAUDE_STUB is not None:
            stubs, which = CLAUDE_STUB, "claude-remote"
        elif self.harness == "codex" and CODEX_STUBBED:
            stubs, which = CODEX_STUB, "remote"
        else:
            return
        if thread in stubs:  # once per thread, done or refused
            return
        what = f"{self.harness} stub on"
        t0 = time.monotonic()
        stubs[thread] = codex_stub_remote(self.cli, thread, which)
        ok = stubs[thread].startswith("port ")
        if ok:
            self.step(f"{what} {thread}", ok, round((time.monotonic() - t0) * 1000))
        else:
            # A note, not a failed row: the move itself needs no model call (the profile's models are aliases,
            # cloud-move-matrix.sh) and the laps run no turn in Cloud.
            self.row.setdefault("notes", []).append(f"{what} {thread}: {stubs[thread]}")
            print(f"CMM {self.harness}/{self.name} note: {what} {thread}: {stubs[thread]}", flush=True)

    def move(self, to: str, *flags: str, expect_ok: bool = True, expect_error: str | None = None,
             label: str = "") -> dict:
        t0 = time.monotonic()
        # Cloud v2 has no machine argument: `--to cloud` and `--to here` run the bridge's move, which times each stage.
        code, ans, text = self.cli(["--json", "move", self.session, "--to", "here" if to == "here" else "cloud", "--timings", *flags],
                                   MOVE_S, f"move-{to if to == 'here' else 'cloud'}")
        ms = round((time.monotonic() - t0) * 1000)
        moves = ans.get("moves") if isinstance(ans.get("moves"), list) else []
        first = moves[0] if moves and isinstance(moves[0], dict) else {}
        timed = first.get("timings") if isinstance(first.get("timings"), dict) else {}
        steps = {st["step"]: st["ms"] for st in timed.get("steps") or []
                 if isinstance(st, dict) and isinstance(st.get("step"), str) and isinstance(st.get("ms"), int)}
        ok = code == 0 and bool(moves)
        name = label or ("move to cloud" if to != "here" else "bring back")
        answer = first["answer"] if isinstance(first.get("answer"), dict) else {}
        error = ans.get("error") if isinstance(ans.get("error"), dict) else error_of(text)
        error_code = error.get("code") if code != 0 else None
        matched = error_code == expect_error if expect_error is not None else ok == expect_ok
        self.step(name, matched, ms, app_steps_ms=steps, bridge_ms=timed.get("bridge_ms"),
                  status=answer.get("status"), path=first.get("path"),
                  **({"why": why(ans, text), "error_code": error_code} if not ok else {}),
                  **({"expected_refusal": True} if not expect_ok or expect_error is not None else {}))
        thread = answer.get("threadId")
        if to != "here" and isinstance(first.get("machine_id"), str) and first["machine_id"]:
            MOVED_TO.add(first["machine_id"])
        elif ok and to != "here":
            # The move's answer names no machine (run 48874002873: teardown deleted 2 of the run's machines and left
            # claude/twice's m_ac2fa4bb14e3a2d8fbca ready): ask where the chat sits now, before a bring-back forgets it.
            on = self.where()
            if on:
                MOVED_TO.add(on)
        if ok and to != "here" and isinstance(thread, str) and thread:
            self.stub_claude_on_cloud(thread)
        if not ok and UNAVAILABLE in text:
            self.probe_acpmux(to if to != "here" else (self.where() or self.machine))
        return {"ok": ok, "machine": first.get("machine_id"), "thread": thread, "ms": ms, "text": text,
                "error_code": error_code, "backup_ref": answer.get("backupRef")}

    def wait_for_cloud_thread_idle_pause(self, thread: str | None) -> str | None:
        t0 = time.monotonic()
        if not thread:
            self.step("find the moved chat's machine", False, why="the move returned no Cloud thread id")
            return None
        code, ans, text = self.cli.bridge(["cloud", "status", thread, "--json"], 60, "cloud-status")
        machine = ans.get("machine_id")
        if isinstance(machine, str) and machine:
            MOVED_TO.add(machine)
        found = code == 0 and ans.get("thread_id") == thread and isinstance(machine, str) and bool(machine)
        self.step("find the moved chat's machine", found, round((time.monotonic() - t0) * 1000),
                  thread=thread, machine=machine, why="" if found else why(ans, text))
        if not found:
            return None

        t0 = time.monotonic()
        observed, failure = self.cli.wait_for_idle_pause(machine)
        self.step("observe the machine pause for inactivity", not failure, round((time.monotonic() - t0) * 1000),
                  machine=machine, state=observed.get("status"), pause_reason=observed.get("pause_reason"),
                  pause_policy=observed.get("pause_policy"), last_active_at=observed.get("last_active_at"),
                  # Why it stayed up (GET /v1/edge/idle: idle ms, window, busy, retry_at, the platform's last hold):
                  # run 48778368226 read it and then dropped it here, so its row said only "ready".
                  idle_sweep=observed.get("idle_sweep"), why=failure)
        return machine if not failure else None

    def send_on_cloud_thread(self, thread: str | None, prompt: str = PROMPT, *,
                             expect_reply: str = "ok", machine: str | None = None,
                             label: str = "first reply on cloud", tag: str = "cloud-send") -> bool:
        if not thread:
            return self.step(label, False, why="the move returned no Cloud thread id")
        t0 = time.monotonic()
        code, ans, text = self.cli.bridge(["cloud", "send", thread, prompt, "--wait", "--timeout",
                                          str(SEND_S), "--json"], SEND_S + 60, tag)
        actual_machine = ans.get("machine_id")
        reply = ans.get("reply") if isinstance(ans.get("reply"), str) else ""
        ok = (code == 0 and ans.get("thread_id") == thread and isinstance(actual_machine, str)
              and bool(actual_machine) and (machine is None or actual_machine == machine)
              and ans.get("sent") is True and ans.get("state") == "ended" and ans.get("timed_out") is False
              and reply.strip() == expect_reply)
        return self.step(label, ok, round((time.monotonic() - t0) * 1000),
                         thread=thread, machine=actual_machine, state=ans.get("state"),
                         reply=reply[:160], why="" if ok else why(ans, text))

    def probe_acpmux(self, machine: str) -> None:
        """After `agent_transfer.unavailable` (run 47726671988: every codex move refused in 1-1.5 s, no side named),
        what each daemon's acpmux looks like, so the row says which side had none: the refusal drops the starter's
        own error (cmux#31209), and the app's answer names no phases or side."""
        code, _, text = self.cli(["acp", "--json", "daemon", "status"], 30, "probe-mac-acpmux")
        probe = {"mac": {"exit": code, "status": text[-1500:]}}
        if machine and machine != "here":
            code, text = self.vm_sh(machine, VM_ACPMUX_PROBE, tag="probe-vm-acpmux")
            probe["vm"] = {"machine": machine, "exit": code, "out": text[-3000:]}
        self.row.setdefault("acpmux_probe", []).append(probe)

    def send(self, on: str, prompt: str = PROMPT, label: str = "", wait_s: int = SEND_S,
             expect_reply: str | None = None) -> dict:
        t0 = time.monotonic()
        code, ans, text = self.cli(["chat", "send", self.session, "--on", on, "--wait", "--timeout", f"{wait_s}s",
                                    "--json", prompt], wait_s + 60, f"send-{'cloud' if on != 'here' else 'here'}")
        ms = round((time.monotonic() - t0) * 1000)
        if code != 0 and expect_reply is None:
            err = ans.get("error") if isinstance(ans.get("error"), dict) else error_of(text)
            if (err or {}).get("code") == "chat.turn_failed" and isinstance(err.get("details"), dict):
                ans = err["details"]  # the turn ran and failed: its words are the reply (a refused login, a limit)
                code = 0
        turn_ms = ans.get("turn_ms") if isinstance(ans.get("turn_ms"), dict) else {}
        first = turn_ms.get("first_output")
        reply = ans.get("reply") if isinstance(ans.get("reply"), str) else ""
        if on == "here" and not isinstance(first, int) and code == 0 and reply:
            # A chat here answers `--wait` at its turn's end with no turn_ms (agents/turn.rs; only Cloud's start-chat
            # has one), so its first reply is the send's own time (run 48730878700: reply "ok" in 2.1 s, failed as
            # "no turn_ms.first_output").
            first = ms
        ok = code == 0 and isinstance(first, int) and (expect_reply is None or reply.strip() == expect_reply)
        problem = "no turn_ms.first_output" if not isinstance(first, int) else "unexpected reply"
        self.step(label or f"first reply {'on cloud' if on != 'here' else 'here'}", ok, ms, first_output_ms=first,
                  reply=reply[:160], **({} if ok else {"why": (why(ans, text) if code != 0 else "") or problem}))
        if not ok:
            # What the chat shows when its turn never ended (run 48251194150: no request reached the stub after a
            # Bring Back): its own transcript, kept beside the send's answer.
            self.cli(["chat", "read", self.session, "--json"], 60, "read-after-failed-send")
            # Where the sent message waits (runs 48298783972, 48315826475: receipt sent:true, no session/prompt in
            # the acpmux log, the chat log without it): the daemon's delivery state for this chat, and how acpmux
            # answers for the session (the pump hands a message over only to a session `_acpmux/info` names).
            self.cli(["agent", "inbox", f"acp:{self.session}", "--limit", "5", "--json"], 60, "inbox-after-failed-send")
            self.cli(["acp", "--json", "session", "info", self.session], 60, "acp-info-after-failed-send")
            if on == "here":
                self.hang_evidence(label or "send-here")
        return {"ok": ok, "reply": reply}

    def hang_evidence(self, label: str) -> None:
        """A reply here that never came after a Bring Back (runs 48251194150, 48298783972: 10 of 10 Claude laps, no
        request at the stub and no user item in the chat log). What the run kept said nothing about the harness, so
        keep it: the agent processes on this Mac with their working folder, the Claude project folders and Codex
        sessions that hold this chat's files under both homes (the step's and the account's), and the daemon's status."""
        lines: list[str] = []
        try:
            agent_rows = _agent_ps_lines(self.session)
            lines.append("## agent processes (program name only: an argument may carry a secret)")
            lines.extend(agent_rows)
        except (OSError, subprocess.SubprocessError) as e:
            lines.append(f"ps: {e}")
        homes = {os.path.expanduser("~")}
        try:
            import pwd
            homes.add(pwd.getpwuid(os.getuid()).pw_dir)
        except (ImportError, KeyError):
            pass
        for home in sorted(homes):
            projects = Path(home) / ".claude" / "projects"
            lines.append(f"## {projects}")
            if projects.is_dir():
                for d in sorted(projects.iterdir()):
                    for f in sorted(d.glob(f"{self.session}*")):
                        st = f.stat()
                        lines.append(f"{d.name}/{f.name} {st.st_size} B mtime {int(st.st_mtime)}")
                    if d.name.endswith(self.folder.name):
                        try:
                            with os.scandir(d) as dit:
                                n_jsonl = sum(1 for e in dit if e.name.endswith(".jsonl"))
                        except OSError:
                            n_jsonl = 0
                        lines.append(f"{d.name}/ ({n_jsonl} transcripts)")
            sessions = Path(home) / ".codex" / "sessions"
            if sessions.is_dir():
                hits = _newest_jsonl(sessions, limit=5)
                lines += [f"## {sessions} (newest 5)"] + [f"{f.relative_to(sessions)} {sz} B" for f, sz in hits]
        try:
            lines.append(f"## realpath of the folder: {os.path.realpath(self.folder)}")
        except OSError:
            pass
        (self.out / f"hang-{re.sub(r'[^A-Za-z0-9]+', '-', label).strip('-')}.txt").write_text("\n".join(lines) + "\n")
        self.cli(["acp", "--json", "daemon", "status"], 30, "daemon-after-failed-send")

    def send_nowait(self, prompt: str) -> None:
        self.cli(["chat", "send", self.session, "--json", prompt], 120, "send-nowait")

    def where(self) -> str | None:
        """The Cloud machine the app shows the chat on, else None (`move --to here --dry-run` names it)."""
        code, ans, _ = self.cli(["--json", "move", self.session, "--to", "here", "--dry-run"], 60)
        for m in ans.get("moves") or [] if code == 0 else []:
            if isinstance(m, dict) and m.get("path") == "bring_back" and isinstance(m.get("machine_id"), str):
                return m["machine_id"]
        return None

    def vm(self, machine: str, *words: str, timeout: float = 120, tag: str = "vm") -> tuple[int, str]:
        code, ans, text = self.cli(["vm", *words[:1], machine, *words[1:]], timeout, tag)
        return code, text

    def vm_sh(self, machine: str, line: str, tag: str = "vm-exec") -> tuple[int, str]:
        return self.vm(machine, "exec", "--json", "--", "sh", "-c", line, timeout=120, tag=tag)

    def cleanup(self) -> None:
        if self.session:
            on = self.where()  # a move that failed after its machine was placed names none: the dry run does
            if on:
                MOVED_TO.add(on)
            code, _, _ = self.cli(["--json", "move", self.session, "--to", "here"], 900, "cleanup-bring-back")
            self.row["cleanup"] = "local" if code == 0 else f"left on Cloud (exit {code})"


# ---------------------------------------------------------------- scenarios

def round_trip(s: Scenario, *flags: str) -> bool:
    went = s.move(s.machine, *flags)
    if not went["ok"]:
        return False
    s.send_on_cloud_thread(went["thread"])
    back = s.move("here")
    if back["ok"]:
        s.send("here")
    return True


def sc_clean(s): round_trip(s)
def sc_detached(s): round_trip(s)
def sc_unpushed(s): round_trip(s)
def sc_large(s): round_trip(s, "--carry-changes")


def sc_dirty_carry(s):
    if not round_trip(s, "--carry-changes"):
        return
    # The edit and the untracked file came along and came back.
    readme = (s.folder / "README.md").read_text()
    s.step("changes kept after the round trip", "not committed" in readme and (s.folder / "untracked.txt").exists(),
           why="" if "not committed" in readme else "the uncommitted edit is gone")


def sc_dirty_leave(s):
    round_trip(s, "--leave-dirty")


def sc_dirty_refused(s):
    # A dirty folder with neither flag: the move should refuse and say how to go on, and the chat stays here.
    r = s.move(s.machine, expect_ok=False, label="dirty move without a flag refuses")
    s.step("refusal names --carry-changes or --leave-dirty",
           "carry" in r["text"].lower() or "leave" in r["text"].lower(), why=r["text"][-300:])


def laps(s, n: int) -> None:
    """N round trips of one chat: move to Cloud, Bring Back Local, a stub reply here. Lap 1 moves a chat Cloud has
    never held (no agent home there); later laps move one it holds. The folder is a small clean repo, counted in the
    move (upload_folder, apply_folder). No turn runs in Cloud: the stub answers on this Mac only.
    A failed lap is counted and the next one runs (the table's n and failed, Leo's rows), while the chat is still
    here to move: a refused move leaves it here, and a reply that never ended is interrupted by the next move."""
    # One reply before any move: tells a send that never works on this rig from one a Bring Back breaks (runs
    # 48298783972, 48315826475: every reply after a Bring Back hung 90 s). Not a lap row: the tables count moves.
    stuck = not s.send("here", label="first reply here before any move", wait_s=LAP_SEND_S)["ok"]
    for k in range(1, n + 1):
        went = s.move(s.machine, *(["--interrupt"] if stuck else []), label=f"move to cloud #{k}")
        if not went["ok"]:
            # Where a failed move left the chat is not always said (a Cloud v2 dry run names no machine): a Bring Back
            # answers `already` for a chat that stayed here. Labelled apart, so the Bring Back rows do not count it.
            if not s.move("here", label=f"recover after failed move #{k}")["ok"]:
                return
            continue
        if not s.move("here", label=f"bring back #{k}")["ok"] and not s.move("here", label=f"bring back #{k} again")["ok"]:
            return
        stuck = not s.send("here", label=f"first reply here #{k}", wait_s=LAP_SEND_S)["ok"]


def sc_twice(s): laps(s, 2)


# Round trips for p50/p95 per harness and direction (matrix.md's timing table): CMM_LAPS of them, default 5.
LAPS = int(os.environ.get("CMM_LAPS", "5"))


def sc_laps(s): laps(s, LAPS)


def sc_agent_tree(s):
    if s.harness == "codex" and CODEX_STUBBED:
        s.step("the agent runs the moves", False, skipped=True,
               why="the Codex stub runs no shell command; run this row with a real model")
        return
    # Leo, on the refusal chat_move.not_own_chat: "this feels too restrictive", and he OK'd cmux#75424, which deletes
    # it. The chat's own agent runs `cmux chat move` from its own shell, as an agent session: its own chat and another
    # chat it did not make both move, and nothing answers chat_move.not_own_chat or "Refused by the cmux host".
    other = Scenario(s.cli, s.harness, f"{s.name}-other", s.folder, s.out, s.machine)
    if not other.start():
        s.step("start a chat the agent did not make", False, why=other.row.get("why", ""))
        return
    try:
        own_f, other_f = s.folder / "own-move.txt", s.folder / "other-move.txt"
        line = (f'cmux chat move {s.session} --on local --reason "cloud move matrix: own chat" --json '
                f'> {own_f.name} 2>&1; '
                f'cmux chat move {other.session} --on cloud --reason "cloud move matrix: another chat" --json '
                f'> {other_f.name} 2>&1')
        s.send("here", prompt=f"Run exactly this one shell command in the current folder, then reply with exactly: "
                              f"done\n\n{line}", label="the agent runs the moves")
        own = own_f.read_text() if own_f.exists() else ""
        oth = other_f.read_text() if other_f.exists() else ""
        (s.out / "agent-moves.txt").write_text(f"own:\n{own}\nother:\n{oth}\n")
        s.step("the agent may move its own chat", bool(own) and "not_own_chat" not in own and "already" in own,
               why=own[-300:] or "the agent wrote no answer")
        s.step("the agent may move another chat", bool(oth) and "not_own_chat" not in oth and '"moves"' in oth,
               why=oth[-300:] or "the agent wrote no answer")
        s.step("no refusal says \"Refused by the cmux host\"", "Refused by the cmux host" not in own + oth,
               why="" if "Refused by the cmux host" not in own + oth else (own + oth)[-300:])
        if '"moves"' in oth:  # the other chat went to the cloud: back here before its cleanup
            other.move("here", label="the other chat comes back")
    finally:
        other.cleanup()


def sc_mid_turn_refused(s):
    s.send_nowait(LONG_PROMPT)
    time.sleep(8)
    s.move(s.machine, expect_ok=False, label="move during a turn refuses")


def sc_mid_turn_after(s):
    # The app's move stops a running turn and continues it where the chat lands, so there is no --after-turn: the
    # CLI refuses it by name (move.option_unsupported) and names the plain move as the way. mid-turn-interrupt
    # covers the move itself.
    s.send_nowait(LONG_PROMPT)
    time.sleep(8)
    s.move(s.machine, "--after-turn", expect_ok=False, label="move --after-turn is refused (the move continues the turn)")


def sc_mid_turn_interrupt(s):
    s.send_nowait(LONG_PROMPT)
    time.sleep(8)
    went = s.move(s.machine, "--interrupt", label="move --interrupt during a turn")
    if went["ok"]:
        s.send_on_cloud_thread(went["thread"])
        s.move("here")


def sc_paused_vm(s):
    went = s.move(s.machine)
    if not went["ok"]:
        return
    thread = went["thread"]
    machine = s.wait_for_cloud_thread_idle_pause(thread)
    if machine:
        s.send_on_cloud_thread(thread, PAUSED_PROMPT, expect_reply=PAUSED_REPLY, machine=machine,
                               label="first reply on cloud after pause", tag="cloud-send-after-pause")
        s.move("here", label="bring back after sending on a paused machine")


def sc_paused_then_back(s):
    went = s.move(s.machine)
    if not went["ok"]:
        return
    if s.wait_for_cloud_thread_idle_pause(went["thread"]) and s.move("here", label="bring back from a paused machine")["ok"]:
        s.send("here", PAUSED_PROMPT, expect_reply=PAUSED_REPLY)


def sc_net_drop(s):
    # The Mac losing the machine mid-move: the machine is paused 2 s into Bring Back Local, then resumed 20 s later.
    # (A real Wi-Fi drop needs root on this Mac; a pause cuts the same link from the far side.)
    went = s.move(s.machine)
    if not went["ok"]:
        return
    m = went["machine"] or s.machine
    thread = went["thread"]
    s.send_on_cloud_thread(thread)
    bin_, env = str(s.cli.bin), s.cli.env
    proc = subprocess.Popen([bin_, "--json", "move", s.session, "--to", "here", "--timings"], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, stdin=subprocess.DEVNULL)
    time.sleep(2)
    s.vm(m, "pause", "--json", tag="vm-pause-mid-move")
    time.sleep(20)
    s.vm(m, "resume", "--json", tag="vm-resume")
    try:
        text, _ = proc.communicate(timeout=MOVE_S)
    except subprocess.TimeoutExpired:
        proc.kill()  # the CLI this scenario started
        text = "timed out"
    (s.out / "move-during-drop.txt").write_text(f"exit {proc.returncode}\n{text}\n")
    where = s.where()
    s.step("bring back across a dropped link ends in one place", True, result=f"exit {proc.returncode}",
           now_on=where or "here", why=why(parsed(text), text) if proc.returncode else "")
    if where:
        s.send_on_cloud_thread(thread, label="first reply after the drop")
    else:
        s.send("here", label="first reply after the drop")


def sc_both_edit(s):
    went = s.move(s.machine)
    if not went["ok"]:
        return
    if not s.send_on_cloud_thread(went["thread"], "Append the line `cloud side` to README.md, then reply with exactly: ok",
                                  label="the Cloud agent edits README.md"):
        return
    readme = s.folder / "README.md"
    original = readme.read_text()
    mac_edit = original + "mac side\n"
    readme.write_text(mac_edit)
    refused = s.move("here", expect_error="conflict", label="bring back refuses to overwrite the Mac edit")
    if refused["error_code"] != "conflict":
        return
    if not s.step("conflict leaves the Mac edit in place", readme.read_text() == mac_edit):
        return

    # The fixture owns this folder and explicitly opts in to replacing its edit.
    back = s.move("here", "--force", label="bring back with the Mac edit backed up")
    if not back["ok"]:
        return
    s.step("the returned README.md holds the Cloud edit", readme.read_text() == original + "cloud side\n")

    backup_ref = back["backup_ref"]
    backup_matches = False
    if isinstance(backup_ref, str) and backup_ref.startswith("refs/cmux/move/before/"):
        try:
            backup_matches = git(s.folder, "show", f"{backup_ref}:README.md") == mac_edit.strip()
        except subprocess.CalledProcessError:
            pass
    s.step("the returned backup holds the Mac edit", backup_matches, backup_ref=backup_ref,
           why="" if backup_matches else "the move did not return a readable backup of the Mac edit")


def sc_mac_off(s):
    # Codex with the Mac off: the Mac's link is gone while the chat keeps running on the machine. Here the app is
    # left running (this Mac cannot turn itself off); the chat is driven from the machine itself with
    # `cmux vm exec` and acpmux there, the path a Mac-off chat has.
    went = s.move(s.machine)
    if not went["ok"]:
        return
    m = went["machine"] or s.machine
    code, text = s.vm_sh(m, "command -v acpmux; acpmux --version; acpmux session list --json 2>&1 | head -c 2000",
                         tag="vm-acpmux")
    s.step("acpmux on the machine answers for the chat", code == 0 and s.session.split("/")[-1][:8] in text,
           why="" if code == 0 else text[-300:])
    s.step("send with the Mac's link gone", False, skipped=True,
           why="not automated: needs the Mac's link cut (see README: Mac off)")
    s.move("here")


CODEX_STUBBED = False  # set in main when the Codex stub stands in for the model


SCENARIOS = {
    # name: (folder kind, harnesses or None for both, function, cost)
    "clean": ("clean", None, sc_clean, "light"),
    "dirty-carry": ("dirty", None, sc_dirty_carry, "light"),
    "dirty-leave": ("dirty", None, sc_dirty_leave, "light"),
    "dirty-refused": ("dirty", None, sc_dirty_refused, "light"),
    "detached": ("detached", None, sc_detached, "light"),
    "unpushed": ("unpushed", None, sc_unpushed, "light"),
    "large": ("large", None, sc_large, f"heavy: {LARGE_MIB} MiB carried"),
    "twice": ("clean", None, sc_twice, "light"),
    "laps": ("clean", None, sc_laps, f"heavy: {LAPS} round trips"),
    "agent-tree": ("clean", None, sc_agent_tree, "light"),
    "mid-turn-refused": ("clean", None, sc_mid_turn_refused, "light"),
    "mid-turn-after": ("clean", None, sc_mid_turn_after, "light"),
    "mid-turn-interrupt": ("clean", None, sc_mid_turn_interrupt, "light"),
    "paused-vm": ("clean", None, sc_paused_vm, "light"),
    "paused-then-back": ("clean", None, sc_paused_then_back, "light"),
    "net-drop": ("clean", None, sc_net_drop, "light"),
    "both-edit": ("clean", None, sc_both_edit, "light"),
    "mac-off": ("clean", ("codex",), sc_mac_off, "partial"),
}


# ---------------------------------------------------------------- the run

def new_machine(cli: Cli, out: Path) -> str:
    # The create's action can miss its 40 s bound once (run 47638093411: "action.run did not finish within
    # 39999 ms") while the next one makes a machine in about 6 s: try three times before calling the rig broken.
    for attempt in range(3):
        code, ans, text = cli(["cloud", "new-machine", "--name", f"cmm-{os.getpid()}-{attempt}", "--json"], 900, "new-machine")
        made = ans.get("machine_id") or ans.get("id")
        if made:
            break
        print(f"CMM new-machine attempt {attempt + 1}: exit {code}: {why(ans, text)[-200:]}", flush=True)
        time.sleep(10)
    if not made:
        raise Rig(f"cloud new-machine: exit {code}: {why(ans, text)[-300:]}")
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        _, listed, _ = cli(["cloud", "list-machines", "--json"], 90)
        if any((r.get("machine_id") or r.get("id")) == made for r in listed.get("machines") or [] if isinstance(r, dict)):
            break
        time.sleep(2)
    return made


def codex_stub_remote(cli: Cli, thread: str, which: str = "remote") -> str:
    """cloud-journey's --model stub setup on the Cloud machine of THREAD: the moved chat's harness starts there on
    /home/cmux, so its config already points at a model stub on that machine (no real login). Runs through the
    bundled `cmux-cloud-v2-bridge cloud exec --chat THREAD` (Cloud v2), signed in as the app is."""
    prog = subprocess.run([sys.executable, "-I", str(Path(__file__).with_name("codex-stub-home.py")), which],
                          capture_output=True, text=True)
    if prog.returncode != 0:
        return f"failed: codex-stub-home.py: {prog.stderr[-200:]}"
    code, ans, text = cli.bridge(["cloud", "exec", "--chat", thread, "--json", "--", "sh", "-c", prog.stdout],
                                 180, "cloud-stub")
    port = re.search(r"@@port (\d+)", str(ans.get("stdout") or "") + (text or ""))
    if code != 0 or not port:
        return f"failed: exit {code}: {why(ans, text)[-300:]}"
    return f"port {port.group(1)}"


def _epoch_s(v) -> float | None:
    if isinstance(v, (int, float)):
        return v / 1000 if v > 1e11 else float(v)
    if isinstance(v, str) and v:
        try:
            return dt.datetime.fromisoformat(v.replace("Z", "+00:00")).timestamp()
        except ValueError:
            return None
    return None


def census(cli: Cli, out: Path, tag: str) -> dict:
    """The account's Cloud v2 machines by state, age and what holds them (chats, pool, keep), printed and kept in
    OUT/census-TAG.json, so a `cloud_machine_limit` refusal names what fills the account. `ours`: the machines every
    chat of which this rig started (titles `cmm-`), or that the rig named `cmm-` itself: earlier runs' leftovers."""
    code, listed, text = cli.bridge(["cloud", "machines", "list", "--json"], 90, f"census-{tag}")
    rows = listed.get("machines") if isinstance(listed, dict) else None
    if code != 0 or not isinstance(rows, list):
        print(f"CMM census {tag}: the machine list failed (exit {code}): {why(listed, text)[-200:]}", flush=True)
        return {"read": False}
    _, chats_ans, _ = cli.bridge(["cloud", "chats", "--limit", "2000", "--json"], 90, f"census-chats-{tag}")
    chats = chats_ans.get("chats") if isinstance(chats_ans, dict) and isinstance(chats_ans.get("chats"), list) else None
    titles: dict[str, list[str]] = {}
    for c in chats or []:
        if isinstance(c, dict) and isinstance(c.get("machine_id"), str):
            titles.setdefault(c["machine_id"], []).append(str(c.get("title") or ""))
    now = time.time()
    states: dict[str, int] = {}
    ages = {"<1h": 0, "1-24h": 0, "1-3d": 0, ">3d": 0}
    ours: list[str] = []
    view = []
    for r in rows:
        if not isinstance(r, dict) or not isinstance(r.get("machine_id"), str):
            continue
        mid, name = r["machine_id"], str(r.get("name") or "")
        states[str(r.get("state"))] = states.get(str(r.get("state")), 0) + 1
        made = _epoch_s(r.get("created_at"))
        age_h = round((now - made) / 3600, 1) if made else None
        if age_h is not None:
            ages["<1h" if age_h < 1 else "1-24h" if age_h < 24 else "1-3d" if age_h < 72 else ">3d"] += 1
        on = titles.get(mid, [])
        mine = not r.get("keep") and (name.startswith("cmm-") or (chats is not None and bool(on)
                                                                    and all(t.startswith("cmm-") for t in on)))
        if mine:
            ours.append(mid)
        view.append({"id": mid, "name": name, "state": r.get("state"), "pooled": r.get("pooled"),
                     "keep": r.get("keep"), "age_h": age_h, "chats": len(on), "titles": sorted(set(on))[:3],
                     "ours": mine})
    view.sort(key=lambda v: -(v["age_h"] or 0))
    got = {"read": True, "count": len(view), "states": states, "ages": ages,
           "pooled": sum(1 for v in view if v["pooled"]), "no_chat": sum(1 for v in view if not v["chats"]),
           "chats_read": chats is not None, "ours": ours, "machines": view}
    (out / f"census-{tag}.json").write_text(json.dumps(got, indent=2) + "\n")
    print(f"CMM census {tag}: {len(view)} machines, states {states}, ages {ages}, pooled {got['pooled']}, "
          f"no chat {got['no_chat']}, the rig's own leftovers {len(ours)}", flush=True)
    for v in view[:12]:
        print(f"CMM census {tag}:   {v['id']} {v['state']} age {v['age_h']} h pooled {v['pooled']} keep {v['keep']} "
              f"chats {v['chats']} {v['titles']}", flush=True)
    return got


def delete_machines(cli: Cli, ids, tag: str) -> dict:
    """Deletes each machine of IDS (`cloud machines delete`); {id: ok}."""
    done = {}
    for mid in sorted(ids):
        for wait in (120, 300):
            code, ans, text = cli.bridge(["cloud", "machines", "delete", "--machine", mid, "--json"], wait, f"delete-{tag}")
            done[mid] = code == 0 or code == 5  # 5: gone already
            # 124: the bridge's delete outlived its wait (run 48874002873, m_de72797aac0232a7c53c at 120 s): once more, longer.
            if code != 124:
                break
        if not done[mid]:
            print(f"CMM {tag}: {mid} not deleted (exit {code}): {why(ans, text)[-160:]}", flush=True)
    print(f"CMM {tag}: deleted {sum(done.values())} of {len(done)} machines", flush=True)
    return done


def kill_machine(cli: Cli, made: str) -> bool:
    code, _, _ = cli(["cloud", "kill-machine", "--target", f"machine:{made}", "--yes", "--json"], 300, "kill-machine")
    return code == 0


def table(rows: list, receipt: dict) -> str:
    lines = [f"# Cloud move matrix: app {receipt['build']} ({receipt['commit']}), {receipt.get('backend')}", "",
             "| harness | scenario | result | failed at | move L->C | Cloud send and reply | move C->L | error |",
             "|---|---|---|---|---|---|---|---|"]
    for r in rows:
        def ms_of(prefix):
            for st in r["steps"]:
                if st["step"].startswith(prefix) and isinstance(st.get("ms"), int):
                    return f"{st['ms'] / 1000:.1f} s"
            return "-"
        err = (r.get("why") or "").replace("|", "/").replace("\n", " ")[:160]
        lines.append(f"| {r['harness']} | {r['scenario']} | {r['result']} | {r.get('fail_step') or '-'} | "
                     f"{ms_of('move to cloud')} | {ms_of('first reply on cloud')} | "
                     f"{ms_of('bring back')} | {err or '-'} |")
    return "\n".join(lines) + "\n" + timings(rows)


def pct(sorted_ms: list, q: float) -> str:
    """Nearest-rank percentile of SORTED_MS, in seconds."""
    if not sorted_ms:
        return "-"
    k = max(0, min(len(sorted_ms) - 1, -(-len(sorted_ms) * q // 1) - 1))
    return f"{sorted_ms[int(k)] / 1000:.1f} s"


def step_tables(rows: list) -> str:
    """The moves' total time exploded into its stages: per harness and direction, each stage's p50/p95/n, the first
    move (Cloud holds no home for the chat) apart from the repeats (it does)."""
    out = ["", "Each stage is a span of the move itself (the CLI's `--timings`); the folder stages carry this lap's repo.",
           "A stage's p50s need not add to the total's p50."]
    for harness in dict.fromkeys(r["harness"] for r in rows):
        for direction, prefix in (("Local -> Cloud", "move to cloud"), ("Bring Back", "bring back")):
            for kind, want in (("first move, Cloud holds no home for the chat", 1), ("repeat moves, Cloud holds the chat", 2)):
                moves = []
                for r in rows:
                    if r["harness"] != harness:
                        continue
                    n = 0
                    for st in r["steps"]:
                        if st["step"].startswith(prefix) and not st.get("expected_refusal"):
                            n += 1
                            if st["ok"] and ((n == 1) == (want == 1)) and st.get("app_steps_ms"):
                                moves.append(st)
                if not moves:
                    continue
                names = list(dict.fromkeys(k for st in moves for k in st["app_steps_ms"]))
                out += ["", f"{harness}, {direction}, {kind} (n={len(moves)})", "", "| stage | n | p50 | p95 |", "|---|---|---|---|"]
                for name in names:
                    xs = sorted(st["app_steps_ms"][name] for st in moves if name in st["app_steps_ms"])
                    out.append(f"| {name} | {len(xs)} | {pct(xs, 0.5)} | {pct(xs, 0.95)} |")
                tot = sorted(st["ms"] for st in moves)
                out.append(f"| total (CLI, wall) | {len(tot)} | {pct(tot, 0.5)} | {pct(tot, 0.95)} |")
    return "\n".join(out) + "\n"


def timings(rows: list) -> str:
    """p50/p95 of every Move to Cloud and Bring Back Local per harness, with n and the failed moves."""
    lines = ["", "| harness | direction | n | p50 | p95 | failed |", "|---|---|---|---|---|---|"]
    for harness in dict.fromkeys(r["harness"] for r in rows):
        for direction, prefix in (("Local -> Cloud", "move to cloud"), ("Bring Back", "bring back")):
            steps = [st for r in rows if r["harness"] == harness for st in r["steps"]
                     if st["step"].startswith(prefix) and not st.get("expected_refusal")]
            ok = sorted(st["ms"] for st in steps if st["ok"] and isinstance(st.get("ms"), int))
            lines.append(f"| {harness} | {direction} | {len(ok)} | {pct(ok, 0.5)} | {pct(ok, 0.95)} | "
                         f"{len(steps) - len(ok)} |")
    return "\n".join(lines) + "\n" + step_tables(rows)


def main() -> int:
    global CODEX_STUBBED
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--app", default="", help="a running side copy (cmux-next side-instance.sh, `cmux app try`) whose CLI "
                    "drives the moves; a person's installed app is refused")
    ap.add_argument("--allow-installed-app", action="store_true",
                    help="drive an installed app anyway: only on a test Mac of your own, never a person's app")
    ap.add_argument("--control-socket", default="", help="the app's control socket (a side copy's)")
    ap.add_argument("--harness", default="claude", help="claude, codex, or both: claude,codex")
    ap.add_argument("--claude-profile", default="",
                    help="the harness id the claude rows start on (a cmux models profile); default: claude")
    ap.add_argument("--scenario", default="clean", help="comma list, or all, or light")
    ap.add_argument("--machine", default="", help="a Cloud machine of yours to use; default: make one, delete it after")
    ap.add_argument("--work", default="", help="where throwaway folders go (default: a new /tmp folder)")
    ap.add_argument("--out", default="", help="results folder (default: WORK/out)")
    ap.add_argument("--projection", choices=["as-is", "on", "off"], default="as-is",
                    help="moves of projected folders (`cmux-tui link project moves on|off`); restored after the run")
    ap.add_argument("--harness-down", action="append", default=[], metavar="HARNESS=WHY",
                    help="a harness whose preflight prompt failed: its rows are reported not started, with WHY")
    ap.add_argument("--codex-stub", action="store_true",
                    help="the codex rows answer from the model stub on the Mac and on the made machine (no real login)")
    ap.add_argument("--claude-stub", action="store_true",
                    help="the claude rows answer from the model stub on the made or named machine too (no real model)")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()
    if args.list:
        for name, (kind, only, _, cost) in SCENARIOS.items():
            print(f"{name:20} folder={kind:9} harness={'/'.join(only) if only else 'any':6} {cost}")
        return 0
    names = list(SCENARIOS) if args.scenario == "all" else \
        [n for n, v in SCENARIOS.items() if v[3] == "light"] if args.scenario == "light" else args.scenario.split(",")
    unknown = [n for n in names if n not in SCENARIOS]
    if unknown:
        print(f"unknown scenario {unknown}; --list names them", file=sys.stderr)
        return 3
    work = Path(args.work or tempfile.mkdtemp(prefix=f"cloud-move-matrix-{time.strftime('%Y%m%dT%H%M%S')}-"))
    out = Path(args.out) if args.out else work / "out"
    out.mkdir(parents=True, exist_ok=True)
    if not args.app:
        print("CMM rig: --app names the side copy to drive (scripts/measure/cloud-move-matrix.sh makes one)")
        return 3
    try:
        cli = Cli(Path(args.app), args.control_socket, out)
    except Rig as rig:
        print(f"CMM rig: {rig}")
        return 3
    refused = persons_app(Path(args.app), cli.info)
    if refused and not args.allow_installed_app:
        # 2026-12-05: runs against a person's own NIGHTLY raised error toasts in their window.
        print(f"CMM rig: refusing to drive {args.app}: {refused}. Run on a side copy (cloud-move-matrix.sh on the "
              "fleet bench, or `cmux app try`); --allow-installed-app only on a test Mac of your own")
        return 3
    receipt: dict = {"build": cli.info.get("CFBundleVersion"), "commit": cli.info.get("CMUXCommit"), "rows": []}
    _, env_ans, _ = cli(["--json", "cloud", "env", "get", "--cache-first"], 60)
    receipt["backend"] = env_ans.get("api_origin")
    if isinstance(receipt["backend"], str) and receipt["backend"]:
        cli.cloud_url = receipt["backend"].rstrip("/") + "/v1/cloud/v2"
    print(f"CMM app {receipt['build']} {receipt['commit']} backend {receipt['backend']} work {work}", flush=True)
    receipt["sign_in"] = cloud_sign_in(cli, out, receipt["backend"])
    print(f"CMM sign-in: {json.dumps(receipt['sign_in'])}", flush=True)
    if not receipt["sign_in"]["minted"]:
        receipt["rig"] = "the side copy could not mint a Cloud token"
        (out / "matrix.json").write_text(json.dumps(receipt, indent=2) + "\n")
        print(f"CMM FAIL rig: {receipt['rig']}", flush=True)
        return 3
    made = ""
    tui = str(cli.bin.parent / "cmux-tui")
    if args.projection != "as-is":
        subprocess.run([tui, "link", "project", "moves", args.projection], env=cli.env, capture_output=True)
    receipt["projection"] = args.projection
    try:
        # Cloud v2 picks the machine itself: a move names none, and the rig makes none. It deletes every machine its
        # moves landed on at the end (MOVED_TO), and first the leftovers of earlier runs (census `ours`).
        machine = args.machine or "cloud"
        before = census(cli, out, "before")
        receipt["census_before"] = {k: v for k, v in before.items() if k != "machines"}
        if before.get("ours"):
            receipt["leftovers_deleted"] = delete_machines(cli, set(before["ours"]) - {args.machine}, "leftovers")
        if args.codex_stub and "codex" in args.harness.split(","):
            CODEX_STUBBED = True
        receipt["stub"] = {"codex": bool(args.codex_stub), "claude": bool(args.claude_stub)}
        global CLAUDE_PROFILE, CLAUDE_STUB, MACHINE_ARG
        CLAUDE_PROFILE = args.claude_profile
        MACHINE_ARG = args.machine
        if args.claude_stub and "claude" in args.harness.split(","):
            CLAUDE_STUB = {}
        signed_out: dict[str, str] = {}  # harness -> why its later rows are not started
        for down in args.harness_down:  # the rig's preflight (cloud-move-matrix.sh): the agent answered no prompt
            h, _, why = down.partition("=")
            signed_out[h] = f"the preflight prompt failed: {why}"
        failed_starts: dict[str, list[str]] = {}
        for harness in args.harness.split(","):
            for name in names:
                kind, only, fn, _ = SCENARIOS[name]
                folder_name = f"{harness}-{name}"
                sdir = out / folder_name
                sdir.mkdir(exist_ok=True)
                cli.log_dir = sdir
                if only and harness not in only:
                    continue
                folder = make_folder(work / "folders", folder_name, kind)
                s = Scenario(cli, harness, name, folder, sdir, machine)
                t0 = time.monotonic()
                try:
                    if harness in signed_out:
                        # The model API already refused this harness's sign-in this run: every later start would
                        # wait out its retries (up to SEND_S each) and starve the other harness of the step's time.
                        s.step("start here", False, 0, why=f"not started: {harness} could not answer earlier "
                               f"this run ({signed_out[harness]})")
                    elif s.start():
                        failed_starts[harness] = []
                        fn(s)
                    elif SIGNED_OUT.search(s.row.get("why", "")):
                        signed_out[harness] = f"{s.name}: the model API refused its sign-in"
                    else:
                        # Two starts in a row that never answered (run 47618105643: every row "the turn is still
                        # running after 300s", 15 x 300 s, and the step's 5400 s ran out three codex rows in) say the
                        # agent cannot answer here; the rest of its rows would only take the other harness's time.
                        failed_starts.setdefault(harness, []).append(s.name)
                        if len(failed_starts[harness]) >= 2:
                            signed_out[harness] = f"{', '.join(failed_starts[harness])}: two starts in a row failed"
                except Exception as exc:  # a scenario's own bug fails that scenario, not the run
                    s.step("scenario raised", False, why=f"{type(exc).__name__}: {exc}")
                finally:
                    try:
                        s.cleanup()
                    except Exception as exc:
                        s.row["cleanup"] = f"raised {exc}"
                s.row["wall_ms"] = round((time.monotonic() - t0) * 1000)
                skipped = any(st.get("skipped") for st in s.row["steps"])
                s.row["result"] = "fail" if "fail_step" in s.row and not (skipped and s.row["fail_step"].startswith(
                    "send with")) else "partial" if skipped else "pass"
                receipt["rows"].append(s.row)
                (sdir / "row.json").write_text(json.dumps(s.row, indent=2) + "\n")
                (out / "matrix.json").write_text(json.dumps(receipt, indent=2) + "\n")
    except Rig as rig:
        print(f"CMM rig: {rig}")
        receipt["rig"] = str(rig)
    finally:
        if args.projection != "as-is":  # back to the app's default
            subprocess.run([tui, "link", "project", "moves", "on" if args.projection == "off" else "off"],
                           env=cli.env, capture_output=True)
        if made:
            receipt["machine_deleted"] = kill_machine(cli, made)
            print(f"CMM machine {made} deleted: {receipt['machine_deleted']}", flush=True)
        if MOVED_TO - {args.machine}:
            receipt["teardown"] = delete_machines(cli, MOVED_TO - {args.machine}, "teardown")
        receipt["census_after"] = {k: v for k, v in census(cli, out, "after").items() if k != "machines"}
    md = table(receipt["rows"], receipt)
    (out / "matrix.md").write_text(md)
    (out / "matrix.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(md)
    if receipt.get("rig"):
        return 3
    return 1 if any(r["result"] == "fail" for r in receipt["rows"]) else 0


if __name__ == "__main__":
    sys.exit(main())
