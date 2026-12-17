#!/usr/bin/env python3
"""chats-felt-nightly --fleet: the felt numbers of the installed cmux NEXT NIGHTLY at 1k, 100k and 1M rows, on a fleet Mac.

Leo, 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh". The default chats-felt-nightly.sh reads only a
NIGHTLY someone already runs, so on a fleet Mac (nothing running) it reads nothing (step 43eb3e428169, 2026-11-30:
every socket call refused). This mode makes its own:

  1. one scratch release acpmux daemon (the NIGHTLY's own bundled acpmux) on a scratch ACPMUX_HOME, with a stand-in
     agent (this file's --agent mode, cmux-tui/crates/acpmux/tests/fake_agent.py plus a "bulk: START COUNT" prompt
     that streams COUNT chat rows: a completed tool call and a prose line each, two rows per item);
  2. one chat per --sizes (default 1000,100000,1000000 rows), filled in prompts of 10,000 rows;
  3. a copy of the installed NIGHTLY launched from a fresh home (scripts/ci/fresh_home_launch_smoke.py: its private
     root, release control socket, updater off), its ACPMUX_HOME/ACPMUX_SOCKET pointed at that daemon;
  4. per chat: agent.openSessionTab {session, focus: true}, a settle, then perf.probes.enable and, under
     --drive-scroll, perf.frames start + perf.drive.scroll {px_per_s: -3000 then +3000, seconds: S/2 each way} +
     perf.frames stop: the frame intervals of a real scroll of that chat; without it, S seconds of idle pacing;
  5. per size: p50/p95/p99/max interval, missed frames (over 1.5 refresh periods), intervals over 8.33 ms, and the
     ratio of each to the 1k chat's (the goal's "<= 1.2x a 1k-row chat");
  6. per chat, after the frames: key-to-glyph. perf.drive.keys {focus: true} gives the chat's composer the keyboard
     and types KEYS letters (then as many Deletes) at --key-interval-ms, while agent.chat.perf captures the page over
     the drive: its typing.to_paint (keydown to after the frame that drew the glyph) is the reading, its p99 judged
     against 50 ms and the 1k chat's (key_to_glyph_p99<50ms). No key delivered, or no key the page timed, is
     unreadable, never a pass. --keys=0 skips it.
  7. per chat, after the keys: jump-to-bottom. perf.drive.jump {focus: true, blur: true} gives the chat's page the
     keyboard outside its composer (Escape: the stand-in chats run no turn) and JUMPS times scrolls --jump-away-px toward
     older rows, rests, and presses End, one jump per --jump-interval-ms, while agent.chat.perf captures the page: its
     jump.to_visible (End's keydown to after the first painted frame that shows the chat's latest message, perf.ts
     timeJump) is the reading. report.json's `jump_to_bottom` has per size its p50, p95 and samples and ratio_to_1k (p95
     over the 1k chat's); the bound is p95 <= 100 ms and ratio <= 1.2 (jump_to_bottom<100ms). No End delivered, or no
     jump the page saw show the latest message, is unreadable, never a pass. --jumps=0 skips it.

The 120 Hz bounds are judged against the display: on a panel that is not 120 Hz (fleet Macs' virtual screens are
60 Hz) a frame bound is `met: false, why: "unmet: <hz> Hz panel"`, never a pass. A virtual display that
chats-felt-nightly.sh --vdisplay=HZ made (passed here as --vdisplay-line=, its `ready ID MS` line) counts as the
panel: system_profiler never lists it, so without this a measured 8.33 ms read still printed "unmet: 120 Hz panel".

Exits 5 when the run read no frame interval for some size (or none ran): the report is still written, with why.

Refuses (exit 4) off a fleet Mac: it needs CMUX_CI_STEP_KEY (a cmux-ci step) and a host that is not one of Leo's
(cosmic-gray, air-blue, cmux16). It stops and deletes only what it started: the daemon by its process group, the app
copy through the smoke harness (its own PIDs under its private root), the scratch dirs.

  chats-felt-fleet.py REPORT [--seconds=N] [--drive-scroll] [--sizes=1000,100000,1000000] [--keys=60] [--key-interval-ms=120]
                       [--jumps=20] [--jump-interval-ms=1500] [--jump-away-px=4000]
"""

import importlib.util
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FAKE_AGENT = os.path.join(ROOT, "cmux-tui/crates/acpmux/tests/fake_agent.py")
LEOS_MACS = ("cosmic-gray", "air-blue", "cmux16")
BATCH = 10_000
HARNESS = "felt-fleet"
ROWS_PER_ITEM = 2
FRAME_120 = 1000 / 120
KEY_TO_GLYPH_MS = 50
JUMP_MS = 100
MAX_STREAM_SECONDS = 300
STREAM_INTERVAL = 0.1


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def log(*parts):
    print("chats-felt-fleet:", *parts, file=sys.stderr, flush=True)


# ------------------------------------------------------------------ the stand-in agent (--agent)


def run_agent():
    fake = load("fake_agent", FAKE_AGENT)
    inner = fake.handle_prompt

    def handle_prompt(rid, params):
        text = fake.prompt_text(params)
        stream = re.fullmatch(r"\s*stream:\s*(\d{1,3})\s*", text)
        if stream and 1 <= int(stream[1]) <= MAX_STREAM_SECONDS:
            sid = params["sessionId"]
            end = time.monotonic() + int(stream[1])
            chunk = 0
            while time.monotonic() < end:
                fake.update(sid, {"sessionUpdate": "agent_message_chunk",
                                  "content": {"type": "text", "text": f"Streaming row {chunk}.\n"}})
                chunk += 1
                time.sleep(STREAM_INTERVAL)
            fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            return
        m = re.match(r"bulk:\s*(\d+)\s+(\d+)", text)
        if not m:
            return inner(rid, params)
        sid, start, count = params["sessionId"], int(m.group(1)), int(m.group(2))
        for n in range(start, start + count):
            tid = f"t-{n}"
            fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": tid, "title": f"Run check {n}", "kind": "execute",
                              "status": "completed", "rawInput": {"command": f"check {n}"},
                              "content": [{"type": "content", "content": {"type": "text", "text": f"case {n} ok\n"}}]})
            fake.update(sid, {"sessionUpdate": "agent_message_chunk",
                              "content": {"type": "text", "text": f"Row {n}: the check passed and the lane moves on.\n"}})
        fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})

    fake.handle_prompt = handle_prompt
    fake.main()


# ------------------------------------------------------------------ fleet gate


DRIVE_RPC = None


def fleet_refusal():
    host = (subprocess.run(["hostname", "-s"], capture_output=True, text=True).stdout.strip() or "").lower()
    if any(host.startswith(m) for m in LEOS_MACS):
        return f"{host} is Leo's Mac, not fleet: --fleet launches an app and never runs there"
    if not os.environ.get("CMUX_CI_STEP_KEY"):
        return "not a cmux-ci step (no CMUX_CI_STEP_KEY): --fleet runs only on a fleet Mac through cmux-ci run"
    return None


# ------------------------------------------------------------------ the daemon and its chats


class Daemon:
    def __init__(self, acpmux, root):
        self.acpmux, self.root = acpmux, root
        self.home = os.path.join(root, "acpmux")
        self.sock = os.path.join(root, "a.sock")
        os.makedirs(self.home, mode=0o700)
        os.makedirs(os.path.join(root, "home"))
        self.proc = None

    def env(self):
        home = os.path.join(self.root, "home")
        env = dict(os.environ)
        env.update(HOME=home, ACPMUX_HOME=self.home, ACPMUX_SOCKET=self.sock, ACPMUX_UNUSED_EXIT_SECS="0")
        return env

    def start(self):
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump({"harnesses": {HARNESS: {"argv": [sys.executable, os.path.abspath(__file__), "--agent"]}},
                       "defaultHarness": HARNESS, "permissionPolicy": "allow"}, f)
        os.chmod(os.path.join(self.home, "config.json"), 0o600)
        ready = os.path.join(self.root, "acpmux.out")
        with open(ready, "w") as out, open(os.path.join(self.root, "acpmux.log"), "w") as err:
            self.proc = subprocess.Popen([self.acpmux, "daemon", "run", "--ready-fd", "1", "--log", "warn"], stdout=out,
                                         stderr=err, stdin=subprocess.DEVNULL, env=self.env(), start_new_session=True)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"acpmux exited {self.proc.returncode}: {open(os.path.join(self.root, 'acpmux.log')).read()[-400:]}")
            if os.path.exists(self.sock) and '"ready":true' in open(ready).read().replace(" ", ""):
                return
            time.sleep(0.1)  # bench: waiting for the daemon it started to listen
        raise RuntimeError("acpmux not ready within 60 s")

    def stop(self):
        if self.proc and self.proc.poll() is None:
            for sig, wait in ((signal.SIGTERM, 30), (signal.SIGKILL, 10)):
                try:
                    os.killpg(self.proc.pid, sig)
                    self.proc.wait(timeout=wait)
                    return
                except (ProcessLookupError, subprocess.TimeoutExpired):
                    continue


def fill_chats(acp_mod, daemon, sizes):
    chats = []
    for size in sizes:
        acp = acp_mod.Acp(daemon.sock, timeout=1800)
        sid = acp.call("session/new", {"cwd": daemon.root, "mcpServers": [], "_meta": {"acpmux": {"name": f"felt {size} rows"}}})["sessionId"]
        items = -(-size // ROWS_PER_ITEM)
        t0, done = time.monotonic(), 0
        while done < items:
            n = min(BATCH, items - done)
            acp.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": f"bulk: {done} {n}"}]})
            done += n
        acp.close()
        rows = items * ROWS_PER_ITEM + 2 * (-(-items // BATCH))  # each prompt adds its own row and its turn end
        chats.append({"size": size, "session": sid, "rows_streamed": rows, "fill_s": round(time.monotonic() - t0, 1)})
        log(f"chat {size}: {sid} {rows} rows in {chats[-1]['fill_s']} s")
    return chats


# ------------------------------------------------------------------ reading


def pct(xs, p):
    xs = sorted(xs)
    return round(xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))], 2) if xs else None


def stats(intervals, refresh):
    over_missed = 1.5 * refresh if refresh else 1.5 * FRAME_120
    return {"intervals": len(intervals), "p50_ms": pct(intervals, 50), "p95_ms": pct(intervals, 95), "p99_ms": pct(intervals, 99),
            "max_ms": round(max(intervals), 2) if intervals else None, "missed": sum(1 for x in intervals if x > over_missed),
            "over_8_33_ms": sum(1 for x in intervals if x > FRAME_120)}


def no_frames(report):
    """Why this run read no frame at all (exit 5), or None. A run with no frame interval is not a reading: before this
    the driver exited 0 on it and the NIGHTLY felt probe looked green with nothing measured (2026-11-30)."""
    if report.get("error"):
        return f"run failed: {report['error'][:200]}"
    rows = report.get("rows") or []
    if not rows:
        return "no chat rows were measured (the journey never ran)"
    # A run whose drive never scrolled (drive_unreadable) read idle vsync only: it is no reading either.
    empty = [r.get("size") for r in rows
             if not any((x.get("intervals") or 0) > 0 and not x.get("unreadable") for x in r.get("runs") or [])]
    if empty:
        return f"no frame intervals read for sizes {empty}"
    return None


def main():
    if "--agent" in sys.argv[1:]:
        return run_agent()
    if sys.argv[1:] == ["--check"]:
        refusal = fleet_refusal()
        if refusal:
            print(f"chats-felt-fleet: refused: {refusal}", file=sys.stderr)
            return 4
        return 0
    report_path = sys.argv[1]
    seconds, drive, sizes, cpu, keys, key_interval = 20, False, [1000, 100_000, 1_000_000], None, 60, 120
    jumps, jump_interval, jump_away = 20, 1500, 4000
    vdisplay_line = ""
    for arg in sys.argv[2:]:
        if arg.startswith("--seconds="):
            seconds = int(arg.split("=", 1)[1])
        elif arg == "--drive-scroll":
            drive = True
        elif arg.startswith("--sizes="):
            sizes = [int(x) for x in arg.split("=", 1)[1].split(",") if x]
        elif arg.startswith("--vdisplay-line="):
            vdisplay_line = arg.split("=", 1)[1]
        elif arg.startswith("--cpu-json="):
            cpu = json.loads(arg.split("=", 1)[1] or "null")  # the shell's spinners, already running
        elif arg.startswith("--keys="):
            keys = int(arg.split("=", 1)[1])
        elif arg.startswith("--key-interval-ms="):
            key_interval = int(arg.split("=", 1)[1])
        elif arg.startswith("--jumps="):
            jumps = int(arg.split("=", 1)[1])
        elif arg.startswith("--jump-interval-ms="):
            jump_interval = int(arg.split("=", 1)[1])
        elif arg.startswith("--jump-away-px="):
            jump_away = int(arg.split("=", 1)[1])
        elif arg == "--fleet":
            pass
        else:
            print(f"chats-felt-fleet: unknown argument: {arg}", file=sys.stderr)
            return 2
    refusal = fleet_refusal()
    if refusal:
        print(f"chats-felt-fleet: refused: {refusal}", file=sys.stderr)
        return 4
    sizes = sorted(set(sizes))
    base = load("chats_felt_base_cdg", os.path.join(HERE, "chat-disk-growth.py"))
    smoke = load("fresh_home_launch_smoke", os.path.join(ROOT, "scripts", "ci", "fresh_home_launch_smoke.py"))
    app = next((a for a in ("/Applications/cmux NIGHTLY.app", os.path.expanduser("~/Applications/cmux NIGHTLY.app"))
                if os.path.exists(os.path.join(a, "Contents", "Info.plist"))), None)
    report = {"schema": "chats-felt-nightly/fleet-v1", "mode": "fleet", "sizes": sizes, "seconds": seconds, "drive_scroll": drive,
              "cpu_load": cpu, "keys": keys, "key_interval_ms": key_interval,
              "in_tree_requested": "off" if keys > 0 else "keep", "request_120hz": request_120hz(),
              "facts": display_facts(vdisplay_line)}
    if not app:
        report["error"] = "no cmux NIGHTLY.app installed"
        json.dump(report, open(report_path, "w"), indent=1)
        return 0
    # Which build was measured: nightly.yml stamps CMUXCommit (short sha) and CFBundleVersion into Info.plist.
    try:
        with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        report["app_commit"], report["app_version"] = info.get("CMUXCommit"), info.get("CFBundleVersion")
    except (OSError, plistlib.InvalidFileException) as e:
        report["app_commit"] = None
        report["app_info_error"] = str(e)[:200]
    acpmux = next((os.path.join(app, r) for r in ("Contents/Resources/bin/acpmux", "Contents/MacOS/acpmux", "Contents/Helpers/acpmux")
                   if os.path.exists(os.path.join(app, r))), None)
    report["acpmux"] = acpmux
    work = tempfile.mkdtemp(prefix="chats-felt-fleet-")
    daemon = Daemon(acpmux, work) if acpmux else None
    try:
        if not daemon:
            raise RuntimeError("no acpmux in the NIGHTLY bundle")
        daemon.start()
        report["chats"] = fill_chats(base, daemon, sizes)

        def prepare(env):
            env["ACPMUX_HOME"], env["ACPMUX_SOCKET"] = daemon.home, daemon.sock
            env.pop("CMUX_NEXT_NO_ACTIVATE", None)  # a fleet Mac's screen: the chat window is key, so the scroll lands in it
            if keys > 0:
                # perf.drive.keys types into the chat's own page window (PerfKeyDriver: a key window with a parent),
                # which exists only with in-tree Chromium pages off, and they are on by default. A Release NIGHTLY
                # has no debug.cef to read the mode back, so the report names what was asked (in_tree_requested).
                env["CMUX_IN_TREE_PAGES"] = "0"

        def rpc(sock, method, params=None, timeout=60.0):
            import socket as s
            try:
                with s.socket(s.AF_UNIX, s.SOCK_STREAM) as c:
                    c.settimeout(timeout)
                    c.connect(str(sock))
                    c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                    buf = b""
                    while b"\n" not in buf:
                        chunk = c.recv(1 << 22)
                        if not chunk:
                            break
                        buf += chunk
                reply = json.loads(buf.split(b"\n", 1)[0])
                return {"ok": not reply.get("error"), "result": reply.get("result"), "error": reply.get("error")}
            except (OSError, ValueError) as e:
                return {"ok": False, "error": str(e)[:300]}

        def journey(process, sock, env, app_copy, out, smoke_report):
            info = rpc(sock, "perf.probes.enable")
            report["probes_gate"] = info
            on = rpc(sock, "perf.probes.enable", {"on": True, "ttl_s": 3600})
            report["probes_on"] = on.get("ok")
            rows = []
            for chat in report["chats"]:
                t0 = time.monotonic()
                opened = rpc(sock, "action.run", {"action": "agent.openSessionTab", "args": {"session": chat["session"]},
                                                  "focus": True, "origin": "script"}, timeout=120)
                time.sleep(8)  # bench: the chat page loads its tail before the scroll
                row = {"size": chat["size"], "open": {"ok": opened.get("ok"), "error": opened.get("error"),
                                                      "ms_to_reply": round((time.monotonic() - t0 - 8) * 1000, 1)}, "runs": []}
                legs = ((-3000, max(1, seconds // 2)), (3000, max(1, seconds // 2))) if drive else ((0, seconds),)
                for speed, secs in legs:
                    rpc(sock, "perf.frames", {"action": "start"})
                    d, keyed = (drive_start(process, app_copy, sock, speed, secs) if speed else (None, None))
                    time.sleep(secs + 0.5)
                    fr = rpc(sock, "perf.frames", {"action": "stop", "raw": True})
                    dr = rpc(sock, "perf.drive.scroll", {"action": "read"}) if speed else None
                    r = fr.get("result") if fr.get("ok") else None
                    refresh = (r or {}).get("refresh_ms")
                    run = {"px_per_s": speed, "refresh_ms": refresh, "drive": (d or {}).get("error") or (dr or {}).get("result"),
                           **({"make_key": keyed} if keyed else {}), **stats((r or {}).get("intervals_ms") or [], refresh)}
                    why = drive_unreadable(speed, d, dr)
                    if why:  # nothing scrolled: these intervals are idle vsync, never a scroll reading
                        run["idle_frames"] = {k: run.pop(k) for k in ("p50_ms", "p95_ms", "p99_ms", "max_ms", "missed", "over_8_33_ms")}
                        run.update({"p50_ms": None, "p95_ms": None, "p99_ms": None, "max_ms": None, "missed": None,
                                    "over_8_33_ms": None, "unreadable": why})
                    if r is None:
                        run["frames_error"] = fr.get("error")
                    if isinstance(r, dict) and r.get("missed_split") is not None:
                        run["missed_split"] = r.get("missed_split")
                    row["runs"].append(run)
                all_iv = [x for x in row["runs"]]
                row["p99_ms"] = max((x["p99_ms"] for x in all_iv if x["p99_ms"] is not None), default=None)
                read = [x for x in all_iv if not x.get("unreadable")]
                row["missed"] = sum(x["missed"] for x in read) if read else None
                row["over_8_33_ms"] = sum(x["over_8_33_ms"] for x in read) if read else None
                row["events_in_window"] = [((x.get("drive") or {}) if isinstance(x.get("drive"), dict) else {}).get("events_in_window")
                                           for x in all_iv]
                if drive and len(read) < len(all_iv):
                    row["unreadable"] = "; ".join(sorted({x["unreadable"] for x in all_iv if x.get("unreadable")}))
                    if not read:
                        row["p99_ms"] = None
                row["refresh_ms"] = next((x["refresh_ms"] for x in all_iv if x["refresh_ms"]), None)
                if keys > 0:
                    row["key_to_glyph"] = key_drive(process, app_copy, sock, opened, chat, keys, key_interval, rpc)
                if jumps > 0:
                    row["jump_to_bottom"] = jump_drive(process, app_copy, sock, opened, chat, jumps, jump_interval, jump_away, rpc)
                rows.append(row)
                log(f"{chat['size']} rows: p99 {row['p99_ms']} ms missed {row['missed']} over8.33 {row['over_8_33_ms']}"
                    f" key-to-glyph p99 {(row.get('key_to_glyph') or {}).get('p99_ms')}"
                    f" jump p95 {(row.get('jump_to_bottom') or {}).get('p95_ms')}")
            rpc(sock, "perf.probes.enable", {"on": False})
            report["rows"] = rows
            report["smoke_snapshot_ok"] = smoke_report.get("rendered_at") is not None
            return []

        global DRIVE_RPC
        DRIVE_RPC = rpc
        smoke.PREPARE_HOME = prepare
        smoke.AFTER_RENDER = journey
        out = os.path.join(work, "smoke")
        report["smoke_exit"] = smoke.main(["--app", app, "--out", out, "--seconds", "5", "--startup-timeout", "120"])
        try:
            sr = json.load(open(os.path.join(out, "report.json")))
            report["smoke"] = {k: sr.get(k) for k in ("verdict", "exit", "rendered_at", "failures") if k in sr}
        except (OSError, ValueError):
            pass
    except Exception as e:  # the report says what failed; the run still has one
        report["error"] = f"{type(e).__name__}: {e}"[:600]
    finally:
        if daemon:
            daemon.stop()
        shutil.rmtree(work, ignore_errors=True)
    report["jump_to_bottom"] = jump_report(report)
    report["bounds"] = bounds(report)
    with open(report_path, "w") as f:
        json.dump(report, f, indent=1)
    print(json.dumps({"rows": [{k: r.get(k) for k in ("size", "p99_ms", "missed", "over_8_33_ms", "refresh_ms")} for r in report.get("rows", [])],
                      "bounds": report["bounds"], "error": report.get("error")}, indent=1))
    why = no_frames(report)
    if why:
        print(f"chats-felt-fleet: no reading: {why}", file=sys.stderr)
        return 5
    return 0


def make_key(process, app_copy):
    """Bring the fresh-home copy forward so it has a key window: the copy is launched by its executable, so nothing
    activates it, and perf.drive.scroll needs NSApp.keyWindow. Only a cmux-ci fleet Mac gets here (fleet_refusal), so
    this never focuses an app on a person's Mac. Targets that copy by path and pid, never by bundle id or name."""
    tried = []
    for args in (["osascript", "-e", f'tell application "{app_copy}" to activate'],
                 ["osascript", "-e", 'tell application "System Events" to set frontmost of (first process whose unix id is '
                  f'{process.pid}) to true'],
                 ["open", "-a", str(app_copy)]):
        try:
            r = subprocess.run(args, capture_output=True, text=True, timeout=20)
            tried.append({"cmd": args[0] if args[0] == "open" else args[2][:40], "exit": r.returncode, "stderr": r.stderr[-200:]})
            if r.returncode == 0:
                break
        except (OSError, subprocess.SubprocessError) as e:
            tried.append({"cmd": args[0], "error": str(e)[:200]})
    time.sleep(1.5)  # bench: activation settles and a window becomes key
    return tried


def drive_start(process, app_copy, sock, speed, secs, attempts=3, rpc=None):
    """Start perf.drive.scroll, making the copy key first and retrying up to `attempts` times while the app answers
    "no key or main window"."""
    rpc = rpc or DRIVE_RPC
    keyed, d = [], None
    for _ in range(attempts):
        keyed.append(make_key(process, app_copy))
        d = rpc(sock, "perf.drive.scroll", {"action": "start", "px_per_s": speed, "seconds": secs})
        if d.get("ok") and not ((d.get("result") or {}).get("error")):
            break
    return d, keyed


def find_tab(value):
    """The chat tab's id in agent.openSessionTab's answer (its `tab` field, wherever action.run nests it)."""
    if isinstance(value, dict):
        if isinstance(value.get("tab"), str) and value["tab"]:
            return value["tab"]
        for v in value.values():
            found = find_tab(v)
            if found:
                return found
    elif isinstance(value, list):
        for v in value:
            found = find_tab(v)
            if found:
                return found
    return None


def key_drive(process, app_copy, sock, opened, chat, keys, interval_ms, rpc):
    """Type `keys` letters into the open chat's composer (perf.drive.keys, focus first) while agent.chat.perf captures
    the page over the drive, and read key-to-glyph from both: the page's keydown-to-paint is the reading."""
    tab = find_tab(opened.get("result")) or chat.get("session")
    drive_s = keys * 2 * interval_ms / 1000
    capture_s = max(1, min(60, int(drive_s + 4)))
    captured = {}
    page = threading.Thread(target=lambda: captured.update(rpc(sock, "agent.chat.perf", {"tab": tab, "seconds": capture_s},
                                                               timeout=capture_s + 30)))
    keyed = make_key(process, app_copy)  # the copy is key, so the composer's page window can be
    page.start()
    time.sleep(0.5)  # bench: the page capture is listening before the first key
    start = rpc(sock, "perf.drive.keys", {"action": "start", "count": keys, "interval_ms": interval_ms, "focus": True})
    page.join(capture_s + 40)
    read = rpc(sock, "perf.drive.keys", {"action": "read"})
    if (read.get("result") or {}).get("running"):
        read = rpc(sock, "perf.drive.keys", {"action": "stop"})
    return key_reading(tab, start, read, captured, keyed)


def key_reading(tab, start, read, captured, keyed=None):
    """The key-to-glyph reading of one drive: the page's typing.to_paint (keydown to after the frame that drew the
    glyph), with the app side's dispatch and frame times beside it. No key delivered, a driver error, or no key the
    page timed is `unreadable` with why, its p99 null."""
    drive = read.get("result") if read.get("ok") else None
    page = captured.get("result") if captured.get("ok") else None
    typing = (page or {}).get("typing") or {}
    paint = typing.get("to_paint") or {}
    out = {"tab": tab, "driver": drive or {"error": read.get("error")},
           "page_typing": {k: typing.get(k) for k in ("keys", "to_frame", "to_paint", "dropped_frames", "keys_with_drops",
                                                      "frame_interval_ms")} if typing else None,
           "p50_ms": paint.get("p50_ms"), "p95_ms": paint.get("p95_ms"), "p99_ms": paint.get("p99_ms"),
           "max_ms": paint.get("max_ms"),
           **({"make_key": keyed} if keyed else {})}
    err = None
    if not start.get("ok"):
        err = f"perf.drive.keys start failed: {start.get('error')}"
    elif (start.get("result") or {}).get("error") or (drive or {}).get("error"):
        err = f"key drive error: {(start.get('result') or {}).get('error') or drive.get('error')}"
    elif not (drive or {}).get("delivered"):
        err = "no typed key reached the chat page"
    elif not captured.get("ok"):
        err = f"agent.chat.perf failed: {captured.get('error')}"
    elif not typing.get("keys") or paint.get("p99_ms") is None:
        err = "the page timed no typed key (typing.keys 0)"
    if err:
        out.update({"p50_ms": None, "p95_ms": None, "p99_ms": None, "max_ms": None, "unreadable": err})
    return out


def jump_drive(process, app_copy, sock, opened, chat, jumps, interval_ms, away_px, rpc):
    """Jump the open chat to its latest message `jumps` times (perf.drive.jump: scroll away, rest, End) while
    agent.chat.perf captures the page over the drive, and read jump-to-bottom from the page's jump.to_visible."""
    tab = find_tab(opened.get("result")) or chat.get("session")
    capture_s = max(1, min(60, int(jumps * interval_ms / 1000 + 7)))  # the last jump's timer gives up at 5 s
    captured = {}
    page = threading.Thread(target=lambda: captured.update(rpc(sock, "agent.chat.perf", {"tab": tab, "seconds": capture_s},
                                                               timeout=capture_s + 30)))
    keyed = make_key(process, app_copy)
    page.start()
    time.sleep(0.5)  # bench: the page capture is listening before the first jump
    start = rpc(sock, "perf.drive.jump", {"action": "start", "count": jumps, "interval_ms": interval_ms,
                                          "away_px": away_px, "focus": True, "blur": True})
    page.join(capture_s + 40)
    read = rpc(sock, "perf.drive.jump", {"action": "read"})
    if (read.get("result") or {}).get("running"):
        read = rpc(sock, "perf.drive.jump", {"action": "stop"})
    return jump_reading(tab, start, read, captured, keyed)


def jump_reading(tab, start, read, captured, keyed=None):
    """The jump-to-bottom reading of one drive: the page's jump.to_visible p50/p95 and its samples (End's keydown to
    after the first painted frame that shows the latest message). No End posted, a driver error, or no jump the page
    saw show the latest message is `unreadable` with why, its p95 null. A jump the page timed out is counted, never
    dropped: any timed-out jump fails the bound."""
    drive = read.get("result") if read.get("ok") else None
    page = captured.get("result") if captured.get("ok") else None
    jump = (page or {}).get("jump") or {}
    shown = jump.get("to_visible") or {}
    samples = [s.get("to_visible") for s in jump.get("samples") or [] if isinstance(s, dict)]
    out = {"tab": tab, "driver": drive or {"error": read.get("error")},
           "jumps": jump.get("jumps"), "shown": jump.get("shown"), "timed_out": jump.get("timed_out"),
           "p50_ms": shown.get("p50_ms"), "p95_ms": shown.get("p95_ms"), "p99_ms": shown.get("p99_ms"),
           "max_ms": shown.get("max_ms"), "samples": samples,
           "to_settled": jump.get("to_settled"),
           **({"make_key": keyed} if keyed else {})}
    err = None
    if not start.get("ok"):
        err = f"perf.drive.jump start failed: {start.get('error')}"
    elif (start.get("result") or {}).get("error") or (drive or {}).get("error"):
        err = f"jump drive error: {(start.get('result') or {}).get('error') or drive.get('error')}"
    elif not (drive or {}).get("ends"):
        err = "no End reached the chat page"
    elif not captured.get("ok"):
        err = f"agent.chat.perf failed: {captured.get('error')}"
    elif not jump.get("shown") or shown.get("p95_ms") is None:
        err = "the page saw no jump show the latest message (jump.shown 0)"
    if err:
        out.update({"p50_ms": None, "p95_ms": None, "p99_ms": None, "max_ms": None, "unreadable": err})
    return out


def jump_report(report):
    """report.json's `jump_to_bottom`: per size (by row count) p50, p95, samples and ratio_to_1k (p95 over the smallest
    chat's p95); null ratios where either side has no reading."""
    rows = {r["size"]: r.get("jump_to_bottom") for r in report.get("rows") or [] if r.get("jump_to_bottom")}
    if not rows:
        return None
    base = (rows.get(min(rows)) or {}).get("p95_ms")
    out = {}
    for size, j in sorted(rows.items()):
        p95 = j.get("p95_ms")
        out[str(size)] = {"p50_ms": j.get("p50_ms"), "p95_ms": p95, "samples": j.get("samples") or [],
                          "jumps": j.get("jumps"), "shown": j.get("shown"), "timed_out": j.get("timed_out"),
                          "ratio_to_1k": round(p95 / base, 3) if (p95 is not None and base) else None,
                          **({"unreadable": j["unreadable"]} if j.get("unreadable") else {})}
    return out


def drive_unreadable(speed, d, dr):
    """Why a driven run is not a scroll reading, or None. A drive error or no scroll event landing in the measured
    window means the frames are idle vsync, not a scroll."""
    if not speed:
        return None
    if not (d or {}).get("ok"):
        return f"drive start failed: {(d or {}).get('error')}"
    err = ((d or {}).get("result") or {}).get("error") or ((dr or {}).get("result") or {}).get("error")
    if err:
        return f"drive error: {err}"
    if not ((dr or {}).get("result") or {}).get("events_in_window"):
        return "no scroll event landed in the measured window"
    return None


def request_120hz():
    """Ask the virtual display for a 120 Hz mode where a tool for it exists (displayplacer). Records what it tried and
    what came back; the facts read after it decide any_120hz."""
    tool = shutil.which("displayplacer")
    if not tool:
        return {"tried": False, "why": "no displayplacer on this host: the virtual screen keeps its mode"}
    listing = subprocess.run([tool, "list"], capture_output=True, text=True, timeout=30).stdout
    modes = [m for m in re.findall(r"mode \d+: (res:\S+ hz:120\S*[^\n]*)", listing)]
    ident = re.search(r"Persistent screen id: (\S+)", listing)
    if not (modes and ident):
        return {"tried": True, "ok": False, "why": "the display offers no 120 Hz mode"}
    res = re.search(r"res:(\S+)", modes[0]).group(1)
    r = subprocess.run([tool, f"id:{ident.group(1)} res:{res} hz:120"], capture_output=True, text=True, timeout=30)
    time.sleep(2)  # bench: the mode switch settles before the facts are read
    return {"tried": True, "ok": r.returncode == 0, "mode": modes[0], "stderr": r.stderr[-300:]}


def display_facts(vdisplay_line=""):
    """The displays and whether any runs at 120 Hz. A fleet Mac's virtual screen is fixed at 60 Hz: no API here makes
    it 120, so a 60 Hz panel is reported, and the frame bounds stay unmet, never passed."""
    try:
        raw = json.loads(subprocess.run(["system_profiler", "-json", "SPDisplaysDataType"], capture_output=True, text=True,
                                        timeout=60).stdout or "{}")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        raw = {}
    shown = []
    for gpu in raw.get("SPDisplaysDataType") or []:
        for d in gpu.get("spdisplays_ndrvs") or []:
            res = str(d.get("_spdisplays_resolution") or d.get("spdisplays_resolution") or "")
            m = re.search(r"@\s*([\d.]+)\s*Hz", res)
            shown.append({"name": d.get("_name"), "resolution": res, "hz": float(m.group(1)) if m else None})
    facts = {"displays": shown, "any_120hz": any((d["hz"] or 0) >= 119 for d in shown)}
    if vdisplay_line:
        m = re.match(r"ready (\d+) ([\d.]+)", vdisplay_line)
        facts["vdisplay"] = {"ok": bool(m), "display": int(m.group(1)) if m else None,
                             "refresh_ms": float(m.group(2)) if m else None, "line": vdisplay_line}
        if m and float(m.group(2)) <= 8.4:
            facts["any_120hz"] = True  # the virtual display the NIGHTLY's windows sit on runs at 120 Hz
    return facts


def bounds(report):
    rows = {r["size"]: r for r in report.get("rows") or []}
    one_k = rows.get(min(rows)) if rows else None
    refresh = next((r.get("refresh_ms") for r in rows.values() if r.get("refresh_ms")), None)
    panel_120 = refresh is not None and refresh <= 8.4 and bool((report.get("facts") or {}).get("any_120hz", True))
    hz = round(1000 / refresh) if refresh else None
    out = {}
    for size, r in sorted(rows.items()):
        ratio = round(r["p99_ms"] / one_k["p99_ms"], 3) if (r.get("p99_ms") and one_k and one_k.get("p99_ms")) else None
        absolute = r.get("p99_ms") is not None and r["p99_ms"] <= FRAME_120 and r.get("missed") == 0
        out[f"scroll_frame_p99<=8.33ms, 0 dropped @{size} rows" if report.get("drive_scroll") else f"idle_frame_p99<=8.33ms @{size} rows"] = {
            "reading": r.get("p99_ms"), "missed": r.get("missed"), "over_8_33_ms": r.get("over_8_33_ms"),
            "ratio_to_1k": ratio, "ratio_met": None if ratio is None else ratio <= 1.2,
            "met": bool(panel_120 and absolute),
            **({"unreadable": r["unreadable"]} if r.get("unreadable") else {}),
            **({} if panel_120 else {"why": f"unmet: {hz} Hz panel" if hz else "unmet: no frame read"})}
    jumped = report.get("jump_to_bottom") or jump_report(report)
    if not jumped:
        out["jump_to_bottom<100ms"] = {"reading": None, "unreadable": "no jump drive ran (--jumps=0 or no chat opened)"}
    for size, j in sorted((jumped or {}).items(), key=lambda kv: int(kv[0])):
        p95, ratio = j.get("p95_ms"), j.get("ratio_to_1k")
        out[f"jump_to_bottom_p95<100ms @{size} rows"] = {
            "reading": p95, "p50_ms": j.get("p50_ms"), "jumps": j.get("jumps"), "shown": j.get("shown"),
            "timed_out": j.get("timed_out"), "ratio_to_1k": ratio, "ratio_met": None if ratio is None else ratio <= 1.2,
            "met": p95 is not None and p95 <= JUMP_MS and ratio is not None and ratio <= 1.2 and not j.get("timed_out"),
            **({"unreadable": j["unreadable"]} if j.get("unreadable") else {})}
    keyed = {size: r.get("key_to_glyph") for size, r in rows.items() if r.get("key_to_glyph")}
    if not keyed:
        out["key_to_glyph_p99<50ms"] = {"reading": None, "unreadable": "no key drive ran (--keys=0 or no chat opened)"}
        return out
    base = (keyed.get(min(rows)) or {}).get("p99_ms")
    for size, k in sorted(keyed.items()):
        p99 = k.get("p99_ms")
        ratio = round(p99 / base, 3) if (p99 is not None and base) else None
        out[f"key_to_glyph_p99<50ms @{size} rows"] = {
            "reading": p99, "p95_ms": k.get("p95_ms"), "max_ms": k.get("max_ms"),
            "keys": (k.get("page_typing") or {}).get("keys"),
            "app_frame_p99_ms": (k.get("driver") or {}).get("app_frame_p99_ms"),
            "ratio_to_1k": ratio, "ratio_met": None if ratio is None else ratio <= 1.2,
            "met": p99 is not None and p99 <= KEY_TO_GLYPH_MS and ratio is not None and ratio <= 1.2,
            **({"unreadable": k["unreadable"]} if k.get("unreadable") else {})}
    return out


if __name__ == "__main__":
    sys.exit(main())
