#!/usr/bin/env python3
"""Select fresh local and loopback-peer workspaces in an isolated Nightly copy, optionally under chat load."""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import plistlib
from queue import Empty, Queue
import re
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
import uuid

NEXT_SCRIPTS = Path(__file__).resolve().parents[1] / "cmux-next"
sys.path.insert(0, str(NEXT_SCRIPTS))
import bench_memory as bm
import idle_cost_load as load

PAINT = re.compile(r"chat-open painted ms=(\d+).*\bseen=true\b")
HISTORY_LIMIT = 400
ROWS_PER_TURN = 300
STREAM_CHUNKS_PER_SECOND = 30
NIGHTLY_URL = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-{build}.dmg"


def running_side_copy(side):
    marker = dict(line.split("=", 1) for line in (side / ".side-instance").read_text().splitlines() if "=" in line)
    bundle = Path(marker["app"]).resolve()
    pid = int((side / "pid").read_text())
    with (bundle / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    executable = bundle / "Contents/MacOS" / info["CFBundleExecutable"]
    actual = subprocess.check_output(["ps", "-ww", "-p", str(pid), "-o", "comm="], text=True).strip()
    socket = Path(marker["socket"])
    if (pid <= 1 or bundle.parent != side.resolve() or ".nightly.side-" not in marker["bundle"]
            or marker.get("live") != "" or marker["bundle"] != info["CFBundleIdentifier"]
            or Path(actual).resolve() != executable or not socket.is_socket()
            or str(socket) != info["LSEnvironment"]["CMUX_NEXT_SOCKET_PATH"]
            or not re.fullmatch(r"[0-9a-f]{7,40}", info.get("CMUXCommit", ""))):
        raise RuntimeError("expected the PID, socket and bundle of an unmodified Nightly side instance")
    return bundle, socket, pid, info


def source_commit(embedded):
    resolved = subprocess.run(["git", "-C", NEXT_SCRIPTS.parent.parent, "rev-parse", "--verify", "--quiet",
                               f"{embedded}^{{commit}}"], text=True, capture_output=True)
    return resolved.stdout.strip() if resolved.returncode == 0 else embedded


def fixture_session(binary, env, rows):
    env = {key: env[key] for key in ("ACPMUX_HOME", "ACPMUX_SOCKET", "HOME", "PATH", "USER", "TMPDIR") if key in env}
    env["ACPMUX_LOGIN_ENV"] = "0"
    result = subprocess.run([binary, "new", "--no-parent", "--json", "-d", "-m", bm.FAKE_AGENT_ID, "turn: 1"],
                            env=env, text=True, capture_output=True, timeout=30, check=True)
    session = json.loads(result.stdout)["sessionId"]
    subprocess.run([binary, "wait", session, "--timeout", "30"], env=env,
                   capture_output=True, timeout=35, check=True)
    for offset in range(0, rows, ROWS_PER_TURN):
        prompt = f"rows: {min(rows - offset, ROWS_PER_TURN)}"
        subprocess.run([binary, "send", "--wait", "--quiet", "--timeout", "30", session, prompt],
                       env=env, capture_output=True, timeout=35, check=True)
    return session


def action(app, operation, **params):
    result = app.action(operation, **params)
    if result.get("error") or result.get("code"):
        raise RuntimeError(f"{operation}: {result}")
    return result


def read_log(process, events, ready):
    for line in process.stdout:
        if line.startswith("Filtering the log data "):
            ready.set()
            continue
        try:
            packet = json.loads(line)
        except ValueError:
            continue
        if "eventMessage" in packet:
            events.put(packet)
            ready.set()


def select_workspace(app, events, session, workspace, timeout, pid=None):
    session_field = f"session={session}"
    before_cpu = bm.usage(pid) if pid is not None else None
    cpu_start = time.monotonic()
    begin = time.time()
    deadline = cpu_start + timeout
    action(app, "goToWorkspace", workspace=workspace, focus=True, wait=False)
    last_mark = None
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            packet = events.get(timeout=remaining)
        except Empty:
            break
        message = packet["eventMessage"]
        if session_field not in message.split():
            continue
        when = datetime.fromisoformat(packet["timestamp"]).timestamp()
        if when < begin:
            continue
        last_mark = message.replace(session, "<fixture>")
        if receipt := PAINT.search(message):
            sample = {"status": "painted", "selection_ms": round((when - begin) * 1000, 2),
                      "pane_ms": int(receipt[1]), "mark": last_mark}
            if pid is not None:
                after_cpu = bm.usage(pid)
                if before_cpu is None or after_cpu is None or after_cpu[3] < before_cpu[3]:
                    raise RuntimeError("could not read the Nightly app's cumulative CPU time")
                sample["app_cpu_ms"] = round((after_cpu[3] - before_cpu[3]) / 1_000_000, 3)
                sample["cpu_window_ms"] = round((time.monotonic() - cpu_start) * 1000, 3)
            return sample
    return {"status": "paint_timeout", "mark": last_mark}


def history_probe(socket, session):
    start = time.monotonic()
    page = load.rpc(socket, "_acpmux/events", {"sessionId": session, "beforeSeq": 2**53 - 1, "limit": HISTORY_LIMIT},
                    timeout=15)
    elapsed = round((time.monotonic() - start) * 1000, 2)
    count = len(page.get("events", []))
    if not count:
        raise RuntimeError("empty history for an answered fixture")
    return {"history_rpc_ms": elapsed, "history_events": count}


def open_chat_workspace(app, session, name):
    made = action(app, "agent.openSessionWorkspace", session=session, key=str(uuid.uuid4()), name=name)
    workspace = next((item for item in made.get("created", []) if item.startswith("ws_")), None)
    if not workspace:
        raise RuntimeError("app returned no workspace for an answered fixture")
    return workspace


def stream_latest(socket, sessions):
    latest = []
    for session in sessions:
        page = load.rpc(socket, "_acpmux/events", {"sessionId": session, "beforeSeq": 2**53 - 1, "limit": 1},
                        timeout=15)
        if not page.get("events"):
            raise RuntimeError("a streaming fixture has no recorded history")
        latest.append(page["events"][0])
    return latest


def send_streams(binary, env, sessions, seconds):
    env = {key: env[key] for key in ("ACPMUX_HOME", "ACPMUX_SOCKET", "HOME", "PATH", "USER", "TMPDIR") if key in env}
    env["ACPMUX_LOGIN_ENV"] = "0"
    prompt = f"live: {seconds} {STREAM_CHUNKS_PER_SECOND} 0"
    for session in sessions:
        subprocess.run([binary, "send", "--no-wait", session, prompt], env=env, text=True, capture_output=True,
                       timeout=15, check=True)


def measure(side, report_path, pairs, rows, timeout, workspace_fill=0, streaming=0):
    bundle, socket, pid, info = running_side_copy(side)
    app = bm.App(str(bundle), str(socket))
    fixture = str(NEXT_SCRIPTS / "chat_open_agent.py")
    local = bm.FakeChats(app, str(bundle), fixture)
    local_socket = local.env["ACPMUX_SOCKET"]
    # Seed these before opening the target so fixture work is outside the measured windows.
    load.PEER = f"workspace-open-bench-{uuid.uuid4().hex[:8]}"
    report = {"build": info["CFBundleVersion"], "commit": source_commit(info["CMUXCommit"]),
              "bundle_commit": info["CMUXCommit"], "pairs": pairs,
              "history_rows": rows, "history_limit": HISTORY_LIMIT, "timeout_s": timeout, "samples": [],
              "remote_route": "loopback_ws_warm", "render_breakdown": None}
    with tempfile.TemporaryDirectory(prefix="wsopen-") as scratch:
        peer = load.PeerDaemon(str(bundle), scratch, fixture)
        attempted_connect = False
        try:
            peer.start()
            binary = load.bundled_acpmux(str(bundle))
            sessions = [(fixture_session(binary, local.env, rows), fixture_session(peer.binary, peer.env, rows))
                        for _ in range(pairs)]
            start = time.monotonic()
            attempted_connect = True
            connect = load.rpc(local_socket, "_acpmux/peer_add", peer.entry, timeout=90)
            connect_ms = round((time.monotonic() - start) * 1000, 2)
            wait = connect.get("wait", {})
            if wait.get("settled") is not True or (wait.get("peer") or {}).get("connected") is not True:
                raise RuntimeError("loopback peer did not acknowledge a connected link")
            background = [fixture_session(binary, local.env, 0) for _ in range(workspace_fill)]
            background_workspaces = [open_chat_workspace(app, session, f"Background benchmark chat {index}")
                                     for index, session in enumerate(background, 1)]
            begin_list = time.monotonic()
            mirrors = {origin: mirror for mirror, origin in
                       load.remote_rows(local_socket, {remote for _, remote in sessions}, seconds=30)}
            if len(mirrors) != pairs:
                raise RuntimeError(f"the daemon listed {len(mirrors)} of {pairs} peer fixtures")
            report["peer_setup"] = {"connect_rpc_ms": connect_ms, "daemon_wait_ms": wait["waitedMs"],
                                    "list_all_ms": round((time.monotonic() - begin_list) * 1000, 2)}
            samples = []
            for index, (local_id, remote_id) in enumerate(sessions, 1):
                routes = [("local", local_id), ("peer", mirrors[remote_id])]
                if index % 2 == 0:
                    routes.reverse()
                for route, session in routes:
                    name = f"Workspace open benchmark {index} {route}"
                    samples.append((index, route, session, open_chat_workspace(app, session, name)))

            topology = app.call("snapshot.get")
            shown = len(((topology.get("topology") or topology).get("workspaces")) or [])
            if shown < workspace_fill + 2 * pairs:
                raise RuntimeError(f"only {shown} workspaces appear in the app's topology")
            report["load"] = {"extra_workspaces": workspace_fill, "workspaces_seen": shown,
                              "streaming_chats": streaming, "chunks_per_second_per_chat": STREAM_CHUNKS_PER_SECOND}
            log = ["/usr/bin/log", "stream", "--process", str(pid), "--style", "ndjson",
                   "--predicate", 'subsystem == "com.cmuxterm.app.next" AND category == "chat-open"']
            with subprocess.Popen(log, stdout=subprocess.PIPE, text=True) as process:
                try:
                    events, ready = Queue(), Event()
                    Thread(target=read_log, args=(process, events, ready), daemon=True).start()
                    if not ready.wait(timeout=5):
                        raise RuntimeError("the app's chat-open log stream did not become ready")
                    live_sessions = background[:streaming]
                    if live_sessions:
                        for session, workspace in zip(live_sessions, background_workspaces):
                            opened = select_workspace(app, events, session, workspace, timeout)
                            if opened["status"] != "painted" or not load.pin_chat(app, workspace):
                                raise RuntimeError("a foregrounded streaming fixture could not be pinned")
                        before_send = stream_latest(local_socket, live_sessions)
                        stream_seconds = 2 * pairs * timeout + 60
                        stream_deadline = time.monotonic() + stream_seconds
                        send_streams(binary, local.env, live_sessions, stream_seconds)
                        settled = time.monotonic() + 12
                        while True:
                            earlier = stream_latest(local_socket, live_sessions)
                            if all(old != new for old, new in zip(before_send, earlier)):
                                break
                            if time.monotonic() >= settled:
                                raise RuntimeError("some background chats never started streaming")
                            time.sleep(0.25)

                    for index, route, session, workspace in samples:
                        sample = select_workspace(app, events, session, workspace, timeout, pid=pid)
                        report["samples"].append({"pair": index, "route": route, **sample})
                        print(f"workspace-open pair={index} route={route} {sample['status']} "
                              f"selection_ms={sample.get('selection_ms')} app_cpu_ms={sample.get('app_cpu_ms')}",
                              flush=True)

                    if live_sessions:
                        later = stream_latest(local_socket, live_sessions)
                        advancing = sum(old != new for old, new in zip(earlier, later))
                        if advancing != streaming or time.monotonic() >= stream_deadline:
                            raise RuntimeError(f"live-stream coverage failed: {advancing} of {streaming} advanced")
                        report["load"]["verified_advancing_streams"] = advancing
                finally:
                    process.terminate()
            # Probe the same histories only after all selections, so direct requests cannot warm the open samples.
            for sample in report["samples"]:
                local_id, remote_id = sessions[sample["pair"] - 1]
                session = local_id if sample["route"] == "local" else mirrors[remote_id]
                sample.update(history_probe(local_socket, session))
            with report_path.open("x") as handle:
                json.dump(report, handle, indent=2)
                handle.write("\n")
        finally:
            try:
                if attempted_connect:
                    load.rpc(local_socket, "_acpmux/peer_remove", {"name": load.PEER}, timeout=5)
            finally:
                peer.stop()


def measure_published(build, report_path, pairs, rows, timeout, workspace_fill=0, streaming=0):
    side = NEXT_SCRIPTS / "side-instance.sh"
    name = "wsopen-" + uuid.uuid4().hex[:8]
    # The copy's Unix socket must fit macOS's 104-byte limit, including in a CI job's TMPDIR.
    with tempfile.TemporaryDirectory(prefix="wsopen-nightly-", dir="/tmp") as scratch:
        root = Path(scratch).resolve()
        env = dict(os.environ, CMUX_SIDE_ROOT=str(root / "side"))
        dmg, mount = root / "nightly.dmg", root / "mounted"
        mount.mkdir()
        subprocess.run(["curl", "-fsSL", "--proto", "=https", "--retry", "3", "--max-time", "600",
                        "-o", dmg, NIGHTLY_URL.format(build=build)], check=True)
        subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, dmg], check=True)
        try:
            source, = mount.glob("*.app")
            with (source / "Contents/Info.plist").open("rb") as handle:
                version = plistlib.load(handle)["CFBundleVersion"]
            if version != build:
                raise RuntimeError(f"requested Nightly {build}, downloaded {version}")
            subprocess.run([side, "make", name, "--from", source, "--neutral-shell"], env=env, check=True)
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)
        try:
            subprocess.run([side, "launch", name, "--", "--skip-onboarding"], env=env, check=True)
            subprocess.run([side, "agents-ready", name, "--timeout", "120"], env=env, check=True)
            measure(Path(env["CMUX_SIDE_ROOT"]) / name, report_path, pairs, rows, timeout, workspace_fill, streaming)
        finally:
            command = [side, "remove", name]
            # A shutdown helper can leave a final client.log while remove clears the copy's state.
            if subprocess.run(command, env=env).returncode:
                subprocess.run(command, env=env, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="new JSON report path")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--side", type=Path, help="directory of a disposable, running Nightly side instance")
    source.add_argument("--build", help="published Nightly build number")
    parser.add_argument("--pairs", type=int, default=20)
    parser.add_argument("--rows", type=int, default=0, help="fixture size; 0 uses one answered turn with tool calls")
    parser.add_argument("--timeout", type=int, default=45, help="seconds allowed for paint per selection")
    args = parser.parse_args()
    parser.add_argument("--workspace-fill", type=int, default=0, help="additional chat workspaces")
    parser.add_argument("--streaming", type=int, default=0, help="filled chat workspaces streaming during the samples")
    if not (1 <= args.pairs <= 100 and 0 <= args.rows <= 100000 and args.rows % 2 == 0
            and 1 <= args.timeout <= 120 and 0 <= args.streaming <= min(args.workspace_fill, 16)
            and 0 <= args.workspace_fill <= 1500):
        parser.error("expected 1–100 pairs, 0–100000 even rows, 1–120 seconds, 0–1500 additional workspaces, up to 16 streams")
    if args.streaming and 2 * args.pairs * args.timeout + 60 > 3600:
        parser.error("the stream cannot cover the requested sampling window")
    if args.report.exists():
        parser.error("report path already exists")
    if args.build and not re.fullmatch(r"[0-9]+", args.build):
        parser.error("build must be the numeric Nightly build number")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    run = measure if args.side else measure_published
    run(args.side or args.build, args.report, args.pairs, args.rows, args.timeout, args.workspace_fill, args.streaming)
