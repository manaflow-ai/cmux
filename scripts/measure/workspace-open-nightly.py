#!/usr/bin/env python3
"""Select fresh local and loopback-peer workspaces in an isolated Nightly copy, optionally under chat load."""

import argparse
from collections import deque
from contextlib import nullcontext
from datetime import datetime
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import plistlib
from queue import Empty, Queue
import re
import shutil
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
import traceback
from urllib.request import Request, urlopen
import uuid

NEXT_SCRIPTS = Path(__file__).resolve().parents[1] / "cmux-next"
sys.path.insert(0, str(NEXT_SCRIPTS))
import bench_memory as bm
import bench_relaunch_reconnect as relaunch
import idle_cost_load as load

PAINT = re.compile(r"chat-open painted ms=(\d+).*\bseen=true\b")
FORCED_REVEAL = "agent pane page did not report its first paint in sight; showing it"
HANDOFF_MARKS = (" runs agent launch ", " runs in login session ", "; handing off to ")
HISTORY_LIMIT = 400
NATIVE_CPU_WINDOW_MS = 1000
NATIVE_CPU_OVERRUN_MS = 100
ROWS_PER_TURN = 300
STREAM_CHUNKS_PER_SECOND = 30
NIGHTLY_URL = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-{build}.dmg"
_ORIG_CHECK_OUTPUT = subprocess.check_output
_USE_LINUX_PROC = sys.platform.startswith("linux")
_FILE_DIGEST = getattr(hashlib, "file_digest", None)


def _ps_is_system():
    return shutil.which("ps") in ("/bin/ps", "/usr/bin/ps")


def _sha256_file(path):
    with path.open("rb") as handle:
        if _FILE_DIGEST is not None:
            return _FILE_DIGEST(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
        return digest.hexdigest()


def _proc_comm(pid):
    if _USE_LINUX_PROC and subprocess.check_output is _ORIG_CHECK_OUTPUT and _ps_is_system():
        try:
            return os.readlink(f"/proc/{pid}/exe")
        except OSError:
            pass
    return subprocess.check_output(["ps", "-ww", "-p", str(pid), "-o", "comm="], text=True, timeout=30).strip()


def running_side_copy(side, expected_source=None):
    marker = dict(line.split("=", 1) for line in (side / ".side-instance").read_text().splitlines() if "=" in line)
    bundle = Path(marker["app"]).resolve()
    pid = int((side / "pid").read_text())
    with (bundle / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    executable = bundle / "Contents/MacOS" / info["CFBundleExecutable"]
    actual = _proc_comm(pid)
    socket = Path(marker["socket"])
    family = ".side-" if expected_source else ".nightly.side-"
    embedded = info.get("CMUXCommit", "")
    if (pid <= 1 or bundle.parent != side.resolve() or family not in marker["bundle"]
            or marker.get("live") != "" or marker["bundle"] != info["CFBundleIdentifier"]
            or Path(actual).resolve() != executable or not socket.is_socket()
            or str(socket) != info["LSEnvironment"]["CMUX_NEXT_SOCKET_PATH"]
            or not re.fullmatch(r"[0-9a-f]{7,40}", embedded)
            or (expected_source and not expected_source.startswith(embedded))):
        raise RuntimeError("expected the PID, socket and exact source of an unmodified benchmark side instance")
    return bundle, socket, pid, info


def source_commit(embedded):
    resolved = subprocess.run(["git", "-C", NEXT_SCRIPTS.parent.parent, "rev-parse", "--verify", "--quiet",
                               f"{embedded}^{{commit}}"], text=True, capture_output=True)
    return resolved.stdout.strip() if resolved.returncode == 0 else embedded


def fixture_cli(command, env, source, *args, timeout=35):
    try:
        result = subprocess.run([*command, *args], env=env, text=True, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        stderr = (error.stderr or b"").decode("utf-8", "replace").strip()[-2000:]
        raise RuntimeError(f"{source}: {command[0]} {args[0]} timed out after {timeout}s. {stderr}") from None
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        raise RuntimeError(f"{source}: {command[0]} {args[0]} exited {result.returncode}. {detail[-2000:]}")
    return result.stdout


def local_fixture(chats, index, source, expected_socket=None):
    # FakeChats retries the app's other daemon sockets when Chief's daemon lacks the harness.
    try:
        session = chats.new_session(index)
    except subprocess.TimeoutExpired as error:
        stderr = (error.stderr or b"").decode("utf-8", "replace").strip()[-2000:]
        raise RuntimeError(f"{source}: local fixture {index} timed out. {stderr}") from None
    if session is None:
        raise RuntimeError(f"{source}: local fixture {index} could not start. See the acp new error above.")
    if expected_socket and chats.env["ACPMUX_SOCKET"] != expected_socket:
        raise RuntimeError(f"{source}: the app fixture daemon changed during setup")
    return session


def seed_history(command, env, source, session, rows):
    fixture_cli(command, env, source, "wait", session, "--timeout", "30")
    for offset in range(0, rows, ROWS_PER_TURN):
        prompt = f"rows: {min(rows - offset, ROWS_PER_TURN)}"
        fixture_cli(command, env, source, "send", "--wait", "--quiet", "--timeout", "30", session, prompt)


def action(app, operation, **params):
    result = app.action(operation, **params)
    if result.get("error") or result.get("code"):
        raise RuntimeError(f"{operation}: {result}")
    return result


def read_log(process, events, ready, handoffs):
    for line in process.stdout:
        if line.startswith("Filtering the log data "):
            ready.set()
            continue
        try:
            packet = json.loads(line)
        except ValueError:
            continue
        if "eventMessage" in packet:
            if packet.get("category") == "agent-pane.acpmux":
                message = packet["eventMessage"]
                if message.startswith("acpmux ") and any(mark in message for mark in HANDOFF_MARKS):
                    handoffs.append(message)
                continue
            events.put(packet)
            ready.set()


def wait_for_paint(events, session, begin, deadline):
    session_field = f"session={session}"
    last_mark = None
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            packet = events.get(timeout=remaining)
        except Empty:
            break
        message = packet["eventMessage"]
        forced_reveal = FORCED_REVEAL in message
        if not forced_reveal and session_field not in message.split():
            continue
        # Unified log timestamps use a compact UTC offset, such as +0000.
        when = datetime.strptime(packet["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
        if when < begin:
            if not forced_reveal and PAINT.search(message):
                last_mark = "session painted before selection"
            continue
        if forced_reveal:
            # Older builds emit a paint receipt when the native fallback uncovers the pane.
            # Its warning has no session ID, so conservatively reject the current selection.
            return {"status": "paint_forced_reveal", "mark": FORCED_REVEAL}
        last_mark = message.replace(session, "<fixture>")
        if receipt := PAINT.search(message):
            return {"status": "painted", "paint_epoch": when, "pane_ms": int(receipt[1]), "mark": last_mark}
    return {"status": "paint_timeout", "mark": last_mark}


def cpu_sample(pid, bundle):
    app_cpu = bm.usage(pid)
    if app_cpu is None:
        raise RuntimeError("could not read the app’s cumulative CPU time")
    renderers = {}
    for proc, _, command in bm.process_table():
        if bm.in_bundle(command, str(bundle)) is not None and "--type=renderer" in command:
            usage = bm.usage(proc)
            if usage is not None:
                renderers[proc] = usage[3]
    return app_cpu[3], renderers


def cpu_delta(before, after, started):
    app_before, renderer_before = before
    app_after, renderer_after = after
    if app_after < app_before:
        raise RuntimeError("app cumulative CPU time moved backwards")
    renderer_ns = sum(cpu - renderer_before.get(pid, 0) for pid, cpu in renderer_after.items())
    return {"app_cpu_ms": round((app_after - app_before) / 1_000_000, 3),
            "renderer_cpu_ms": round(renderer_ns / 1_000_000, 3),
            "renderer_processes_exited": len(renderer_before.keys() - renderer_after.keys()),
            "cpu_window_ms": round((time.monotonic() - started) * 1000, 3)}


def select_workspace(app, events, session, workspace, timeout, app_process=None, *, route_begin=None):
    before_cpu = cpu_sample(*app_process) if app_process else None
    started = time.monotonic()
    begin = time.time()
    action(app, "goToWorkspace", workspace=workspace, focus=True, wait=False)
    sample = wait_for_paint(events, session, begin, started + timeout)
    if sample["status"] == "painted":
        painted = sample.pop("paint_epoch")
        if app_process:
            sample.update(cpu_delta(before_cpu, cpu_sample(*app_process), started))
            sample["paint_to_cpu_sample_ms"] = round((time.time() - painted) * 1000, 2)
        sample["selection_ms"] = round((painted - begin) * 1000, 2)
        if route_begin is not None:
            sample["connect_to_paint_ms"] = round((painted - route_begin) * 1000, 2)
    return sample


def focused_workspace(app):
    snapshot = app.call("snapshot.get", timeout=10)
    topology = snapshot.get("topology") or snapshot
    focus = topology.get("focus") or {}
    workspace = focus.get("workspace")
    if not workspace:
        raise RuntimeError("the side app did not report its focused workspace")
    return workspace, focus.get("tab")


def finish_native_cpu_window(app_process, before, started):
    deadline = started + NATIVE_CPU_WINDOW_MS / 1000
    time.sleep(max(0, deadline - time.monotonic()))
    sample = cpu_delta(before, cpu_sample(*app_process), started)
    if not NATIVE_CPU_WINDOW_MS <= sample["cpu_window_ms"] <= NATIVE_CPU_WINDOW_MS + NATIVE_CPU_OVERRUN_MS:
        raise RuntimeError(f"native frame CPU sample missed the fixed window: {sample['cpu_window_ms']} ms")
    return sample


def select_native_frame(app, workspace, app_process):
    if focused_workspace(app)[0] == workspace:
        raise RuntimeError("native frame target was already the focused workspace")
    gate = app.call("perf.probes.enable", {"on": True, "ttl_s": 15}, timeout=5)
    if gate.get("enabled") is not True:
        raise RuntimeError(f"could not enable native frame recording: {str(gate)[:300]}")
    try:
        recording = app.call("perf.workspace_switch", {"action": "start"}, timeout=5)
        if recording.get("recording") is not True or recording.get("switches") != []:
            raise RuntimeError(f"native frame recording did not start empty: {str(recording)[:300]}")
        before = cpu_sample(*app_process)
        started = time.monotonic()
        action(app, "goToWorkspace", workspace=workspace, focus=True, wait=False)
        sample = finish_native_cpu_window(app_process, before, started)
        recorded = app.call("perf.workspace_switch", {"action": "stop"}, timeout=5)
    finally:
        app.call("perf.probes.enable", {"on": False}, timeout=5)
    switches = recorded.get("switches")
    if (recorded.get("recording") is not False or not isinstance(switches, list)
            or len(switches) != 1 or not isinstance(switches[0], dict)):
        raise RuntimeError(f"expected exactly one native workspace commit: {str(recorded)[:300]}")
    applied, committed, ended = (switches[0].get(key) for key in ("apply_ms", "commit_ms", "commit_end_ms"))
    if not all(type(ms) in (float, int) and math.isfinite(ms) for ms in (applied, committed, ended)):
        raise RuntimeError(f"native frame recording returned invalid timings: {str(switches)[:300]}")
    if not 0 <= applied <= committed <= ended or focused_workspace(app)[0] != workspace:
        raise RuntimeError(f"native frame recording did not establish the target: {str(switches)[:300]}")
    return {"status": "native_frame", "native_apply_ms": applied, "native_commit_ms": committed,
            "native_commit_end_ms": ended, **sample}


def prime_stream_workspace(app, events, session, workspace, index, timeout):
    # The workspace may restore its terminal as the active tab. Focus the actual chat before pinning it.
    tab = bm.chat_tab_of(app, workspace)
    if not tab:
        raise RuntimeError(f"streaming fixture {index} has no chat tab in its workspace")
    started, begin = time.monotonic(), time.time()
    action(app, "goToWorkspace", workspace=workspace, focus=True, wait=False)
    focused = app.call("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": tab},
                                     "focus": True}, timeout=30)
    if focused.get("error") or focused.get("code"):
        raise RuntimeError(f"could not focus streaming fixture {index}: {str(focused)[:300]}")
    if events is None:
        deadline = started + timeout
        while focused_workspace(app) != (workspace, tab):
            if time.monotonic() >= deadline:
                raise RuntimeError(f"streaming fixture {index} did not focus its chat tab")
            time.sleep(0.05)
    else:
        opened = wait_for_paint(events, session, begin, started + timeout)
        if opened["status"] != "painted":
            raise RuntimeError(f"streaming fixture {index} had no visible chat paint: {opened.get('mark')}")
    if not load.pin_chat(app, workspace):
        raise RuntimeError(f"could not pin streaming fixture {index}")
    print(f"workspace-open primed streaming fixture {index}", flush=True)
    return tab


def streaming_control(pid, bundle, window_ms):
    before = cpu_sample(pid, bundle)
    started = time.monotonic()
    time.sleep(window_ms / 1000)
    return cpu_delta(before, cpu_sample(pid, bundle), started)


def app_daemon_socket(app):
    path = app.call("agent.acpmux", timeout=10).get("socket_path")
    if not isinstance(path, str) or not path:
        raise RuntimeError("the benchmark app did not report its chat daemon socket")
    return os.path.realpath(path)


def chat_daemon_identity(socket):
    status = load.rpc(socket, "_acpmux/status", {}, timeout=15)
    pid, started_at = status.get("pid"), status.get("startedAt")
    if not isinstance(pid, int) or pid <= 1 or not started_at:
        raise RuntimeError("the app’s chat daemon did not report its PID and start time")
    return pid, started_at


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
        raise RuntimeError(f"app returned no workspace for {name}: {str(made)[:300]}")
    return workspace


def fill_registry(app, count, source):
    """Seed inactive workspaces without starting a shell or an agent in each one."""
    existing = bm.workspace_ids(app)
    command = [app.cli_path, "--app-socket", app.socket]
    env = {key: value for key, value in os.environ.items() if not key.startswith("CMUX_")}
    for index in range(1, count + 1):
        fixture_cli(command, env, source, "workspace", "create", "--empty", "--name", f"Registry workspace {index}")
    deadline = time.monotonic() + 45
    while len(current := bm.workspace_ids(app) - existing) < count:
        if time.monotonic() >= deadline:
            raise RuntimeError(f"the app published only {len(current)} of {count} inactive workspaces")
        time.sleep(0.25)
    print(f"workspace-open seeded {count} inactive workspaces", flush=True)


def connect_peer(socket, entry):
    started = time.monotonic()
    reply = load.rpc(socket, "_acpmux/peer_add", entry, timeout=90)
    elapsed = round((time.monotonic() - started) * 1000, 2)
    wait = reply.get("wait", {})
    if wait.get("settled") is not True or (wait.get("peer") or {}).get("connected") is not True:
        raise RuntimeError("loopback peer did not acknowledge a connected link")
    return {"connect_rpc_ms": elapsed, "daemon_wait_ms": wait["waitedMs"]}


def discover_peer_sessions(socket, sessions, peer_name):
    started = time.monotonic()
    mirrors = {origin: mirror for mirror, origin in
               load.remote_rows(socket, sessions, seconds=30, peer_name=peer_name)}
    elapsed = round((time.monotonic() - started) * 1000, 2)
    if mirrors.keys() != sessions:
        raise RuntimeError(f"the daemon listed {len(mirrors)} of {len(sessions)} peer fixtures")
    return mirrors, elapsed


def cold_peer_sample(app, events, socket, entry, session, name, timeout, app_process):
    # Give each sample a new peer name so a previous connection or mirror cannot satisfy this one.
    entry = dict(entry, name=f"{entry['name']}-{uuid.uuid4().hex[:8]}")
    began = time.time()
    try:
        timings = connect_peer(socket, entry)
        mirrors, timings["list_all_ms"] = discover_peer_sessions(socket, {session}, entry["name"])
        session = mirrors[session]
        started = time.monotonic()
        workspace = open_chat_workspace(app, session, name)
        timings["workspace_create_ms"] = round((time.monotonic() - started) * 1000, 2)
        sample = select_workspace(app, events, session, workspace, timeout, app_process=app_process, route_begin=began)
        # Read history only after selecting this fixture, while its peer remains connected.
        return {**sample, **timings, **history_probe(socket, session)}
    finally:
        load.rpc(socket, "_acpmux/peer_remove", {"name": entry["name"]}, timeout=5)


def stream_latest(socket, sessions):
    latest = []
    for session in sessions:
        page = load.rpc(socket, "_acpmux/events", {"sessionId": session, "beforeSeq": 2**53 - 1, "limit": 1},
                        timeout=15)
        if not page.get("events"):
            raise RuntimeError("a streaming fixture has no recorded history")
        latest.append(page["events"][0])
    return latest


def send_streams(command, env, source, sessions, seconds):
    prompt = f"live: {seconds} {STREAM_CHUNKS_PER_SECOND} 0"
    for session in sessions:
        fixture_cli(command, env, source, "send", "--no-wait", session, prompt, timeout=15)


def measure(side, report_path, pairs, rows, timeout, workspace_fill=0, streaming=0, *,
            expected_source=None, artifact_digest=None, relaunch_app=None, cold_peer=False, registry_fill=0,
            native_frame=False):
    bundle, socket, pid, info = running_side_copy(side, expected_source)
    app = bm.App(str(bundle), str(socket))
    fixture = str(NEXT_SCRIPTS / "chat_open_agent.py")
    local = bm.FakeChats(app, str(bundle), fixture)
    # Seed these before opening the target so fixture work is outside the measured windows.
    load.PEER = f"workspace-open-bench-{uuid.uuid4().hex[:8]}"
    report = {"build": info["CFBundleVersion"], "commit": source_commit(info["CMUXCommit"]),
              "bundle_commit": info["CMUXCommit"], "pairs": pairs,
              "history_rows": rows, "history_limit": HISTORY_LIMIT, "timeout_s": timeout, "samples": [],
              "remote_route": "loopback_ws_cold" if cold_peer else "loopback_ws_warm", "render_breakdown": None,
              "target_fixture": {"chat_panes": 1, "seeded_history_rows": rows}}
    if artifact_digest:
        report.update(commit=expected_source, artifact_sha256=artifact_digest)
    if native_frame:
        report.update(measurement="workspace_native_core_animation_commit",
                      cpu_window_target_ms=NATIVE_CPU_WINDOW_MS)
    source = report["commit"]
    binary = load.bundled_acpmux(str(bundle))
    local_command = [app.cli_path, "acp"]
    report["acpmux_version"] = fixture_cli([binary], local.env, source, "--version", timeout=15).strip()
    print(f"workspace-open source={source} build={report['build']} {report['acpmux_version']}", flush=True)
    with tempfile.TemporaryDirectory(prefix="wsopen-") as scratch:
        peer = load.PeerDaemon(str(bundle), scratch, fixture)
        attempted_connect = False
        try:
            peer.start()
            sessions = []
            local_socket = None
            peer_command = [peer.binary]
            for index in range(1, pairs + 1):
                local_session = local_fixture(local, index, source, local_socket)
                local_socket = local.env["ACPMUX_SOCKET"]
                if not native_frame:
                    seed_history(local_command, local.env, source, local_session, rows)
                made = fixture_cli(peer_command, peer.env, source, "new", "--json", "-d", "-m",
                                   bm.FAKE_AGENT_ID, "turn: 1")
                remote_session = json.loads(made)["sessionId"]
                if not native_frame:
                    seed_history(peer_command, peer.env, source, remote_session, rows)
                sessions.append((local_session, remote_session))
            if not cold_peer:
                attempted_connect = True
                report["peer_setup"] = connect_peer(local_socket, peer.entry)
            # Use the selected daemon for the rest of the run. A second socket could not own this peer link.
            background = []
            for index in range(pairs + 1, pairs + workspace_fill + 1):
                session = local_fixture(local, index, source, local_socket)
                seed_history(local_command, local.env, source, session, 0)
                background.append(session)
            background_workspaces = [open_chat_workspace(app, session, f"Background benchmark chat {index}")
                                     for index, session in enumerate(background, 1)]
            if native_frame:
                # Test the shipped recording on a background workspace before bulk seeding.
                if app_daemon_socket(app) != os.path.realpath(local_socket):
                    raise RuntimeError("the side app is attached to a different daemon than the stream fixtures")
                daemon_before = chat_daemon_identity(local_socket)
                focused, _ = focused_workspace(app)
                probe = next(workspace for workspace in background_workspaces if workspace != focused)
                select_native_frame(app, probe, (pid, bundle))
                print("workspace-open native-frame preflight recorded one target workspace commit", flush=True)
                for local_session, remote_session in sessions:
                    seed_history(local_command, local.env, source, local_session, rows)
                    seed_history(peer_command, peer.env, source, remote_session, rows)
            if not cold_peer:
                mirrors, list_ms = discover_peer_sessions(local_socket, {remote for _, remote in sessions},
                                                          peer.entry["name"])
                report["peer_setup"]["list_all_ms"] = list_ms
            samples = []
            for index, (local_id, remote_id) in enumerate(sessions, 1):
                routes = [("local", local_id), ("peer", remote_id if cold_peer else mirrors[remote_id])]
                # End on a measured local selection when relaunch will reuse the active workspace.
                if index % 2 == 0 or (relaunch_app and index == pairs):
                    routes.reverse()
                for route, session in routes:
                    name = f"Workspace open benchmark {index} {route}"
                    # A cold sample opens its target just before selection on both routes.
                    precreate = workspace_fill and not cold_peer
                    workspace = open_chat_workspace(app, session, name) if precreate else None
                    samples.append((index, route, session, name, workspace))

            if registry_fill:
                fill_registry(app, registry_fill, source)
            topology = app.call("snapshot.get")
            shown = len(((topology.get("topology") or topology).get("workspaces")) or [])
            target_workspaces = 2 * pairs if workspace_fill and not cold_peer else 0
            expected_workspaces = registry_fill + workspace_fill + target_workspaces
            if shown < expected_workspaces:
                raise RuntimeError(f"only {shown} of at least {expected_workspaces} workspaces appear in the app's topology")
            report["load"] = {"extra_workspaces": workspace_fill, "workspaces_seen": shown,
                              "streaming_chats": streaming, "chunks_per_second_per_chat": STREAM_CHUNKS_PER_SECOND}
            if registry_fill or native_frame:
                report["load"]["inactive_registry_workspaces"] = registry_fill
            if native_frame:
                report["load"].update(background_chat_workspaces=workspace_fill, target_workspaces=target_workspaces,
                                      other_topology_workspaces=shown - expected_workspaces)
            executable = bundle / "Contents/MacOS" / info["CFBundleExecutable"]
            handoffs = deque(maxlen=12)
            handoff_filter = ""
            if relaunch_app:
                messages = " OR ".join(f"eventMessage CONTAINS {json.dumps(mark)}" for mark in HANDOFF_MARKS)
                handoff_filter = f' OR (category == "agent-pane.acpmux" AND ({messages}))'
            predicate = ('subsystem == "com.cmuxterm.app.next" AND '
                         '(category == "chat-open" OR (category == "agent-pane.webview" AND '
                         f'eventMessage CONTAINS {json.dumps(FORCED_REVEAL)}){handoff_filter}) AND '
                         f"processImagePath == {json.dumps(str(executable))}")
            log = ["/usr/bin/log", "stream", "--style", "ndjson", "--predicate", predicate]
            if relaunch_app:
                log += ["--level", "info"]
            with (nullcontext() if native_frame else subprocess.Popen(log, stdout=subprocess.PIPE, text=True)) as process:
                try:
                    events = None
                    if process is not None:
                        events, ready = Queue(), Event()
                        Thread(target=read_log, args=(process, events, ready, handoffs), daemon=True).start()
                        if not ready.wait(timeout=5):
                            raise RuntimeError("the app's chat-open log stream did not become ready")
                    live_sessions = background[:streaming]
                    if live_sessions:
                        tabs = [prime_stream_workspace(app, events, session, workspace, index, timeout)
                                for index, (session, workspace) in enumerate(zip(live_sessions, background_workspaces), 1)]
                        if native_frame:
                            for tab in tabs:
                                page = app.call("agent.chat.perf", {"tab": tab, "seconds": 1}, timeout=15)
                                if page.get("tab") != tab or page.get("error") or page.get("code"):
                                    raise RuntimeError(f"streaming pinned tab did not answer from its live page: {tab}")
                            report["load"]["verified_resident_stream_pages"] = len(tabs)
                        before_send = stream_latest(local_socket, live_sessions)
                        stream_seconds = 4 * pairs * timeout + (150 if relaunch_app else 60)
                        stream_deadline = time.monotonic() + stream_seconds
                        send_streams(local_command, local.env, source, live_sessions, stream_seconds)
                        settled = time.monotonic() + 12
                        while True:
                            earlier = stream_latest(local_socket, live_sessions)
                            if all(old != new for old, new in zip(before_send, earlier)):
                                break
                            if time.monotonic() >= settled:
                                raise RuntimeError("some background chats never started streaming")
                            time.sleep(0.25)
                        # Observe a second advance before timing, beyond the first submitted turn.
                        first_update = earlier
                        while True:
                            earlier = stream_latest(local_socket, live_sessions)
                            if all(old != new for old, new in zip(first_update, earlier)):
                                break
                            if time.monotonic() >= settled:
                                raise RuntimeError("some live fixtures stopped after their first update")
                            time.sleep(0.25)
                    if native_frame:
                        # Sample steady streams before selecting either target and triggering its rendering.
                        app_process = (pid, bundle)
                        before = cpu_sample(*app_process)
                        report["streaming_only_cpu"] = finish_native_cpu_window(app_process, before, time.monotonic())

                    for index, route, session, name, workspace in samples:
                        if native_frame:
                            sample = select_native_frame(app, workspace, (pid, bundle))
                        elif cold_peer and route == "peer":
                            sample = cold_peer_sample(app, events, local_socket, peer.entry, session, name,
                                                      timeout, (pid, bundle))
                        else:
                            workspace = workspace or open_chat_workspace(app, session, name)
                            sample = select_workspace(app, events, session, workspace, timeout, app_process=(pid, bundle))
                        if live_sessions and sample["status"] == "painted":
                            sample["streaming_only_cpu"] = streaming_control(pid, bundle, sample["cpu_window_ms"])
                        report["samples"].append({"pair": index, "route": route, **sample})
                        if native_frame:
                            print(f"workspace-open pair={index} route={route} {sample['status']} "
                                  f"native_commit_ms={sample['native_commit_ms']} app_cpu_ms={sample['app_cpu_ms']}",
                                  flush=True)
                        else:
                            print(f"workspace-open pair={index} route={route} {sample['status']} "
                                  f"selection_ms={sample.get('selection_ms')} app_cpu_ms={sample.get('app_cpu_ms')} "
                                  f"last_mark={sample.get('mark')}", flush=True)

                    if relaunch_app:
                        if sample["status"] != "painted":
                            report["relaunch"] = {"status": "target_not_painted"}
                        else:
                            handoffs.clear()
                            try:
                                report["relaunch"] = measure_relaunch(side, bundle, socket, pid, session, events,
                                                                    relaunch_app, local_socket, live_sessions, expected_source)
                            except (OSError, RuntimeError) as error:
                                diagnostics = list(handoffs.copy())
                                report["relaunch"] = {"status": "invalid", "reason": str(error),
                                                      "daemon_handoff_log": diagnostics}
                                print(f"workspace-open relaunch invalid: {error}", flush=True)
                                for message in diagnostics:
                                    print(f"workspace-open relaunch daemon: {message}", flush=True)
                    if live_sessions:
                        later = stream_latest(local_socket, live_sessions)
                        advancing = sum(old != new for old, new in zip(earlier, later))
                        if advancing != streaming or time.monotonic() >= stream_deadline:
                            raise RuntimeError(f"live-stream coverage failed: {advancing} of {streaming} advanced")
                        report["load"]["verified_advancing_streams"] = advancing
                    if native_frame and (app_daemon_socket(app) != os.path.realpath(local_socket)
                                         or chat_daemon_identity(local_socket) != daemon_before):
                        raise RuntimeError("the app or stream fixtures changed daemons during measurement")
                finally:
                    if process is not None:
                        process.terminate()
            # Probe the same histories only after all selections, so direct requests cannot warm the open samples.
            for sample in report["samples"]:
                if cold_peer and sample["route"] == "peer":
                    continue  # cold peer history was read before closing its connection
                local_id, remote_id = sessions[sample["pair"] - 1]
                session = local_id if sample["route"] == "local" else mirrors[remote_id]
                sample.update(history_probe(local_socket, session))
            with report_path.open("x") as handle:
                json.dump(report, handle, indent=2)
                handle.write("\n")
            if streaming and not native_frame and (any(item["status"] != "painted" for item in report["samples"])
                              or (relaunch_app and report["relaunch"]["status"] != "painted")):
                raise RuntimeError("some streaming benchmark samples had no session-matched transcript paint")
        finally:
            try:
                if attempted_connect:
                    load.rpc(local_socket, "_acpmux/peer_remove", {"name": load.PEER}, timeout=5)
            finally:
                peer.stop()


def measure_relaunch(side, bundle, socket, pid, session, events, launch, daemon_socket, live_sessions, source):
    # Restore the last selected target’s transcript while its daemon and other chats keep running.
    app = bm.App(str(bundle), str(socket))
    daemon_socket = os.path.realpath(daemon_socket)
    if app_daemon_socket(app) != daemon_socket:
        raise RuntimeError("the app is not attached to the daemon carrying the benchmark streams")
    before = chat_daemon_identity(daemon_socket)
    stream_before = stream_latest(daemon_socket, live_sessions)
    relaunch.quit_app(str(socket), str(bundle))
    after_quit = chat_daemon_identity(daemon_socket)
    problem = relaunch.kept_daemon("warm", [after_quit[0]], bm.dev_reapers(str(bundle)))
    if problem or before != after_quit:
        raise RuntimeError(problem or f"the chat daemon PID or start time changed on quit: {before} -> {after_quit}")
    started, begin = time.monotonic(), time.time()
    with launch() as launcher:
        try:
            sample = wait_for_paint(events, session, begin, started + 90)
            if sample["status"] == "painted":
                restarted = [proc for proc, _, command in bm.process_table()
                             if proc != pid and bm.is_app_process(command, str(bundle))]
                if len(restarted) != 1:
                    raise RuntimeError("could not identify the restarted benchmark app process")
                new_pid, = restarted
                sample.update(cpu_delta((0, {}), cpu_sample(new_pid, bundle), started))
                painted = sample.pop("paint_epoch")
                sample["paint_to_cpu_sample_ms"] = round((time.time() - painted) * 1000, 2)
                sample["relaunch_to_paint_ms"] = round((painted - begin) * 1000, 2)
                # There is no prior renderer sample while the app is quit.
                sample["renderer_processes_exited"] = None
            if launcher.wait(timeout=120):
                raise RuntimeError("could not relaunch the side instance")
            _, _, pid_on_disk, _ = running_side_copy(side, source)
            if pid_on_disk == pid or (sample["status"] == "painted" and pid_on_disk != new_pid):
                raise RuntimeError("relaunch updated the wrong side instance")
        finally:
            if launcher.poll() is None:
                launcher.terminate()
    if app_daemon_socket(app) != daemon_socket:
        raise RuntimeError("the restarted app attached to a different chat socket")
    after_launch = chat_daemon_identity(daemon_socket)
    if after_launch != before:
        raise RuntimeError(f"the chat daemon PID or start time changed on reconnect: {before} -> {after_launch}")
    stream_after = stream_latest(daemon_socket, live_sessions)
    advanced = sum(old != new for old, new in zip(stream_before, stream_after))
    if advanced != len(live_sessions):
        raise RuntimeError(f"only {advanced} of {len(live_sessions)} streams advanced across reconnect")
    timings = bm.App(str(bundle), str(socket)).call("debug.timings") or {}
    marks = timings.get("launch_ms_since_process_start") or {}
    snapshot_start, snapshot_end = marks.get("daemon.snapshot_start"), marks.get("daemon.snapshot_end")
    if isinstance(snapshot_start, (int, float)) and isinstance(snapshot_end, (int, float)) and snapshot_end >= snapshot_start:
        sample["daemon_snapshot_ms"] = round(snapshot_end - snapshot_start, 2)
        sample["daemon_snapshot_start_ms_since_process_start"] = snapshot_start
    zero = timings.get("process_start_epoch_ms")
    if sample["status"] == "painted" and isinstance(zero, (int, float)):
        sample["process_start_to_paint_ms"] = round(painted * 1000 - zero, 2)
    sample.update(target_route="local", daemon_pids=[before[0]], daemon_started_at=before[1],
                  verified_advancing_streams=advanced)
    return sample


def download_build(digest, destination):
    controller = os.environ.get("CMUX_CI_CONTROLLER", "").rstrip("/")
    if not controller:
        raise RuntimeError("--artifact requires the managed worker’s CMUX_CI_CONTROLLER")
    headers = {"User-Agent": "cmux-fleet-recipe"}
    lookup = Request(f"{controller}/v1/artifacts/sha256:{digest}/url", headers=headers)
    with urlopen(lookup, timeout=30) as response:
        url = json.load(response)["url"]
    if not url.startswith(("https://", "http://")):
        raise RuntimeError("the managed build store returned no download URL")
    with urlopen(Request(url, headers=headers), timeout=600) as response, destination.open("xb") as out:
        shutil.copyfileobj(response, out)


def preserve_failure_artifacts(side, name, root, report_path):
    destination = Path(f"{report_path}.failure")
    destination.mkdir(parents=True, exist_ok=True)
    details = subprocess.run([side, "logs", name], env={**os.environ, "CMUX_SIDE_ROOT": str(root / "side")},
                             text=True, capture_output=True, check=False)
    (destination / "side-instance-logs.txt").write_text(
        details.stdout + ("\n" + details.stderr if details.stderr else ""))
    (destination / "exception.txt").write_text(traceback.format_exc())
    side_root = root / "side" / name
    for filename in ("app.stdout.log", "app.stderr.log", "app-health.json", ".side-instance", "pid"):
        source = side_root / filename
        if source.is_file():
            shutil.copy2(source, destination / filename)
    print(f"workspace-open failure artifacts: {destination}", flush=True)


def detach_mount(mount: Path, attempts: int = 5, base_delay: float = 0.5, runner=subprocess.run, sleeper=time.sleep) -> bool:
    """Detach a mounted DMG with backoff and a final -force fallback.

    macOS Spotlight/MDS or fseventsd can transiently hold a freshly mounted DMG
    busy right after ``ditto`` finishes, causing ``hdiutil detach`` to exit 16
    (Resource busy) even though our process has already closed every handle.
    """
    last_rc = 0
    for idx in range(attempts):
        cmd = ["hdiutil", "detach", str(mount)]
        if idx == attempts - 1:
            cmd = ["hdiutil", "detach", "-force", str(mount)]
        try:
            proc = runner(cmd, capture_output=True, timeout=30)
            last_rc = proc.returncode
        except (OSError, subprocess.TimeoutExpired):
            last_rc = 1
        if last_rc == 0:
            return True
        if idx + 1 < attempts:
            sleeper(base_delay * (2 ** idx))
    return False


def measure_copy(args):
    side = NEXT_SCRIPTS / "side-instance.sh"
    name = "wsopen-" + uuid.uuid4().hex[:8]
    # The copy's Unix socket must fit macOS's 104-byte limit, including in a CI job's TMPDIR.
    with tempfile.TemporaryDirectory(prefix="wsopen-nightly-", dir="/tmp") as scratch:
        root = Path(scratch).resolve()
        env = dict(os.environ, CMUX_SIDE_ROOT=str(root / "side"))
        if args.build:
            dmg, mount = root / "nightly.dmg", root / "mounted"
            mount.mkdir()
            _fetch_dmg = lambda u, target: subprocess.run(
                ["curl", "-fsSL", "--proto", "=https", "--retry", "3", "--max-time", "600", "-o", target, u],
                check=True,
            )
            _cache_helper = Path(__file__).resolve().parent / "nightly_dmg_cache.py"
            if _cache_helper.is_file():
                _spec = importlib.util.spec_from_file_location("nightly_dmg_cache", _cache_helper)
                _mod = importlib.util.module_from_spec(_spec)
                _spec.loader.exec_module(_mod)
                _mod.download_cached_dmg(NIGHTLY_URL.format(build=args.build), dmg, fetch=_fetch_dmg,
                                         log_prefix="workspace-open-nightly")
            else:
                _fetch_dmg(NIGHTLY_URL.format(build=args.build), dmg)
            subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, dmg], check=True)
            try:
                source, = mount.glob("*.app")
                with (source / "Contents/Info.plist").open("rb") as handle:
                    version = plistlib.load(handle)["CFBundleVersion"]
                if version != args.build:
                    raise RuntimeError(f"requested Nightly {args.build}, downloaded {version}")
                subprocess.run([side, "make", name, "--from", source, "--neutral-shell"], env=env, check=True)
            finally:
                if not detach_mount(mount):
                    raise RuntimeError(f"hdiutil detach failed for {mount}")
        else:
            archive = args.app_zip
            if args.artifact:
                archive = root / "managed.zip"
                download_build(args.sha256, archive)
            if _sha256_file(archive) != args.sha256:
                raise RuntimeError("the app zip does not match the requested SHA-256")
            unpacked = root / "artifact"
            subprocess.run(["ditto", "-x", "-k", archive, unpacked], check=True)
            source, = unpacked.glob("*.app")
            with (source / "Contents/Info.plist").open("rb") as handle:
                commit = plistlib.load(handle).get("CMUXCommit", "")
            if not re.fullmatch(r"[0-9a-f]{7,40}", commit) or not args.source.startswith(commit):
                raise RuntimeError("the app zip does not carry the requested source commit")
            subprocess.run([side, "make", name, "--from", source, "--neutral-shell"], env=env, check=True)

        launch_env = ["--env", "CMUX_DEV_KEEP_HELPERS=1"]
        if args.relaunch:
            launch_env += ["--env", f"ACPMUX_HOME={root / 'acpmux'}"]

        def launch():
            return subprocess.Popen([side, "launch", name, *launch_env, "--", "--skip-onboarding"], env=env)

        try:
            with launch() as launcher:
                if launcher.wait(timeout=120):
                    raise RuntimeError("could not launch the side instance")
            # The side CLI is ready. measure() starts and verifies its own chat harness.
            measure(Path(env["CMUX_SIDE_ROOT"]) / name, args.report, args.pairs, args.rows, args.timeout,
                    args.workspace_fill, args.streaming, expected_source=args.source, artifact_digest=args.sha256,
                    relaunch_app=launch if args.relaunch else None, cold_peer=args.cold_peer,
                    registry_fill=args.registry_fill, native_frame=args.native_frame)
        finally:
            if sys.exc_info()[0] is not None:
                preserve_failure_artifacts(side, name, root, args.report)
            command = [side, "remove", name]
            # A shutdown helper can leave a final client.log while remove clears the copy's state.
            if subprocess.run(command, env=env).returncode:
                subprocess.run(command, env=env, check=True)


def run_measurement(args):
    try:
        if args.side:
            measure(args.side, args.report, args.pairs, args.rows, args.timeout, args.workspace_fill, args.streaming,
                    cold_peer=args.cold_peer, registry_fill=args.registry_fill, native_frame=args.native_frame)
        else:
            measure_copy(args)
    except Exception as error:
        if not args.report.exists():
            with args.report.open("x") as handle:
                json.dump({
                    "status": "failed",
                    "requested_build": args.build,
                    "expected_source": args.source,
                    "artifact_sha256": args.sha256,
                    "error": {"type": type(error).__name__, "message": str(error), "traceback": traceback.format_exc()},
                }, handle, indent=2)
                handle.write("\n")
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="new JSON report path")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--side", type=Path, help="directory of a disposable, running Nightly side instance")
    source.add_argument("--build", help="published Nightly build number")
    source.add_argument("--app-zip", type=Path, help="exact managed build zip already materialized on the worker")
    source.add_argument("--artifact", help="managed build artifact digest in sha256:HEX form")
    parser.add_argument("--sha256", help="expected SHA-256 of --app-zip")
    parser.add_argument("--source", help="exact source commit expected in --app-zip")
    parser.add_argument("--native-frame", action="store_true", help="measure native workspace commit and fixed-window CPU")
    parser.add_argument("--relaunch", action="store_true", help="also measure relaunch into the same live daemon")
    parser.add_argument("--cold-peer", action="store_true", help="connect a fresh loopback peer link for every selection")
    parser.add_argument("--pairs", type=int, default=20)
    parser.add_argument("--rows", type=int, default=0, help="fixture size; 0 uses one answered turn with tool calls")
    parser.add_argument("--timeout", type=int, default=45, help="seconds allowed for paint per selection")
    parser.add_argument("--workspace-fill", type=int, default=0, help="additional chat workspaces")
    parser.add_argument("--registry-fill", type=int, default=0, help="additional inactive workspaces without chats")
    parser.add_argument("--streaming", type=int, default=0, help="filled chat workspaces streaming during the samples")
    args = parser.parse_args()
    if not (1 <= args.pairs <= 100 and 0 <= args.rows <= 100000 and args.rows % 2 == 0
            and 1 <= args.timeout <= 120 and 0 <= args.registry_fill
            and 0 <= args.streaming <= min(args.workspace_fill, 16)
            and 0 <= args.workspace_fill and args.workspace_fill + args.registry_fill <= 1500):
        parser.error("expected 1–100 pairs, 0–100000 even rows, 1–120 seconds, 0–1500 additional workspaces, up to 16 streams")
    if args.native_frame and (args.relaunch or args.cold_peer or not args.streaming or args.workspace_fill < 2):
        parser.error("--native-frame requires warm target workspaces, at least two background workspaces and live streams")
    if args.relaunch and (args.side or not args.streaming):
        parser.error("--relaunch requires a disposable app bundle and at least one verified live stream")
    if args.streaming and 4 * args.pairs * args.timeout + (150 if args.relaunch else 60) > 3600:
        parser.error("the stream cannot cover the requested sampling window")
    if args.report.exists():
        parser.error("report path already exists")
    if args.build and not re.fullmatch(r"[0-9]+", args.build):
        parser.error("build must be the numeric Nightly build number")
    if args.artifact:
        if args.sha256 or not re.fullmatch(r"sha256:[0-9a-f]{64}", args.artifact):
            parser.error("--artifact takes its SHA-256 in sha256:HEX form")
        args.sha256 = args.artifact.removeprefix("sha256:")
    if args.app_zip or args.artifact:
        if not re.fullmatch(r"[0-9a-f]{64}", args.sha256 or "") or not re.fullmatch(r"[0-9a-f]{40}", args.source or ""):
            parser.error("a managed build needs the expected SHA-256 and full --source commit")
    elif args.sha256 or args.source:
        parser.error("--sha256 and --source apply to a managed build")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    run_measurement(args)
