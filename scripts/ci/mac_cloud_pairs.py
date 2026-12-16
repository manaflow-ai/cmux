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
import dataclasses
import hashlib
import json
import os
import re
import secrets
import select
import shutil
import subprocess
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import protocol_skew_check as skew  # noqa: E402  (the shipped window and the channel's commit, one reader)

FILES = "https://files.cmux.com/cmux-tui"
CHANNEL = "https://files.cmux.com/cmux-tui/channels/cloud-machine.json"
TARGET = "x86_64-unknown-linux-musl"
CLIENT_NAME = f"cmux-tui-acpmux-{TARGET}"  # the Mac app's acpmux, built for Linux
SERVER_NAME = f"cmux-tui-{TARGET}"  # the Cloud machine's cmux-tui (acpmux by argv[0])
SHA = re.compile(r"[0-9a-f]{40}")
READY_S = 30.0
LINK_S = 30.0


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

    def line(self) -> str:
        head = f"{self.direction}: Mac {self.client.label} -> Cloud {self.server.label}"
        if self.ok:
            return f"pass {head} (connected in {self.link_ms} ms, remote build {self.remote_build})"
        return f"{'unjudged' if self.unjudged else 'red'} {head}: {self.reason}"


def fetch_bytes(url: str) -> bytes | None:
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "mac-cloud-pairs/1"})
        with urllib.request.urlopen(request, timeout=30) as response:  # noqa: S310 (fixed https URLs)
            return response.read()
    except (OSError, ValueError):
        return None


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def download(url: str, sha256: str, dest: str) -> str | None:
    """dest when its bytes match sha256 (kept across cells and reruns), else a reason."""
    if os.path.exists(dest) and sha256_file(dest) == sha256:
        return None
    tmp = dest + ".part"
    run = subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "600", "-o", tmp, url],
                         capture_output=True, text=True)
    if run.returncode != 0:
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
    folder = os.path.join(work, "bin", re.sub(r"[^A-Za-z0-9]+", "-", label))
    os.makedirs(folder, exist_ok=True)
    link = os.path.join(folder, "acpmux")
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
        state, listing, asked = None, "", 0.0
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
                break
            time.sleep(0.25)
        else:
            seen = state and (state.get("state") or state.get("link"))
            cell.reason = f"the link was not connected in {LINK_S:.0f} s (last state {seen or 'absent'}); " \
                          f"Cloud: {server.tail() or '-'}; Mac: {client.tail() or '-'}; " \
                          f"`machine ls`: {' '.join(listing.split())[-600:] or '-'}"
            return cell
        cell.link_ms = int((time.monotonic() - started) * 1000)
        status = client.cli("machine", "status", "cloud", "--json")
        try:
            hosts = json.loads(status.stdout or "null")
        except ValueError:
            hosts = None
        row = peer_state(hosts, "cloud") if hosts is not None else None
        if status.returncode != 0 or not row or row.get("reachable") is False:
            cell.reason = f"`machine status cloud` did not read the Cloud machine back (exit {status.returncode}): " \
                          f"{(status.stdout or status.stderr).strip()[-300:]}"
            return cell
        cell.remote_build = state.get("remoteBuild") or row.get("build") or "?"
        cell.ok = True
        return cell
    except subprocess.TimeoutExpired as e:
        cell.reason = f"`{' '.join(e.cmd[1:3])}` timed out"
        return cell
    finally:
        client.stop()
        server.stop()


def shipped_window(nightly_feed: str, stable_feed: str, stable_notes: str) -> tuple[list[Side], list[str]]:
    """Every shipped Mac build as a Side, one per commit, and the feeds that could not be read."""
    sides: list[Side] = []
    unread: list[str] = []
    seen: set[str] = set()
    for name, feed, notes in (("nightly", nightly_feed, None), ("stable", stable_feed, stable_notes)):
        if not feed:
            continue
        builds = skew.shipped_builds(feed, notes)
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
    args = parser.parse_args(argv)
    if not SHA.fullmatch(args.head):
        parser.error("--head must be a 40-hex commit")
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
    resolve(head_server, SERVER_NAME, work)
    resolve(head_client, CLIENT_NAME, work)

    shipped, unread = shipped_window(args.nightly_feed, args.stable_feed, args.stable_notes)
    cells: list[Cell] = []
    for side in shipped:
        resolve(side, CLIENT_NAME, work)
        cells.append(Cell("forward", side, head_server))
    if args.channel:
        cells.append(Cell("reverse", head_client, channel_side(args.channel, work)))

    # acpmux is called by argv[0]: link every binary under the name it answers to.
    linked: dict[str, str] = {}
    for cell in cells:
        for side in (cell.client, cell.server):
            if side.binary and not os.path.basename(side.binary) == "acpmux":
                key = os.path.abspath(side.binary)
                linked.setdefault(key, as_acpmux(side.binary, work, side.label + key[-8:]))
                side.binary = linked[key]

    for index, cell in enumerate(cells):
        try:
            run_cell(cell, work, index)
        except Exception as error:  # one broken cell is a red cell with its reason, not a runner with no verdict
            cell.ok, cell.unjudged = False, True
            cell.reason = f"this pair has no result: the runner failed on it: {type(error).__name__}: {error}"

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
            "cells": [{"direction": c.direction, "client": c.client.label, "client_commit": c.client.commit,
                       "server": c.server.label, "server_commit": c.server.commit, "ok": c.ok,
                       "unjudged": c.unjudged, "link_ms": c.link_ms, "remote_build": c.remote_build, "reason": c.reason} for c in cells],
        }
        with open(args.json_out, "w") as f:
            json.dump(receipt, f, indent=2)
            f.write("\n")
    return rc


if __name__ == "__main__":
    sys.exit(main())
