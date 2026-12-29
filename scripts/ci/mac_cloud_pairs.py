#!/usr/bin/env python3
"""Mac<->cloud runtime pairs across the shipped window (cmuxterm-hq RFD 0247, Building row "Mac<->cloud runtime
pairs"). Headless, on Linux, no network but loopback once the binaries are down.

Each cell runs two real acpmux daemons of different commits on 127.0.0.1 and links them the way a Mac links a Cloud
machine: the Mac's daemon adds the Cloud machine's daemon as a machine over WebSocket (`acpmux machine add NAME
ws://... --token T`, the app's "Add machine"), and the cell passes only when the link reaches `connected` and
`machine status` reads the remote back as reachable with its build. Two directions:

  forward  every shipped Mac app (each NIGHTLY and stable build the appcasts still serve) as the client, against
           the Cloud machine build under test (HEAD: the commit the channel is about to point at) as the server
  reverse  the Mac build under test (HEAD) as the client, against the commit the Cloud machine channel serves now

The Mac side is the commit's Linux acpmux daemon (cmux-tui/<sha>/cmux-tui-acpmux-x86_64-unknown-linux-musl, the same
source as the app's bin/ acpmux daemon); the Cloud side is the commit's cmux-tui run as `acpmux` (argv[0], as
/opt/cmux/current links it on a Cloud machine), from cmux-tui/<sha>/ or, for the channel's commit, the exact URL and
sha256 the signed channel names. Every download is checked against its manifest's sha256.

Terminal-host cells (`--kinds acpmux,terminal`, which mac-cloud-pair-skew.sh passes; the default stays
acpmux so older callers and their tests see the cells they expect) pair the other client a Mac has of
a Cloud machine: its cmux-tui reaching the Cloud machine's cmux-tui, whose terminals each run in their own terminal
host. The Cloud side is the commit's cmux-tui started with the argv a baked Cloud machine starts it with
(`server start --session cloud --remote-ws ADDR --remote-ws-insecure-bind --remote-ws-trusted-carrier`), on loopback.
The Mac side is the commit's cmux-tui running `remote connect ws://ADDR/v1/link --carrier --headless --local-socket S`.
The cell passes only when `identify` through S answers within the link budget and a terminal created through S on the
Cloud machine prints a marker that `read-screen` reads back. Its lines read "<verdict> <direction>: terminal Mac ...",
so the point script's "red forward:" / "red reverse:" hold covers them unchanged.

A cell that cannot run (its commit unresolved, a binary not published or not matching, the runner broke on it) is
"unjudged" and names the build: never a pass (RFD 0247 goal 6), and kept apart from "red", a pair that ran and did not
link. Only red holds the channel; unjudged warns until the shipped-build ledger rebuilds the builds it lacks.

Writes:
  --out   line 1 "commit <sha> rc <exit>", then one line per cell: what cmux-machine-channel-point.sh reads
  --json  the receipt: every cell, its builds, verdict, link time and the reason when red
Exit: 0 every cell passed, 1 a cell is red, 2 the window itself could not be read.

  mac_cloud_pairs.py --head SHA --work DIR [--out F] [--json F] [--head-server BIN] [--head-client BIN]
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import dataclasses
import hashlib
import json
import os
import re
import secrets
import select
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402
import protocol_skew_check as skew  # noqa: E402  (the shipped window and the channel's commit, one reader)

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
_PORT_LOCK = threading.Lock()
_ALLOCATED_PORTS: set[int] = set()

FILES = "https://files.cmux.com/cmux-tui"
CHANNEL = "https://files.cmux.com/cmux-tui/channels/cloud-machine.json"
TARGET = "x86_64-unknown-linux-musl"
CLIENT_NAME = f"cmux-tui-acpmux-{TARGET}"  # the Mac app's acpmux, built for Linux
SERVER_NAME = f"cmux-tui-{TARGET}"  # the Cloud machine's cmux-tui (acpmux by argv[0])
SHA = re.compile(r"[0-9a-f]{40}")
READY_S = 30.0
LINK_S = 30.0
SCREEN_S = 20.0  # a terminal created on the Cloud machine prints its marker, read back through the link
KINDS = ("acpmux", "terminal")


@dataclasses.dataclass
class Side:
    label: str  # "nightly 4c81d308706", "HEAD d391fa1d35f", "channel 9972cb656d3"
    commit: str | None
    binary: str | None = None
    problem: str | None = None  # why it has no binary: the cell is red


@dataclasses.dataclass
class Cell:
    direction: str  # forward | reverse
    client: Side
    server: Side
    ok: bool = False
    link_ms: int | None = None
    remote_build: str | None = None
    reason: str | None = None
    unjudged: bool = False  # no result: the pair never ran, so it is neither a pass nor a link failure
    kind: str = "acpmux"  # acpmux: the machine link; terminal: cmux-tui's remote link and a Cloud terminal
    read_ms: int | None = None  # terminal: from the link up to the Cloud terminal's marker read back

    def line(self) -> str:
        what = "terminal " if self.kind == "terminal" else ""
        head = f"{self.direction}: {what}Mac {self.client.label} -> Cloud {self.server.label}"
        if self.ok and self.kind == "terminal":
            return f"pass {head} (linked in {self.link_ms} ms, terminal read back in {self.read_ms} ms, " \
                   f"remote build {self.remote_build})"
        if self.ok:
            return f"pass {head} (connected in {self.link_ms} ms, remote build {self.remote_build})"
        return f"{'unjudged' if self.unjudged else 'red'} {head}: {self.reason}"


def fetch_bytes(url: str) -> bytes | None:
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "mac-cloud-pairs/1"})
        _, body, _ = _HTTP_POOL.request(request, 30.0, follow_redirects=True, raise_errors=True)
        return body
    except (OSError, ValueError):
        return None


def sha256_file(path: str) -> str:
    with open(path, "rb") as f:
        if _HAS_FILE_DIGEST:
            return hashlib.file_digest(f, "sha256").hexdigest()
        digest = hashlib.sha256()
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
        return digest.hexdigest()


def download(url: str, sha256: str, dest: str) -> str | None:
    """dest when its bytes match sha256 (kept across cells and reruns), else a reason."""
    if os.path.exists(dest) and sha256_file(dest) == sha256:
        return None
    tmp = f"{dest}.{os.getpid()}.{threading.get_ident()}.part"
    run = subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "600", "-o", tmp, url],
                         capture_output=True, text=True)
    if run.returncode != 0:
        try:
            os.remove(tmp)
        except OSError:
            pass
        return f"{url} could not be downloaded (curl {run.returncode})"
    if sha256_file(tmp) != sha256:
        os.remove(tmp)
        return f"{url} does not match its sha256 {sha256[:12]}"
    os.chmod(tmp, 0o755)
    os.replace(tmp, dest)
    return None


def manifest_sha(commit: str, name: str) -> tuple[str | None, str | None]:
    raw = fetch_bytes(f"{FILES}/{commit}/manifest.json")
    if raw is None:
        return None, f"cmux-tui/{commit[:11]}/manifest.json is not published"
    try:
        sha = json.loads(raw).get("binaries", {}).get(name)
    except (ValueError, AttributeError):
        return None, f"cmux-tui/{commit[:11]}/manifest.json is not JSON"
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
        return None, f"cmux-tui/{commit[:11]}/manifest.json names no {name}"
    return sha, None


def as_acpmux(binary: str, work: str, label: str) -> str:
    """A path named `acpmux` that runs binary: cmux-tui serves acpmux when argv[0] is acpmux."""
    return named(binary, work, label, "acpmux")


def named(binary: str, work: str, label: str, name: str) -> str:
    """A path called name that runs binary (the multi-call binary picks its role by argv[0])."""
    folder = os.path.join(work, "bin", re.sub(r"[^A-Za-z0-9]+", "-", label))
    os.makedirs(folder, exist_ok=True)
    link = os.path.join(folder, name)
    if os.path.islink(link) or os.path.exists(link):
        os.remove(link)
    os.symlink(os.path.abspath(binary), link)
    return link


def resolve(side: Side, name: str, work: str, url: str | None = None, sha256: str | None = None) -> Side:
    if side.binary or side.problem:
        return side
    if not side.commit:
        side.problem = "its commit could not be resolved"
        return side
    if sha256 is None:
        sha256, problem = manifest_sha(side.commit, name)
        if problem:
            side.problem = problem
            return side
    dest = os.path.join(work, "dl", f"{name}-{side.commit}")
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    problem = download(url or f"{FILES}/{side.commit}/{name}", sha256, dest)
    if problem:
        side.problem = problem
    else:
        side.binary = dest
    return side


def channel_side(url: str, work: str) -> Side:
    """The channel's commit, with the binary URL and sha256 the signed payload names (not the commit dir's)."""
    raw = fetch_bytes(url)
    try:
        payload = json.loads(base64.b64decode(json.loads(raw or b"")["payload"]))
        commit = payload["commit"]
        entry = payload["targets"][TARGET]["cmux-tui"]
    except (ValueError, KeyError, TypeError):
        return Side("channel (unread)", None, problem=f"{url} could not be read")
    if not isinstance(commit, str) or not SHA.fullmatch(commit):
        return Side("channel (unread)", None, problem=f"{url} names no commit")
    side = Side(f"channel {commit[:11]}", commit)
    return resolve(side, SERVER_NAME, work, entry.get("url"), entry.get("sha256"))


# cmux-tui peer_demand.rs DIAL_AT_START_ENV.
DIAL_AT_START = "ACPMUX_PEER_DIAL_AT_START"


class Daemon:
    def __init__(self, acpmux: str, home: str, listen: bool, token: str | None):
        self.acpmux = acpmux
        self.home = home
        os.makedirs(home, exist_ok=True)
        self.env = {
            "HOME": home, "PATH": "/usr/bin:/bin", "ACPMUX_HOME": os.path.join(home, "acpmux"),
            # A unix socket path stays under 104 bytes: a short name beside a short work dir.
            "ACPMUX_SOCKET": os.path.join(home, "s"), "ACPMUX_CATALOG_FETCH": "0", "ACPMUX_LOGIN_ENV": "0",
            # As scripts/cmux-next/acpmux-skew-matrix.py: nothing reaches past loopback or into a real HOME.
            "ACPMUX_REGISTRY_FETCH": "0", "ACPMUX_HEALTH_FETCH": "0", "ACPMUX_SPARE_HARNESS": "0",
            "TMPDIR": home, "CMUX_TUI_STATE_DIR": os.path.join(home, "state"),
            "CMUX_TUI_CONFIG": os.path.join(home, "no-config.toml"),
            # The cell's `machine add` is the daemon's first local client, and 100 ms after it the daemon's
            # peer-start gate (cmux-tui daemon.rs "peer-start-gate") starts every saved peer again, lazily
            # (peer_demand.rs): it replaces the peer the add is dialing (hub/peers.rs `spawn_peer`) with one
            # parked until used, which `machine status` does not wake. A cell passed only when `machine ls`
            # read `connected` inside those 100 ms. 2026-12-16, cmux-ci jobs fbea81ae, 6f2c74d9, 46e5cd8a: one
            # forward cell in three to eighteen read `idle` for 30 s, peers/cloud.json missing or last seen once.
            # The daemon's switch for saved peers makes the replacement dial; the link it then makes is judged.
            DIAL_AT_START: "1",
        }
        args = [acpmux, "daemon", "run", "--ready-fd", "1", "--log", "warn"]
        if listen:
            args += ["--listen", "127.0.0.1:0", "--token", token or ""]
        self.err = open(os.path.join(home, "daemon.err"), "w")
        self.proc = subprocess.Popen(args, env=self.env, stdout=subprocess.PIPE, stderr=self.err)
        self.ready: dict | None = None

    def wait_ready(self) -> str | None:
        # Raw reads through select: a non-blocking text pipe raises on Linux when no bytes are there yet
        # (TextIOWrapper.read concatenates the raw read's None), which ended the first live run with a traceback.
        deadline = time.monotonic() + READY_S
        assert self.proc.stdout is not None
        fd = self.proc.stdout.fileno()
        buffer = b""
        while time.monotonic() < deadline:
            readable, _, _ = select.select([fd], [], [], 0.1)
            chunk = os.read(fd, 65536) if readable else b""
            buffer += chunk
            for line in buffer.decode("utf-8", "replace").splitlines():
                try:
                    record = json.loads(line)
                except ValueError:
                    continue  # a log line before the ready line
                if isinstance(record, dict) and record.get("ready"):
                    self.ready = record
                    return None
            if readable and not chunk:  # stdout closed: wait for the daemon instead of spinning on EOF
                time.sleep(0.1)
            if not chunk and self.proc.poll() is not None:
                return f"its daemon exited {self.proc.returncode} before ready: {self.tail()}"
        return f"its daemon was not ready in {READY_S:.0f} s: {self.tail()}"

    def cli(self, *args: str, timeout: float = 20) -> subprocess.CompletedProcess:
        return subprocess.run([self.acpmux, *args], env=self.env, capture_output=True, text=True, timeout=timeout)

    def tail(self) -> str:
        try:
            with open(os.path.join(self.home, "daemon.err")) as f:
                lines = [line.strip() for line in f if line.strip()]
        except OSError:
            return ""
        return " | ".join(lines[-3:])[-400:]

    def stop(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.err.close()


def peer_state(listing: object, name: str) -> dict | None:
    """The entry for machine `name` anywhere in `machine ls --json` (its shape moves between builds)."""
    if isinstance(listing, dict):
        if listing.get("name") == name and ("state" in listing or "link" in listing):
            return listing
        values = listing.values()
    elif isinstance(listing, list):
        values = listing
    else:
        return None
    for value in values:
        found = peer_state(value, name)
        if found:
            return found
    return None


def run_cell(cell: Cell, work: str, index: int) -> Cell:
    for side, role in ((cell.client, "Mac"), (cell.server, "Cloud")):
        if side.problem or not side.binary:
            cell.reason = f"the {role} build {side.label} has no result: {side.problem}"
            cell.unjudged = True
            return cell
    if cell.kind == "terminal":
        return run_terminal_cell(cell, work, index)
    token = secrets.token_hex(16)
    root = os.path.join(work, f"c{index}")
    if os.path.exists(root):
        shutil.rmtree(root)
    server = Daemon(cell.server.binary, os.path.join(root, "s"), listen=True, token=token)
    client = Daemon(cell.client.binary, os.path.join(root, "c"), listen=False, token=None)
    try:
        for daemon, role, label in ((server, "Cloud", cell.server.label), (client, "Mac", cell.client.label)):
            problem = daemon.wait_ready()
            if problem:
                cell.reason = f"the {role} build {label}: {problem}"
                return cell
        listen = (server.ready or {}).get("listen", "")
        started = time.monotonic()
        add = client.cli("machine", "add", "cloud", f"ws://{listen}", "--token", token)
        if add.returncode != 0:
            cell.reason = f"`machine add` exited {add.returncode}: {(add.stderr or add.stdout).strip()[-300:]}"
            return cell
        state, listing, asked, link_ms, status, row = None, "", 0.0, None, None, None
        while time.monotonic() - started < LINK_S:
            # A saved peer is dialed only when something uses it, and listing never does (cmux-tui
            # peer_demand.rs: "Listing never dials"). `machine status` asks the machine live, the
            # use a person's first look at it makes. 2026-12-16, cmux-ci jobs b6175d98 and f7d94496:
            # polling `machine ls` alone left every pair with a 4c81d30 client `idle` for 30 s, 0 frames.
            if time.monotonic() - asked >= 5:
                asked = time.monotonic()
                try:
                    client.cli("machine", "status", "cloud", "--json", timeout=10)
                except subprocess.TimeoutExpired:
                    pass  # the ls below says what the link did
            ls = client.cli("machine", "ls", "--json")
            listing = (ls.stdout or ls.stderr or "").strip()
            try:
                state = peer_state(json.loads(ls.stdout or "null"), "cloud")
            except ValueError:
                state = None
            if state and (state.get("state") == "connected" or state.get("link") == "connected"):
                if link_ms is None:
                    link_ms = int((time.monotonic() - started) * 1000)
                # The read-back is asked of the link that stays: the gate's replacement (see DIAL_AT_START)
                # can drop the first one after `ls` read it connected. 2026-12-16, cmux-ci job 5e6ef0d3: the
                # status after a connected `ls` read `reconnecting`. Both must hold inside the same LINK_S.
                status = client.cli("machine", "status", "cloud", "--json")
                asked = time.monotonic()
                try:
                    hosts = json.loads(status.stdout or "null")
                except ValueError:
                    hosts = None
                row = peer_state(hosts, "cloud") if hosts is not None else None
                if status.returncode == 0 and row and row.get("reachable") is not False:
                    break
            time.sleep(0.25)
        else:
            seen = state and (state.get("state") or state.get("link"))
            if link_ms is not None:
                cell.reason = f"`machine status cloud` did not read the Cloud machine back in {LINK_S:.0f} s " \
                              f"(exit {status.returncode}): {(status.stdout or status.stderr).strip()[-300:]}"
                return cell
            cell.reason = f"the link was not connected in {LINK_S:.0f} s (last state {seen or 'absent'}); " \
                          f"Cloud: {server.tail() or '-'}; Mac: {client.tail() or '-'}; " \
                          f"`machine ls`: {' '.join(listing.split())[-600:] or '-'}"
            return cell
        cell.link_ms = link_ms
        cell.remote_build = state.get("remoteBuild") or row.get("build") or "?"
        cell.ok = True
        return cell
    except subprocess.TimeoutExpired as e:
        cell.reason = f"`{' '.join(e.cmd[1:3])}` timed out"
        return cell
    finally:
        client.stop()
        server.stop()


def process_table() -> dict[int, tuple[int, str]]:
    """pid -> (ppid, start time) for every process, from one ps read."""
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,lstart="], capture_output=True, text=True).stdout
    table: dict[int, tuple[int, str]] = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            table[int(parts[0])] = (int(parts[1]), parts[2].strip())
    return table


def descendants(roots: list[int]) -> dict[int, str]:
    """Every live descendant of ROOTS, recorded as pid -> start time so a later kill can check it is the same one."""
    table = process_table()
    children: dict[int, list[int]] = {}
    for pid, (ppid, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    found: dict[int, str] = {}
    todo = list(roots)
    while todo:
        for child in children.get(todo.pop(), []):
            if child not in found:
                found[child] = table[child][1]
                todo.append(child)
    return found


def kill_recorded(recorded: dict[int, str]) -> None:
    """SIGKILL each recorded pid still alive with the start time it was recorded with (never a reused pid)."""
    table = process_table()
    for pid, started in recorded.items():
        if table.get(pid, (0, ""))[1] == started:
            try:
                os.kill(pid, 9)
            except OSError:
                pass


def free_port() -> int:
    with _PORT_LOCK:
        for _ in range(32):
            with socket.socket() as s:
                s.bind(("127.0.0.1", 0))
                port = s.getsockname()[1]
            if port not in _ALLOCATED_PORTS:
                _ALLOCATED_PORTS.add(port)
                return port
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def tui_env(home: str) -> dict:
    """An isolated cmux-tui environment: its own HOME, runtime, state and config, and nothing fetched."""
    for sub in ("rt", "state", "config", "data", "cache", "tui"):
        os.makedirs(os.path.join(home, sub), exist_ok=True)
    os.chmod(os.path.join(home, "rt"), 0o700)
    return {
        "HOME": home, "PATH": "/usr/bin:/bin", "TMPDIR": home, "SHELL": "/bin/sh", "TERM": "xterm-256color",
        "XDG_RUNTIME_DIR": os.path.join(home, "rt"), "XDG_STATE_HOME": os.path.join(home, "state"),
        "XDG_CONFIG_HOME": os.path.join(home, "config"), "XDG_DATA_HOME": os.path.join(home, "data"),
        "XDG_CACHE_HOME": os.path.join(home, "cache"), "CMUX_TUI_STATE_DIR": os.path.join(home, "tui"),
        "ACPMUX_HOME": os.path.join(home, "acpmux"), "ACPMUX_CATALOG_FETCH": "0", "ACPMUX_LOGIN_ENV": "0",
        "ACPMUX_REGISTRY_FETCH": "0", "ACPMUX_HEALTH_FETCH": "0", "ACPMUX_SPARE_HARNESS": "0",
    }


def tail_of(path: str) -> str:
    try:
        with open(path, errors="replace") as f:
            lines = [line.strip() for line in f if line.strip()]
    except OSError:
        return ""
    return " | ".join(lines[-3:])[-400:]


class Link:
    """One JSON-lines connection to a cmux-tui socket (transports.md: one request per line, `id` echoed)."""

    def __init__(self, path: str, timeout: float):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        self.sock.connect(path)
        self.buffer = b""
        self.next_id = 0

    def ask(self, request: dict, timeout: float = 10.0) -> dict:
        self.next_id += 1
        request = {"id": self.next_id, **request}
        self.sock.sendall((json.dumps(request) + "\n").encode())
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                try:
                    reply = json.loads(line)
                except ValueError:
                    continue
                if isinstance(reply, dict) and reply.get("id") == self.next_id:
                    if not reply.get("ok"):
                        raise RuntimeError(f"`{request['cmd']}`: {json.dumps(reply.get('error'))[:300]}")
                    return reply.get("data") or {}
            self.sock.settimeout(max(0.05, deadline - time.monotonic()))
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError(f"`{request['cmd']}`: the socket closed")
            self.buffer += chunk
        raise TimeoutError(f"`{request['cmd']}` had no answer in {timeout:.0f} s")

    def close(self) -> None:
        self.sock.close()


def run_terminal_cell(cell: Cell, work: str, index: int) -> Cell:
    """The Mac's cmux-tui links to the Cloud machine's cmux-tui and opens a terminal there."""
    root = os.path.join(work, f"t{index}")
    if os.path.exists(root):
        shutil.rmtree(root)
    port = free_port()
    server_home, client_home = os.path.join(root, "s"), os.path.join(root, "c")
    server_env, client_env = tui_env(server_home), tui_env(client_home)
    procs: list[tuple[subprocess.Popen, object]] = []

    def start(args: list[str], env: dict, log: str) -> subprocess.Popen:
        err = open(log, "w")
        proc = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL, stdout=err, stderr=subprocess.STDOUT,
                                start_new_session=True)
        procs.append((proc, err))
        return proc

    server_log, client_log = os.path.join(server_home, "daemon.log"), os.path.join(client_home, "connect.log")
    # The argv a baked Cloud machine's cmux-devbox-boot starts (docs/cloud-guest-upgrades.md), on loopback.
    server = start([cell.server.binary, "server", "start", "--session", "cloud", "--remote-ws", f"127.0.0.1:{port}",
                    "--remote-ws-insecure-bind", "--remote-ws-trusted-carrier"], server_env, server_log)
    link: Link | None = None
    try:
        deadline = time.monotonic() + READY_S
        while True:
            if server.poll() is not None:
                cell.reason = f"the Cloud build {cell.server.label}: its daemon exited {server.returncode} " \
                              f"before it listened: {tail_of(server_log)}"
                return cell
            try:
                socket.create_connection(("127.0.0.1", port), timeout=1).close()
                break
            except OSError:
                if time.monotonic() > deadline:
                    cell.reason = f"the Cloud build {cell.server.label}: its daemon did not listen in " \
                                  f"{READY_S:.0f} s: {tail_of(server_log)}"
                    return cell
                time.sleep(0.1)
        sock = os.path.join(client_home, "l.sock")
        started = time.monotonic()
        client = start([cell.client.binary, "remote", "connect", f"ws://127.0.0.1:{port}/v1/link", "--carrier",
                        "--session", "cloud", "--headless", "--json", "--state-dir", os.path.join(client_home, "rs"),
                        "--local-socket", sock, "--connect-timeout-seconds", str(int(LINK_S))],
                       client_env, client_log)
        identity, problem = None, None
        while time.monotonic() - started < LINK_S:
            if client.poll() is not None:
                out = tail_of(client_log)
                if re.search(r"unknown (option|argument|flag)|unexpected argument|unrecognized", out, re.I):
                    # A shipped build that has no carrier client never dials a Cloud machine this way.
                    cell.reason = f"the Mac build {cell.client.label} has no result: its `remote connect` " \
                                  f"refused the carrier route: {out}"
                    cell.unjudged = True
                    return cell
                cell.reason = f"`remote connect` exited {client.returncode} before the link was up: {out}; " \
                              f"Cloud: {tail_of(server_log) or '-'}"
                return cell
            if os.path.exists(sock):
                try:
                    link = Link(sock, 5)
                    identity = link.ask({"cmd": "identify"}, timeout=5)
                    break
                except (OSError, RuntimeError, TimeoutError) as error:
                    problem = str(error)
                    if link:
                        link.close()
                        link = None
            time.sleep(0.25)
        if identity is None or link is None:
            cell.reason = f"the link was not up in {LINK_S:.0f} s (last: {problem or 'no local socket'}); " \
                          f"Mac: {tail_of(client_log) or '-'}; Cloud: {tail_of(server_log) or '-'}"
            return cell
        cell.link_ms = int((time.monotonic() - started) * 1000)
        cell.remote_build = identity.get("build_commit") or identity.get("version") or "?"
        if identity.get("session") not in (None, "cloud"):
            cell.reason = f"`identify` through the link answered session {identity.get('session')!r}, " \
                          f"not the Cloud machine's"
            return cell
        marker = f"pair-{secrets.token_hex(6)}"
        opened = time.monotonic()
        workspace = link.ask({"cmd": "create-workspace", "name": marker})
        key = workspace.get("key")
        created = link.ask({"cmd": "create-terminal", "key": key, "name": marker, "cols": 80, "rows": 24,
                            "argv": ["/bin/sh", "-c", f"printf '%s-%s\\n' {marker} up; exec sleep 120"]})
        surface = created.get("surface")
        if surface is None:
            cell.reason = f"`create-terminal` on the Cloud machine named no surface: {json.dumps(created)[:300]}"
            return cell
        text = ""
        while time.monotonic() - opened < SCREEN_S:
            text = str(link.ask({"cmd": "read-screen", "surface": surface}).get("text") or "")
            if f"{marker}-up" in text:
                break
            time.sleep(0.2)
        else:
            cell.reason = f"the Cloud terminal's marker was not read back in {SCREEN_S:.0f} s " \
                          f"(screen: {' '.join(text.split())[-200:] or 'empty'}); Cloud: {tail_of(server_log) or '-'}"
            return cell
        cell.read_ms = int((time.monotonic() - opened) * 1000)
        for request in ({"cmd": "close-terminal", "terminal_id": created.get("terminal_id")},
                        {"cmd": "close-workspace", "key": key}):
            try:
                link.ask(request, timeout=5)
            except (OSError, RuntimeError, TimeoutError):
                pass  # the daemons stop next; their terminals go with them
        cell.ok = True
        return cell
    except (OSError, RuntimeError, TimeoutError) as error:
        cell.reason = f"{type(error).__name__}: {error}; Mac: {tail_of(client_log) or '-'}; " \
                      f"Cloud: {tail_of(server_log) or '-'}"
        return cell
    finally:
        if link:
            link.close()
        # Terminal hosts outlive their daemon by design (docs/cloud-guest-upgrades.md): each is a setsid child of
        # its daemon, so record the daemons' descendants while they still are, and end those after the daemons.
        hosts = descendants([proc.pid for proc, _ in procs])
        for proc, err in reversed(procs):
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, 15)
                    proc.wait(timeout=10)
                except (OSError, subprocess.TimeoutExpired):
                    try:
                        os.killpg(proc.pid, 9)
                    except OSError:
                        pass
                    proc.wait()
            err.close()
        kill_recorded(hosts)


def shipped_window(nightly_feed: str, stable_feed: str, stable_notes: str) -> tuple[list[Side], list[str]]:
    """Every shipped Mac build as a Side, one per commit, and the feeds that could not be read."""
    sources = [(name, feed, notes) for name, feed, notes in (
        ("nightly", nightly_feed, None),
        ("stable", stable_feed, stable_notes),
    ) if feed]
    if len(sources) > 1:
        with ThreadPoolExecutor(max_workers=len(sources)) as pool:
            fetched = list(pool.map(lambda item: skew.shipped_builds(item[1], item[2]), sources))
    else:
        fetched = [skew.shipped_builds(item[1], item[2]) for item in sources]
    sides: list[Side] = []
    unread: list[str] = []
    seen: set[str] = set()
    for (name, feed, _notes), builds in zip(sources, fetched):
        if not builds:
            unread.append(f"no {name} build could be read from {feed}")
            continue
        for build, sha in builds:
            if sha is None:
                sides.append(Side(f"{name} build {build}", None, problem="no sourceCommit and no notes head"))
            elif sha not in seen:
                seen.add(sha)
                sides.append(Side(f"{name} {sha[:11]}", sha))
    return sides, unread


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--head", required=True, help="the commit under test (the channel's next commit)")
    parser.add_argument("--work", required=True, help="downloads and daemon homes (keep it short: unix sockets)")
    parser.add_argument("--head-server", help="HEAD's cmux-tui binary (default: cmux-tui/<head>/ download)")
    parser.add_argument("--head-client", help="HEAD's acpmux binary (default: cmux-tui/<head>/ download)")
    parser.add_argument("--channel", default=CHANNEL, help="the signed Cloud machine channel ('' skips reverse)")
    parser.add_argument("--nightly-feed", default=skew.NIGHTLY_FEED, help="'' skips the NIGHTLY builds")
    parser.add_argument("--stable-feed", default=skew.STABLE_FEED, help="'' skips the stable builds")
    parser.add_argument("--stable-notes", default=skew.STABLE_NOTES)
    parser.add_argument("--out", help="verdict file for cmux-machine-channel-point.sh")
    parser.add_argument("--json", dest="json_out", help="the receipt")
    parser.add_argument("--kinds", default="acpmux", help="acpmux (default), terminal, or acpmux,terminal")
    args = parser.parse_args(argv)
    if not SHA.fullmatch(args.head):
        parser.error("--head must be a 40-hex commit")
    kinds = [kind for kind in args.kinds.split(",") if kind]
    if not kinds or any(kind not in KINDS for kind in kinds):
        parser.error(f"--kinds takes {', '.join(KINDS)}")
    work = os.path.abspath(args.work)
    os.makedirs(work, exist_ok=True)
    started = time.monotonic()

    head = args.head
    head_server = Side(f"HEAD {head[:11]}", head)
    if args.head_server:
        head_server.binary = args.head_server
    head_client = Side(f"HEAD {head[:11]}", head)
    if args.head_client:
        head_client.binary = args.head_client
    with ThreadPoolExecutor(max_workers=4) as pool:
        f_head_srv = pool.submit(resolve, head_server, SERVER_NAME, work)
        f_head_cli = pool.submit(resolve, head_client, CLIENT_NAME, work)
        f_shipped = pool.submit(shipped_window, args.nightly_feed, args.stable_feed, args.stable_notes)
        f_channel = pool.submit(channel_side, args.channel, work) if args.channel else None
        f_head_srv.result()
        f_head_cli.result()
        shipped, unread = f_shipped.result()
        channel = f_channel.result() if f_channel is not None else None

    # Resolve all needed shipped binaries in parallel, deduplicated by (commit, binary_name) so
    # two cells sharing an artifact never race on the same download path.
    wanted_names: list[str] = []
    if "acpmux" in kinds:
        wanted_names.append(CLIENT_NAME)
    if "terminal" in kinds:
        wanted_names.append(SERVER_NAME)
    resolved_shipped: dict[tuple[int, str], Side] = {}
    unique_jobs: dict[tuple[str, str], Side] = {}
    for idx, side in enumerate(shipped):
        for bin_name in wanted_names:
            if side.commit and not side.problem and not side.binary:
                key = (side.commit, bin_name)
                if key not in unique_jobs:
                    unique_jobs[key] = dataclasses.replace(side)
            else:
                resolved_shipped[(idx, bin_name)] = resolve(dataclasses.replace(side), bin_name, work)
    if unique_jobs:
        if len(unique_jobs) > 1:
            with ThreadPoolExecutor(max_workers=min(6, len(unique_jobs))) as pool:
                futs = {key: pool.submit(resolve, side, key[1], work) for key, side in unique_jobs.items()}
                unique_done = {key: fut.result() for key, fut in futs.items()}
        else:
            unique_done = {key: resolve(side, key[1], work) for key, side in unique_jobs.items()}
        for idx, side in enumerate(shipped):
            for bin_name in wanted_names:
                if (idx, bin_name) not in resolved_shipped:
                    src = unique_done[(side.commit, bin_name)]
                    resolved_shipped[(idx, bin_name)] = dataclasses.replace(
                        side, binary=src.binary, problem=src.problem
                    )

    cells: list[Cell] = []
    if "acpmux" in kinds:
        for idx, _side in enumerate(shipped):
            cells.append(Cell("forward", resolved_shipped[(idx, CLIENT_NAME)], head_server))
        if channel:
            cells.append(Cell("reverse", head_client, dataclasses.replace(channel)))
    if "terminal" in kinds:
        # The Mac's cmux-tui is the client here: each side is the commit's cmux-tui, run under its own name.
        head_tui = dataclasses.replace(head_server)
        for idx, _side in enumerate(shipped):
            cells.append(Cell("forward", resolved_shipped[(idx, SERVER_NAME)], head_tui, kind="terminal"))
        if channel:
            cells.append(Cell("reverse", head_tui, dataclasses.replace(channel), kind="terminal"))

    # acpmux is called by argv[0]: link every binary under the name it answers to (cmux-tui for terminal cells).
    linked: dict[tuple[str, str], str] = {}
    for cell in cells:
        name = "cmux-tui" if cell.kind == "terminal" else "acpmux"
        for side in (cell.client, cell.server):
            if side.binary and not os.path.basename(side.binary) == name:
                key = (os.path.abspath(side.binary), name)
                if key not in linked:
                    linked[key] = as_acpmux(side.binary, work, side.label + key[0][-8:]) if name == "acpmux" \
                        else named(side.binary, work, side.label + key[0][-8:] + "-tui", name)
                side.binary = linked[key]

    def _run_one_cell(item: tuple[int, Cell]) -> None:
        index, cell = item
        try:
            run_cell(cell, work, index)
        except Exception as error:  # one broken cell is a red cell with its reason, not a runner with no verdict
            cell.ok, cell.unjudged = False, True
            cell.reason = f"this pair has no result: the runner failed on it: {type(error).__name__}: {error}"

    if len(cells) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(cells))) as pool:
            list(pool.map(_run_one_cell, enumerate(cells)))
    elif cells:
        _run_one_cell((0, cells[0]))

    red = [cell for cell in cells if not cell.ok and not cell.unjudged]
    unjudged = [cell for cell in cells if cell.unjudged]
    # rc 1: a pair ran and did not link. rc 3: nothing broke, but some pair has no result (not a pass). rc 2: nothing ran.
    rc = 2 if unread and not cells else (1 if red else (3 if unjudged or unread else 0))
    lines = [cell.line() for cell in cells] + [f"unjudged window: {why}" for why in unread]
    lines.append(f"mac-cloud pairs: {len(red)} red, {len(unjudged) + len(unread)} unjudged, "
                 f"{len(cells) - len(red) - len(unjudged)} pass of {len(cells) + len(unread)} cell(s) "
                 f"in {time.monotonic() - started:.1f} s")
    for line in lines:
        prefix = {"red ": "::error::", "unjudged ": "::warning::"}.get(line[:line.find(" ") + 1], "")
        print(f"{prefix}{line}")
    if args.out:
        with open(args.out, "w") as f:
            f.write(f"commit {head} rc {rc}\n" + "\n".join(lines) + "\n")
    if args.json_out:
        receipt = {
            "head": head, "rc": rc, "seconds": round(time.monotonic() - started, 1), "unread": unread,
            "cells": [{"kind": c.kind, "direction": c.direction, "read_ms": c.read_ms, "client": c.client.label, "client_commit": c.client.commit,
                       "server": c.server.label, "server_commit": c.server.commit, "ok": c.ok,
                       "unjudged": c.unjudged, "link_ms": c.link_ms, "remote_build": c.remote_build, "reason": c.reason} for c in cells],
        }
        with open(args.json_out, "w") as f:
            json.dump(receipt, f, indent=2)
            f.write("\n")
    return rc


if __name__ == "__main__":
    sys.exit(main())
