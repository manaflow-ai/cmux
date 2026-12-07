#!/usr/bin/env python3
"""Update harness: a real Sparkle update between two copies of a tagged DEV
build, on a GUI host (cmux-lawrence-2, `nx-remote --needs gui`), with the
timeline of the click and the relaunch.

    run.py --app "<path>/cmux DEV <tag>.app" --tag <tag> --out <dir> [--port N]

What it does (plans: .cmux-scratch/hq-ff/updates-plan.md, slice S0):
  1. Generates a throwaway EdDSA key in <out>/work/keys (keys.swift; deleted
     at the end). It is never a release or nightly key.
  2. Copies the app twice (v1, v2). Each copy gets SUPublicEDKey = the
     throwaway key, CMUXNextUpdateHarness = {feed, marks} and its own
     CFBundleVersion (v2 newer), and is signed again ad hoc. Only DEV
     builds read CMUXNextUpdateHarness (UpdateHarness.swift, #if DEBUG).
  3. Zips v2, signs the zip, writes a loopback appcast, serves it on
     127.0.0.1:<port>.
  4. Launches v1 (no activation, automation socket) and checks. By default
     (automatic downloads on) the update must stage with no click, nothing
     relaunches until Restart to Update, and the harness presses it once:
     the run fails unless the update took exactly one click (the click marks
     and the app's own update_clicks_N). With --downloads-off the update-found
     step asks: the harness checks that nothing downloads, presses Update,
     waits for the update to stage (Sparkle downloads, verifies and extracts
     it), checks that nothing relaunches, then presses Restart to Update.
     --scenario runs the install action through the control socket.
     --push starts it with a simulated release push (debug.updater push: the
     NIGHTLY path, TipUpdateCheck's fast check) instead of Check for Updates;
     it must still stage with no click. --delta also lists a Sparkle delta
     from v1 to v2 (Sparkle 2.8.1's BinaryDelta, as the nightly makes) and
     fails unless the update downloaded the delta and never the full archive.
     Together they replay a nightly's push and incremental update in about a
     minute, no real nightly needed.
  5. Waits for v1 to exit (kernel exit event) and for the relaunched app's
     launch marks, then writes <out>/timeline.json and prints the numbers.
  6. Stops what it started (exact pids), the server, and deletes the key.

Waits are kernel events on the marks file and the process (kqueue), each
with a deadline; nothing sleeps to synchronize.
"""
import argparse, json, os, plistlib, select, shutil, signal, socket, subprocess, sys, time
import re
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from sessions import (Agent, Owned, Terminal, UnplacedTerminal, bundle_commit, patch_build_stamp,  # noqa: E402
                      pty_holders, unplaced_survived, wait_path)
from tag_teardown import TagTeardown  # noqa: E402
from state_wait import wait_stable  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL_ACTION = "palette.applyUpdateIfAvailable"
CHECK_ACTION = "palette.checkForUpdates"
ATTEMPT_ACTION = "palette.attemptUpdate"
# --scenario: the palette's Attempt Update (Cmd+Shift+P), run through action.run (the registry path
# the palette runs), and what the update UI shows (the card.* marks, updates.status).
SCENARIOS = ["attempt-up-to-date", "attempt-update", "attempt-staged", "attempt-feed-error", "attempt-download-error"]
# The Sparkle release the nightly's deltas come from (scripts/sparkle_generate_appcast.sh).
SPARKLE_VERSION = "2.8.1"
SPARKLE_TARBALL_SHA256 = "5cddb7695674ef7704268f38eccaee80e3accbf19e61c1689efff5b6116d85be"
RESTORED_MARKS = ["launch.first_window_frame_committed", "launch.launch_snapshot_shown",
                  "launch.daemon_connected", "launch.daemon_version_handoff", "launch.daemon_snapshot_loaded",
                  "launch.sidebar_rows_shown", "launch.first_terminal_content"]


def same_file(a, b):
    with open(a, "rb") as fa, open(b, "rb") as fb:
        while True:
            x, y = fa.read(1 << 20), fb.read(1 << 20)
            if x != y:
                return False
            if not x:
                return True


def log(*parts):
    print(" ".join(str(p) for p in parts), flush=True)


def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        raise SystemExit(f"failed ({r.returncode}): {' '.join(cmd)}\n{r.stdout}{r.stderr}")
    return r.stdout.strip()


def plist_set(app, updates, harness):
    path = os.path.join(app, "Contents/Info.plist")
    with open(path, "rb") as f:
        info = plistlib.load(f)
    info.update(updates)
    info["CMUXNextUpdateHarness"] = harness
    with open(path, "wb") as f:
        plistlib.dump(info, f)
    run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
         "--preserve-metadata=entitlements,requirements,flags,runtime", app])
    return info


class Marks:
    """The marks file, read as it grows (kqueue vnode events)."""

    def __init__(self, path):
        self.path = path
        open(path, "a").close()
        self.fd = os.open(path, os.O_RDONLY)
        self.kq = select.kqueue()
        self.kq.control([select.kevent(self.fd, select.KQ_FILTER_VNODE, select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                       select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND)], 0)
        self.offset = 0
        self.rows = []

    def read(self):
        with open(self.path) as f:
            f.seek(self.offset)
            data = f.read()
        done = data.rfind("\n") + 1
        self.offset += len(data[:done].encode())
        for line in data[:done].splitlines():
            try:
                self.rows.append(json.loads(line))
            except ValueError:
                pass
        return self.rows

    def wait(self, predicate, timeout):
        """Returns the first row list for which predicate holds, or None at the deadline."""
        deadline = time.monotonic() + timeout
        while True:
            hit = predicate(self.read())
            if hit:
                return hit
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            self.kq.control(None, 1, left)


def first(rows, name, pid=None, not_pid=None):
    """The first row named `name` (a trailing * matches a prefix)."""
    for r in rows:
        matches = r["name"].startswith(name[:-1]) if name.endswith("*") else r["name"] == name
        if matches and (pid is None or r["pid"] == pid) and (not_pid is None or r["pid"] != not_pid):
            return r
    return None


def wait_exit(pid, timeout):
    kq = select.kqueue()
    try:
        kq.control([select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD, select.KQ_NOTE_EXIT)], 0)
    except OSError:
        return time.time()  # already gone
    events = kq.control(None, 1, timeout)
    return time.time() if events else None


def wait_socket(path, timeout):
    """True once `path` accepts a connection (kqueue on its directory; each
    directory change re-checks), False at the deadline."""
    directory = os.path.dirname(path)
    fd = os.open(directory, os.O_RDONLY)
    kq = select.kqueue()
    kq.control([select.kevent(fd, select.KQ_FILTER_VNODE, select.KQ_EV_ADD | select.KQ_EV_CLEAR, select.KQ_NOTE_WRITE)], 0)
    deadline = time.monotonic() + timeout
    try:
        while True:
            if os.path.exists(path):
                try:
                    c = socket.socket(socket.AF_UNIX)
                    c.settimeout(2)
                    c.connect(path)
                    c.close()
                    return True
                except OSError:
                    pass
            left = deadline - time.monotonic()
            if left <= 0:
                return False
            # A socket that exists but refuses has no directory event to wait for; re-check within 1 s.
            kq.control(None, 1, min(left, 1.0))
    finally:
        os.close(fd)


def rpc(sock, method, params=None, timeout=10):
    c = socket.socket(socket.AF_UNIX)
    c.settimeout(timeout)
    c.connect(sock)
    c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = c.recv(1 << 20)
        if not chunk:
            break
        buf += chunk
    c.close()
    return json.loads(buf) if buf else {}


def sessions_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def terminal_survived(r, handoff):
    """A terminal survival record (Terminal.check) passes: the same terminal and process counted through the swap. With
    a handoff, the terminal was found through a replacement cmux-tui daemon; without, the daemons stayed the same."""
    return bool(r["same_terminal_listed"] and r["pid_alive"] and r["pid_before"] == r["pid_after"]
                and r["last_sample_after_relaunch"] and r["samples_during_swap"] > 0
                and (r.get("replacement_daemon") if handoff else set(r["daemons_before"]) <= set(r["daemons_after"])))


def end_tag(teardowns, owned, acp_home, remove_home, log):
    """Ends the tag with the TagTeardowns kept for the whole run (they remembered every daemon and state root, old and
    relaunched, so they find hosts and holders whose daemon already exited), then each session process this run
    started that still runs, by its recorded pid. Deletes acp_home only when none of those is left. Returns the pids
    left."""
    for teardown in teardowns:
        if os.path.isdir(teardown.app):
            teardown.end()
    left = owned.end(log)
    if remove_home:
        if left:
            log("keeping", acp_home, "while session processes run:", left)
        else:
            shutil.rmtree(acp_home, ignore_errors=True)
    return left


def processes_under(root):
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        if root in command and "run.py" not in command:
            found.append((int(pid), command))
    return found


NOTES_ENTRIES = [
    ("new", {"en": "Restart to Update is instant", "ja": "すぐに再起動して更新"},
     {"en": "The click answers in one frame; terminals and agents keep running.", "ja": "クリックは1フレームで反応し、ターミナルとエージェントは動き続けます。"}),
    ("fixed", {"en": "Updates install when Sparkle staged them", "ja": "自動でダウンロードした更新もインストール"},
     {"en": "A silently downloaded update now installs on the first click.", "ja": "自動でダウンロードされた更新も最初のクリックでインストールされます。"}),
    ("improved", {"en": "What's New after every update", "ja": "毎回の更新後に新機能を表示"},
     {"en": "A card shows what changed, once, on every channel.", "ja": "変更点をすべてのチャンネルで一度だけ表示します。"}),
    ("new", {"en": "Highlights before you restart", "ja": "再起動前にハイライトを表示"},
     {"en": "The update card names the top changes.", "ja": "更新カードに主な変更点を表示します。"}),
]


def surface_shots(sock, out, phase, log, popover):
    """Light and dark captures of the main window, and with `popover` of the highlights popover
    (its own window, from debug.window_list). Returns what each capture wrote."""
    shots = {}
    for mode in ("light", "dark"):
        rpc(sock, "debug.appearance", {"mode": mode})
        if popover:
            shown = rpc(sock, "debug.update_surfaces", {"action": "show-popover"}).get("result", {})
            # Capture timing only: WebKit paints a page view moved into a new window on a later frame.
            time.sleep(1.0)
            windows = rpc(sock, "debug.window_list").get("result", {}).get("windows", [])
            pops = [w for w in windows if w.get("kind") == "popover" and w.get("visible")]
            shots[f"{phase}-{mode}-popover-shown"] = shown
            shots[f"{phase}-{mode}-log"] = [l for l in rpc(sock, "updates.status").get("result", {}).get("log", []) if "surface" in l]
            for index, window in enumerate(pops):
                path = os.path.join(out, f"{phase}-{mode}-popover-{index}.png")
                shots[path] = rpc(sock, "debug.window_snapshot", {"window": window["id"], "path": path}, timeout=30).get("result")
        time.sleep(0.5)  # capture timing only: the appearance change repaints the page views
        path = os.path.join(out, f"{phase}-{mode}-window.png")
        shots[path] = rpc(sock, "debug.window_snapshot", {"kind": "main", "path": path}, timeout=30).get("result")
    log(phase, "surface shots", json.dumps(shots)[:1500])
    return shots


def main_window_settled(sock, out, what):
    """Before a capture: wait until the main window's snapshot (what the capture reads) stops changing. Best effort,
    a window that keeps changing (a blinking cursor in view) is captured after 10 s anyway."""
    probe = os.path.join(out, ".settle-probe.png")

    def read():
        reply = rpc(sock, "debug.window_snapshot", {"kind": "main", "path": probe}, timeout=30)
        if reply.get("error"):
            raise RuntimeError(reply["error"])
        with open(probe, "rb") as f:
            return f.read()

    settled = wait_stable(read, what, timeout=10, interval=0.1, reads=3, raise_on_timeout=False)
    if os.path.exists(probe):
        os.remove(probe)  # this function's own probe file
    if settled is None:
        log("capture", f"{what}: the main window never settled in 10 s; capturing anyway")


def island_state(sock):
    """The active window's update pages (debug.update_surfaces state, cx-asynu)."""
    return rpc(sock, "debug.update_surfaces", {"action": "state"}).get("result", {})


def island_check(result, name, state, **expected):
    """Records `state` under `name` with each expected key's verdict; a miss marks the run failed."""
    misses = {k: (state.get(k), v) for k, v in expected.items() if state.get(k) != v}
    result.setdefault("island_lifecycle", {})[name] = {"state": state, "misses": misses}
    if misses:
        result.setdefault("island_failures", []).append(name)


def write_notes(feed, keys, info, log):
    """Signed release notes for `info`'s build, laid out like the real feed: notes/<build>.json + .sig
    and the index the changelog page lists (notes/index.json + .sig)."""
    build, short = info["CFBundleVersion"], info.get("CFBundleShortVersionString", "0")
    notes = {
        "version": 1, "build": build, "shortVersion": short, "date": time.strftime("%Y-%m-%d", time.gmtime()),
        "highlights": [], "changes": ["harness change"],
        "summary": [{"group": "new", "title": "Highlights before you restart"}],
        "whatsNew": {"schemaVersion": 1, "version": short, "channel": "nightly", "date": time.strftime("%Y-%m-%d", time.gmtime()),
                     "headline": {"en": "Faster updates", "ja": "より速い更新"},
                     "entries": [{"id": f"harness-{i}", "category": category, "title": title, "summary": summary,
                                  "platforms": ["macos"], "audience": "all"}
                                 for i, (category, title, summary) in enumerate(NOTES_ENTRIES)]},
    }
    folder = os.path.join(feed, "notes")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, f"{build}.json")
    with open(path, "w") as f:
        json.dump(notes, f, ensure_ascii=False)
    with open(path + ".sig", "w") as f:
        f.write(run(["swift", os.path.join(HERE, "keys.swift"), "sign", keys, path]) + "\n")
    index = os.path.join(folder, "index.json")
    with open(index, "w") as f:
        json.dump({"builds": [{"build": build, "shortVersion": short, "date": notes["date"], "highlights": 0}]}, f)
    with open(index + ".sig", "w") as f:
        f.write(run(["swift", os.path.join(HERE, "keys.swift"), "sign", keys, index]) + "\n")
    log("notes", path, index)


# The narrow sidebar width for the --changelog-shots captures (the sidebar's minimum, Metrics.sidebarMinWidth).
NARROW_SIDEBAR = 160


def changelog_shots(sock, out, phase, log, action, popover):
    """cx-7rone: the sidebar's update card at the narrow width (light and dark), then, at the width
    before, the What's New page its button opens (`action`: open-changes or open-whats-new), light
    and dark. The ready phase leaves that page's tab open in the session the relaunch restores."""
    shots = {"width": rpc(sock, "debug.update_surfaces", {"action": "sidebar-width", "width": NARROW_SIDEBAR}).get("result")}
    main_window_settled(sock, out, "the update card re-measured at the narrow width")
    shots.update(surface_shots(sock, out, f"{phase}-narrow", log, popover=popover))
    # Back to the width before, so later captures (and the relaunched session) keep it.
    previous = (shots["width"] or {}).get("previous")
    if previous:
        rpc(sock, "debug.update_surfaces", {"action": "sidebar-width", "width": previous})
    shots["open"] = rpc(sock, "debug.update_surfaces", {"action": action}).get("result")
    main_window_settled(sock, out, "the What's New page with its notes list")
    shots["windows"] = rpc(sock, "debug.window_list").get("result", {}).get("windows", [])
    shots.update(surface_shots(sock, out, f"{phase}-changelog", log, popover=False))
    return shots


def second_hop(a, work, feed, keys, name, public_key, harness, base, marks, sock, installed_path, old_pids, click_after_keep):
    """The relaunched build updates again: v3 on the feed, a check, the staged click, the next relaunch."""
    v2_pid = old_pids[-1]
    v3 = os.path.join(work, "v3", name)
    os.makedirs(os.path.dirname(v3))
    run(["/usr/bin/ditto", a.app, v3])
    i3 = plist_set(v3, {"SUPublicEDKey": public_key, "CFBundleVersion": str(base + 2)}, harness)
    archive = os.path.join(feed, "update3.zip")
    run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", v3, archive])
    signature = run(["swift", os.path.join(HERE, "keys.swift"), "sign", keys, archive])
    short = i3.get("CFBundleShortVersionString", "0")
    with open(os.path.join(feed, "appcast.xml"), "w") as f:
        f.write(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>update harness</title>
    <item>
      <title>{short} ({i3['CFBundleVersion']})</title>
      <pubDate>{time.strftime('%a, %d %b %Y %H:%M:%S +0000', time.gmtime())}</pubDate>
      <sparkle:version>{i3['CFBundleVersion']}</sparkle:version>
      <sparkle:shortVersionString>{short}</sparkle:shortVersionString>
      <description><![CDATA[New: the second update]]></description>
      <enclosure url="http://127.0.0.1:{a.port}/update3.zip" length="{os.path.getsize(archive)}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
    </item>
  </channel>
</rss>
""")
    if not wait_socket(sock, 60):
        return {"result": "the relaunched app's socket did not open"}
    rpc(sock, "action.run", {"id": CHECK_ACTION})
    staged = marks.wait(lambda rows: next((first(rows, end, pid=v2_pid) for end in ("phase.ready", "phase.note", "phase.available")
                                           if first(rows, end, pid=v2_pid)), None), a.stage_timeout)
    if staged and staged["name"] == "phase.available":
        # The found step asks (no automatic-install opt-in): Update, then the ready step.
        staged = answer_found_step(a, sock, marks, v2_pid)["staged"]
    if not staged or staged["name"] != "phase.ready":
        return {"result": "v2 staged nothing", "status": rpc(sock, "updates.status")}
    if click_after_keep:
        marks.wait(lambda rows: first(rows, "keep_previous_end", pid=v2_pid), 120)
    rpc(sock, "action.run", {"id": INSTALL_ACTION})
    if wait_exit(v2_pid, 60) is None:
        return {"result": "v2's install click did nothing", "status": rpc(sock, "updates.status")}
    opened = marks.wait(lambda rows: next((r for r in rows if r["name"] == "launch.first_window_frame_committed"
                                           and r["pid"] not in old_pids), None), a.relaunch_timeout)
    with open(os.path.join(installed_path, "Contents/Info.plist"), "rb") as f:
        installed = plistlib.load(f)["CFBundleVersion"]
    return {"result": "updated" if opened and installed == i3["CFBundleVersion"] else "failed",
            "v3_pid": opened and opened["pid"], "installed_build": installed, "v3_build": i3["CFBundleVersion"]}


REVERT_STEPS = ["revert.inputs_read", "revert.decided", "revert.swapped", "revert.relaunch_helper",
                "will_terminate"]


def installed_build(app_path):
    try:
        with open(os.path.join(app_path, "Contents/Info.plist"), "rb") as f:
            return plistlib.load(f)["CFBundleVersion"]
    except (OSError, ValueError, KeyError):
        return None


def rollback_hop(a, marks, sock, installed_path, old_pids, remember_app, remember_tag, log):
    """Goes back one build through `updates.rollback` (no build named: the app picks) on the app that runs now (the
    last of old_pids), and times it from the click (revert.clicked) to the next process's first window. A refusal is a
    result (its message verbatim), not a failure of the run."""
    current = old_pids[-1]
    hop = {"from_build": installed_build(installed_path)}
    wait_socket(sock, 30)
    t_send = time.time()
    try:
        reply = rpc(sock, "updates.rollback", {}, timeout=130)
    except (OSError, ValueError) as error:
        reply = {"closed": str(error)}
    hop["reply"] = reply
    hop["reply_ms"] = round((time.time() - t_send) * 1000)
    if isinstance(reply, dict) and reply.get("error"):
        hop["refused"] = reply["error"].get("message") if isinstance(reply["error"], dict) else reply["error"]
        log("ROLLBACK REFUSED", hop["refused"])
        return hop
    t_exit = wait_exit(current, 60)
    if t_exit is None:
        hop["exit"] = "no exit within 60 s"
        return hop
    opened = marks.wait(lambda rows: next((r for r in rows if r["name"] == "launch.first_window_frame_committed"
                                           and r["pid"] not in old_pids), None), a.relaunch_timeout)
    if not opened:
        hop["window"] = "no window"
        return hop
    marks.wait(lambda rows: all(any(r["name"] == m and r["pid"] not in old_pids for r in rows) for m in RESTORED_MARKS), 20)
    rows = marks.read()
    pid = opened["pid"]
    remember_app(pid)
    remember_tag()
    clicked = first(rows, "revert.clicked", pid=current)
    base = clicked["unix_ms"] if clicked else t_send * 1000

    def at(name, p):
        r = next((r for r in rows if r["pid"] == p and (r["name"] == name or
                  (name.endswith("*") and r["name"].startswith(name[:-1])))), None)
        return None if r is None else r["unix_ms"] - base

    hop.update({
        "pid": pid,
        "to_build": installed_build(installed_path),
        "send_to_click_ms": None if not clicked else round(clicked["unix_ms"] - t_send * 1000),
        "click_to": {n: at(n, current) for n in REVERT_STEPS},
        "click_to_old_exit_ms": round(t_exit * 1000 - base),
        "click_to_new": {n: at(n, pid) for n in ["process_start", "updater_created"] + RESTORED_MARKS},
    })
    hop["click_to_window_ms"] = hop["click_to_new"].get("launch.first_window_frame_committed")
    try:
        wait_socket(sock, 30)
        hop["status_after"] = rpc(sock, "updates.status")
    except OSError as error:
        hop["socket_error"] = str(error)
    return hop


def card_marks(rows, pid):
    """The update card kinds v1 showed, in order (card.* marks)."""
    return [r["name"] for r in rows if r["pid"] == pid and r["name"].startswith("card.")]


def answer_found_step(a, sock, marks, pid):
    """Without the automatic-install opt-in (the default on every channel): the check stops on the
    update-found step and nothing downloads until its Update; the staged update then waits on the
    Update Ready card and nothing relaunches until Restart to Update. Returns the steps seen; exits
    non-zero when either step did not ask."""
    status = rpc(sock, "updates.status").get("result") or {}
    steps = {"found": {k: status.get(k) for k in ("phase", "card", "badge", "detected_version", "automatic_downloads")}}
    # The found step asks: nothing downloads by itself while it waits (a bounded negative wait).
    downloaded = marks.wait(lambda rows: first(rows, "phase.downloading", pid=pid), 3)
    steps["downloaded_without_answer"] = bool(downloaded)
    if downloaded:
        raise SystemExit("the found update downloaded before its Update was pressed")
    steps["update_reply"] = rpc(sock, "debug.updater", {"action": "press", "button": "update"}).get("result")
    log("found step answered: Update", json.dumps(steps)[:600])
    staged = marks.wait(lambda rows: first(rows, "phase.ready", pid=pid), a.stage_timeout)
    if not staged:
        raise SystemExit(f"Update on the found step staged nothing: {json.dumps(rpc(sock, 'updates.status'))[:1500]}")
    steps["staged"] = staged
    # The ready step asks: the app keeps running and installs nothing until Restart to Update.
    # --click-at-stage clicks at once instead (the staging work's timing), so it only reads.
    steps["relaunched_without_answer"] = wait_exit(pid, 0 if a.click_at_stage else 5) is not None
    steps["install_started_without_answer"] = bool(first(marks.read(), "install_started", pid=pid))
    if steps["relaunched_without_answer"] or steps["install_started_without_answer"]:
        raise SystemExit("the staged update installed or relaunched before Restart to Update")
    status = rpc(sock, "updates.status").get("result") or {}
    steps["ready"] = {k: status.get(k) for k in ("phase", "card", "badge", "detected_version", "automatic_downloads")}
    steps["phases"] = [r["name"] for r in marks.read() if r["pid"] == pid and r["name"].startswith(("phase.", "card.", "download_clicked"))]
    log("ready step asks", json.dumps(steps["ready"]))
    return steps


def run_attempt_scenario(a, sock, marks, pid, result):
    """Runs Attempt Update once and checks what the update UI shows (the card.* marks, then
    updates.status). Exits non-zero when the expected result never shows."""
    before = len(card_marks(marks.read(), pid))
    reply = rpc(sock, "action.run", {"id": ATTEMPT_ACTION})
    log("attempt", json.dumps(reply)[:300])
    expected = {"attempt-up-to-date": ["card.up_to_date"], "attempt-update": ["card.ready"],
                "attempt-feed-error": ["card.check_failed"], "attempt-download-error": ["card.check_failed"]}[a.scenario]
    hit = marks.wait(lambda rows: any(m in card_marks(rows, pid)[before:] for m in expected), a.stage_timeout)
    rows = marks.read()
    status = rpc(sock, "updates.status").get("result") or {}
    shown = card_marks(rows, pid)[before:]
    failure = first(rows, "failure_content.*", pid=pid)
    result["scenario"] = {"name": a.scenario, "reply": reply, "card_marks": shown,
                          "phases": [r["name"] for r in rows if r["pid"] == pid and r["name"].startswith("phase.")],
                          "failure_content": failure and failure["name"],
                          "status": {k: status.get(k) for k in ("phase", "card", "badge", "detected_version", "log")}}
    log("scenario", json.dumps(result["scenario"])[:3000])
    if not hit:
        raise SystemExit(f"{a.scenario}: the update UI never showed {expected}; it showed {shown}")
    # The result must come from this click's check: a progress card first, then the result.
    progress = [i for i, m in enumerate(shown) if m in ("card.checking", "card.downloading")]
    result_at = min(i for i, m in enumerate(shown) if m in expected)
    if not progress or progress[0] > result_at:
        raise SystemExit(f"{a.scenario}: no checking or downloading card before {expected}: {shown}")
    if a.scenario == "attempt-update" and not status.get("badge"):
        raise SystemExit("attempt-update: the staged update has no Restart to Update pill")
    if a.scenario == "attempt-download-error" and not (failure and "downloadManually" in failure["name"]):
        raise SystemExit(f"attempt-download-error: the failure offers no Download Manually: {failure}")


def binary_delta_tool(path, work):
    """Sparkle's BinaryDelta: `path`, else the release tarball the nightly uses (cmux-ci's cache
    or a download), checksum checked, extracted under `work`."""
    if path:
        return path
    import hashlib
    cache = os.path.expanduser(f"~/Library/Caches/cmux-ci/sparkle/Sparkle-{SPARKLE_VERSION}-{SPARKLE_TARBALL_SHA256[:16]}.tar.xz")
    tarball = cache
    if not os.path.exists(cache):
        tarball = os.path.join(work, "Sparkle.tar.xz")
        run(["curl", "--fail", "--silent", "--show-error", "--location", "--retry", "4", "--retry-all-errors",
             "--max-time", "300", "-o", tarball,
             f"https://github.com/sparkle-project/Sparkle/releases/download/{SPARKLE_VERSION}/Sparkle-{SPARKLE_VERSION}.tar.xz"])
    with open(tarball, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    if digest != SPARKLE_TARBALL_SHA256:
        raise SystemExit(f"Sparkle {SPARKLE_VERSION} tarball {tarball} checksum mismatch: {digest}")
    tools = os.path.join(work, "sparkle-tools")
    os.makedirs(tools, exist_ok=True)
    run(["tar", "-xf", tarball, "-C", tools, "./bin/BinaryDelta"])
    return os.path.join(tools, "bin", "BinaryDelta")


def served_paths(server_log):
    """The paths the loopback feed served (http.server's request lines), in order."""
    if not os.path.exists(server_log):
        return []
    with open(server_log, errors="replace") as f:
        return re.findall(r'"GET (\S+) HTTP/[0-9.]+" 2\d\d', f.read())


def read_feed_reads(path):
    """The slow feed's appcast reads (``slow_feed.py``), oldest first."""
    try:
        with open(path) as f:
            return [json.loads(line) for line in f if line.strip()]
    except FileNotFoundError:
        return []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--tag", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--port", type=int, default=0, help="loopback port for the appcast (default: a free one)")
    ap.add_argument("--stage-timeout", type=float, default=240)
    ap.add_argument("--relaunch-timeout", type=float, default=120)
    ap.add_argument("--handoff", action="store_true",
                    help="give v2's cmux-tui and acpmux another build commit, so the update takes the daemon handoff")
    ap.add_argument("--sessions", action="store_true",
                    help="run a terminal counter and an agent turn across the update and check they survive")
    ap.add_argument("--agent-count", type=int, default=1, help="active FIFO-gated turns with --sessions (default: 1)")
    ap.add_argument("--terminal-count", type=int, default=1, help="running counters with --sessions (1 to 64, default: 1)")
    ap.add_argument("--v2-app", help="update to this build instead of a copy of --app (an old build to a new one); "
                                     "the two builds' daemons differ, so the update takes the real daemon handoff")
    ap.add_argument("--unplaced-count", type=int, default=0,
                    help="with --sessions: terminals with no tab, each kept by an attach stream, unplaced for longer "
                         "than the reap grace before the click (0 to 32, default 0)")
    ap.add_argument("--unplaced-return", type=int, default=-1,
                    help="how many of them get their attach stream again after the update (default: all); the rest "
                         "are abandoned and must end")
    ap.add_argument("--unplaced-age", type=float, default=40,
                    help="seconds the terminals stay without a tab before the click (default 40; the grace is 30)")
    ap.add_argument("--unplaced-return-delay", type=float, default=8,
                    help="seconds from the new daemon to the returning attach (default 8)")
    ap.add_argument("--unplaced-settle", type=float, default=90,
                    help="seconds from the new daemon to the survival check (default 90)")
    ap.add_argument("--required-update", action="store_true",
                    help="turn automatic downloads off (cmux.json) and require v2 (managed MinimumVersion): "
                         "the update must still download and stage with no click")
    ap.add_argument("--downloads-off", action="store_true",
                    help="turn automatic downloads off (cmux.json): the found update asks (Update), then the staged "
                         "update asks (Restart to Update), two clicks. Without it (the default since #39680) the "
                         "update stages with no click and Restart to Update is the one click")
    ap.add_argument("--sparkle-auto", action="store_true",
                    help="v1 runs with SUAutomaticallyUpdate on and starts with Sparkle's scheduled background "
                         "check. This exercises the legacy/classic bundle path whose plist permits Sparkle's "
                         "silent driver, rather than the NEXT bundle path that sets SUAllowsAutomaticUpdates=false")
    ap.add_argument("--readonly-install", action="store_true",
                    help="make the app's folder read-only after the update stages: the click must not quit; "
                         "the failure sheet with Download Manually shows (the install preflight)")
    ap.add_argument("--break-staged", action="store_true",
                    help="delete Sparkle's staged installation after the update stages: the install must fail "
                         "visibly while the app runs (the failure sheet with Download Manually), never as a dead click")
    ap.add_argument("--notes", action="store_true",
                    help="publish signed release notes for v2 (a localized What's New document) next to the feed, "
                         "signed with the throwaway key, and read the staged highlights (updates.highlights)")
    ap.add_argument("--language", help="v1's AppleLanguages, for example ja")
    ap.add_argument("--surface-shots", action="store_true",
                    help="capture the React update surfaces: the staged card's highlights popover before the "
                         "restart and the Updated card after it, light and dark (debug.window_snapshot)")
    ap.add_argument("--island-lifecycle", action="store_true",
                    help="with --surface-shots and --notes: check that each update page exists only while its card "
                         "shows (debug.update_surfaces state): the Updated card's page at launch and none after its x, "
                         "no highlights page before staging, the highlights page drawn (the popover opens only with "
                         "a measured page) and 3 staged items (the updater's data) once staged, the Updated card's "
                         "page drawn after the restart")
    ap.add_argument("--changelog-shots", action="store_true",
                    help="with --surface-shots and --notes: after each surface capture, capture the card at the "
                         "narrow sidebar width and the What's New page its button opens, light and dark (cx-7rone)")
    ap.add_argument("--second-hop", action="store_true",
                    help="after the relaunch, publish a v3 and update the relaunched build again")
    ap.add_argument("--feed-latency-ms", type=int, default=0,
                    help="the appcast answers after this many ms (a feed on a real network); the timeline then "
                         "counts the feed reads the install click waited on (click_feed_reads)")
    ap.add_argument("--click-at-stage", action="store_true",
                    help="click the moment the update stages, not after the staging work (the rollback keep) ends")
    ap.add_argument("--rollback", action="store_true",
                    help="after the update relaunched, go back to the build it left (updates.rollback, the path the "
                         "update card's Go back and the menu's Roll Back take) and time it: click to the old build's "
                         "first window, with each step (revert.* marks)")
    ap.add_argument("--rollback-twice", action="store_true",
                    help="with --rollback: go back once more, and record which build that picks (it must not go "
                         "forward to the build just left)")
    ap.add_argument("--click-delay", type=float, default=0,
                    help="with --click-at-stage: click this many seconds after the update staged (a person who "
                         "installs right away; Leo's NIGHTLY: 3)")
    ap.add_argument("--push", action="store_true",
                    help="start the update with a simulated release push (debug.updater push: the NIGHTLY path) "
                         "instead of Check for Updates; with automatic downloads it must stage with no click")
    ap.add_argument("--delta", action="store_true",
                    help="also list a Sparkle delta from v1 to v2 and fail unless the update downloaded the delta, "
                         "never the full archive")
    ap.add_argument("--binary-delta", help="Sparkle's BinaryDelta for --delta (default: Sparkle 2.8.1's, checksum checked)")
    ap.add_argument("--scenario", choices=SCENARIOS,
                    help="the palette's Attempt Update: up-to-date (the feed offers v1 itself) -> the up to date card; "
                         "update -> checking or downloading, then the staged update card (Restart to Update); "
                         "staged (a check stages first) -> Check for Updates keeps the staged card, then Attempt "
                         "Update installs and relaunches; feed-error (no appcast) -> the check failed card; "
                         "download-error (the archive is missing) -> the check failed card and the failure sheet "
                         "content with Download Manually")
    a = ap.parse_args()
    if not 1 <= a.agent_count <= 32:
        ap.error("--agent-count takes 1 to 32")
    # Up to 64 terminals: an update must keep a heavy session (50+ terminals) on one holder.
    if not 1 <= a.terminal_count <= 64:
        ap.error("--terminal-count takes 1 to 64")
    if not a.sessions and (a.agent_count != 1 or a.terminal_count != 1 or a.unplaced_count):
        ap.error("session counts need --sessions")
    if not 0 <= a.unplaced_count <= 32:
        ap.error("--unplaced-count takes 0 to 32")
    if a.unplaced_return < 0:
        a.unplaced_return = a.unplaced_count
    if a.unplaced_return > a.unplaced_count:
        ap.error("--unplaced-return cannot be more than --unplaced-count")
    if a.v2_app:
        if not os.path.isdir(a.v2_app):
            ap.error(f"--v2-app {a.v2_app} is not an app")
        if os.path.basename(a.v2_app.rstrip("/")) != os.path.basename(a.app.rstrip("/")):
            ap.error("--v2-app must have the name of --app (one tag, one bundle id)")
    # Another build's daemons: the handoff is the builds' own, no stamp to patch.
    stamp_handoff, a.handoff = a.handoff and not a.v2_app, a.handoff or bool(a.v2_app)
    if a.island_lifecycle and not (a.surface_shots and a.notes):
        ap.error("--island-lifecycle needs --surface-shots and --notes")
    if a.changelog_shots and not (a.surface_shots and a.notes):
        ap.error("--changelog-shots needs --surface-shots and --notes")

    if a.port == 0:
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        a.port = probe.getsockname()[1]
        probe.close()
    out = os.path.abspath(a.out)
    work = os.path.join(out, "work")
    if os.path.exists(work):
        shutil.rmtree(work)
    keys, feed = os.path.join(work, "keys"), os.path.join(work, "feed")
    for d in (keys, feed, os.path.join(work, "v1"), os.path.join(work, "v2"), os.path.join(work, "cwd")):
        os.makedirs(d)
    marks_path = os.path.join(work, "marks.ndjson")
    name = os.path.basename(a.app.rstrip("/"))
    v1, v2 = os.path.join(work, "v1", name), os.path.join(work, "v2", name)
    feed_url = f"http://127.0.0.1:{a.port}/appcast.xml"
    sock = f"/tmp/cmux-debug-{a.tag}.sock"
    server = app = None
    owned_apps = {}
    owned = Owned(TagTeardown._table)
    def remember_app(pid):
        row = TagTeardown._table().get(pid)
        if row and any(teardown.in_bundle(row[2]) for teardown in teardowns):
            owned_apps[pid] = row[1:]  # start time and command; the Sparkle parent may exit
    def remember_tag():
        # One TagTeardown per copy for the whole run: each remember() records the daemons and state roots that run
        # now, so a cancellation after the old daemons exited still finds their hosts and holders.
        for teardown in teardowns:
            if os.path.isdir(teardown.app):
                teardown.remember()
    result = {"tag": a.tag, "app": name}
    slug = "-".join(filter(None, "".join(c if c.isalnum() else " " for c in a.tag.lower()).split()))
    acp_home = os.path.join(os.environ["HOME"], ".acpmux/builds", "com.cmuxterm.app.debug." + re.sub(r"[^a-z0-9]+", ".", slug.lower()).strip("."))
    terminals, agents, unplaced = [], [], []
    teardowns = [TagTeardown(copy, acpmux_home=acp_home, acpmux_socket=os.path.join(acp_home, "acpmux.sock"), log=log)
                 for copy in (v1, v2)]
    try:
        # A CI timeout or cancellation must enter the same ownership-scoped teardown (the finally below, with these
        # same instances).
        teardowns[0].install()
        public_key = run(["swift", os.path.join(HERE, "keys.swift"), "generate", keys])
        run(["/usr/bin/ditto", a.app, v1])
        run(["/usr/bin/ditto", a.v2_app or a.app, v2])
        if a.v2_app:
            result["v1_commit"], result["v2_commit"] = bundle_commit(v1), bundle_commit(v2)
            log("builds", result["v1_commit"], "->", result["v2_commit"])
            if result["v1_commit"] == result["v2_commit"]:
                daemon = "Contents/Resources/bin/cmux-tui"
                if same_file(os.path.join(v1, daemon), os.path.join(v2, daemon)):
                    raise SystemExit("--v2-app is the same build as --app")
                # Another daemon under the same build stamp (a dev builder stamps its source tree, not the
                # commit): stamp v2's daemons apart, so the update takes the handoff a nightly update takes.
                log("v2's daemon differs under the same build stamp; stamping it apart")
                stamp_handoff = True
        if stamp_handoff:
            commit = bundle_commit(v2)
            bin2 = os.path.join(v2, "Contents/Resources/bin")
            result["handoff_patch"] = {name: patch_build_stamp(os.path.join(bin2, name), commit) for name in ("cmux-tui", "acpmux")}
            log("v2 daemons stamped", json.dumps(result["handoff_patch"]))
        if a.sessions:
            fake = os.path.abspath(os.path.join(HERE, "../../../cmux-tui/crates/acpmux/tests/fake_agent.py"))
            for i in range(a.agent_count):
                directory = os.path.join(work, f"agent-{i + 1}")
                os.makedirs(directory)
                agents.append(Agent(acp_home, fake, directory, log, configure=i == 0))
            for i in range(a.terminal_count):
                directory = os.path.join(work, f"terminal-{i + 1}")
                os.makedirs(directory)
                terminals.append(Terminal(v1, directory, log, f"cmux-app-{slug}"))
            for i in range(a.unplaced_count):
                directory = os.path.join(work, f"unplaced-{i + 1}")
                os.makedirs(directory)
                unplaced.append(UnplacedTerminal(v1, directory, log, f"cmux-app-{slug}", returns=i < a.unplaced_return))
        harness = {"feed": feed_url, "marks": marks_path}
        base = int(time.time())
        v1_harness = dict(harness)
        if a.sparkle_auto:
            v1_harness["background"] = True
        if a.notes:
            v1_harness["contentKey"] = public_key
        i1 = plist_set(v1, {"SUPublicEDKey": public_key, "CFBundleVersion": str(base)}, v1_harness)
        # The updater log (UpdateLogFile): only what this run appends is read back (the launch pre-warm's lines).
        updater_log = os.path.join(os.environ["HOME"], "Library/Logs/cmux-next", i1["CFBundleIdentifier"] + "-updater.log")
        updater_log_start = os.path.getsize(updater_log) if os.path.exists(updater_log) else 0
        v2_extra = {}
        if a.required_update:
            # v2 is a newer version, which v1's organization requires.
            with open(os.path.join(v2, "Contents/Info.plist"), "rb") as f:
                short = plistlib.load(f).get("CFBundleShortVersionString", "0.0.0")
            parts = (short.split("-")[0].split(".") + ["0", "0"])[:3]
            v2_extra["CFBundleShortVersionString"] = ".".join(parts[:2] + [str(int(parts[2]) + 1)])
        i2 = plist_set(v2, {"SUPublicEDKey": public_key, "CFBundleVersion": str(base + 1), **v2_extra}, harness)
        result.update(v1_build=i1["CFBundleVersion"], v2_build=i2["CFBundleVersion"], bundle_id=i1.get("CFBundleIdentifier"))
        archive = os.path.join(feed, "update.zip")
        run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", v2, archive])
        signature = run(["swift", os.path.join(HERE, "keys.swift"), "sign", keys, archive])
        length = os.path.getsize(archive)
        short = i2.get("CFBundleShortVersionString", "0")
        deltas = ""
        if a.delta:
            # The nightly's delta: v1's tree to v2's, made by the same Sparkle release, signed like the archive.
            delta = os.path.join(feed, "update.delta")
            started = time.monotonic()
            run([binary_delta_tool(a.binary_delta, work), "create", v1, v2, delta])
            delta_signature = run(["swift", os.path.join(HERE, "keys.swift"), "sign", keys, delta])
            result["delta"] = {"bytes": os.path.getsize(delta), "archive_bytes": length,
                               "create_s": round(time.monotonic() - started, 1)}
            log("delta", json.dumps(result["delta"]))
            deltas = f"""
      <sparkle:deltas>
        <enclosure url="http://127.0.0.1:{a.port}/update.delta" sparkle:deltaFrom="{i1['CFBundleVersion']}" length="{os.path.getsize(delta)}" type="application/octet-stream" sparkle:edSignature="{delta_signature}"/>
      </sparkle:deltas>"""
        appcast = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>update harness</title>
    <item>
      <title>{short} ({i2['CFBundleVersion']})</title>
      <pubDate>{time.strftime('%a, %d %b %Y %H:%M:%S +0000', time.gmtime())}</pubDate>
      <sparkle:version>{i2['CFBundleVersion']}</sparkle:version>
      <sparkle:shortVersionString>{short}</sparkle:shortVersionString>
      <description><![CDATA[New: the update harness relaunch]]></description>{deltas}
      <enclosure url="http://127.0.0.1:{a.port}/{'missing.zip' if a.scenario == 'attempt-download-error' else 'update.zip'}" length="{length}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
    </item>
  </channel>
</rss>
"""
        if a.scenario == "attempt-up-to-date":
            # The feed's newest item is the running build: nothing to update to.
            appcast = appcast.replace(f"<sparkle:version>{i2['CFBundleVersion']}</sparkle:version>",
                                      f"<sparkle:version>{i1['CFBundleVersion']}</sparkle:version>")
        pushed_appcast = None
        if a.push:
            # Until the push, the feed offers v1 itself: the launch check finds nothing, so only the push can.
            pushed_appcast = appcast
            appcast = appcast.replace(f"<sparkle:version>{i2['CFBundleVersion']}</sparkle:version>",
                                      f"<sparkle:version>{i1['CFBundleVersion']}</sparkle:version>")
        if a.scenario != "attempt-feed-error":
            with open(os.path.join(feed, "appcast.xml"), "w") as f:
                f.write(appcast)
        if a.notes:
            write_notes(feed, keys, i2, log)
        feed_reads = os.path.join(out, "feed-reads.ndjson")
        if a.feed_latency_ms or a.push:
            serve = [sys.executable, "-I", os.path.join(HERE, "slow_feed.py"), str(a.port), feed, str(a.feed_latency_ms), feed_reads]
        else:
            serve = [sys.executable, "-m", "http.server", str(a.port), "--bind", "127.0.0.1", "--directory", feed]
        server = subprocess.Popen(serve, stdout=open(os.path.join(out, "server.log"), "w"), stderr=subprocess.STDOUT,
                                  stdin=subprocess.DEVNULL)
        marks = Marks(marks_path)
        if os.path.exists(sock):
            os.unlink(sock)
        home = os.environ["HOME"]
        env = {"HOME": home, "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
               "SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1",
               "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_DEV_BACKEND_MODE": "local"}
        if a.sessions:
            # A tagged DEV build's reaper (DevBuildReaper) ends every process of the bundle, its terminal holder and
            # shells too, once the app exits; a shipped build has none. Off for v1, so the update is the only thing
            # that can end a session (teardown still ends everything at the end).
            env["CMUX_DEV_KEEP_HELPERS"] = "1"
        if a.feed_latency_ms:
            # The app's own feed reads (the install click's, the read ahead) go to the loopback feed
            # too, not only Sparkle's: the pinned test feed (`UpdaterService.restorePinnedTestFeed`),
            # removed in `finally`. Without it they read the baked public feed, which the slow feed
            # never delays.
            subprocess.run(["defaults", "write", i1["CFBundleIdentifier"], "cmux.next.updates.testFeedURL", feed_url], check=True)
            result["pinned_test_feed"] = feed_url
        if a.surface_shots:
            # v1 opens as if it had just updated from an older build: its "cmux Updated!" card shows
            # at launch, so both appearances are captured with this config (the relaunched app
            # starts without the harness environment).
            record_dir = os.path.join(os.environ["HOME"], "Library/Application Support/cmux-next", i1["CFBundleIdentifier"])
            os.makedirs(record_dir, exist_ok=True)
            with open(os.path.join(record_dir, "last-update.json"), "w") as f:
                json.dump({"fromVersion": "0.64.0", "fromBuild": str(base - 1), "toVersion": i1.get("CFBundleShortVersionString", "0"),
                           "toBuild": i1["CFBundleVersion"], "stagedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                           "changelog": {"version": i1.get("CFBundleShortVersionString", "0"), "lines": ["New: Highlights before you restart"]},
                           "highlights": {"version": i1.get("CFBundleShortVersionString", "0"), "build": i1["CFBundleVersion"],
                                          "fromVersion": "0.64.0", "fromBuild": str(base - 1), "source": "whatsNew", "language": "en",
                                          "date": time.strftime("%Y-%m-%d", time.gmtime()), "moreCount": 2,
                                          "changelog": {"from": "0.64.0", "to": i1.get("CFBundleShortVersionString", "0")},
                                          "items": [{"id": "a", "title": "Restart to Update is instant", "category": "new",
                                                     "summary": "The click answers in one frame."},
                                                    {"id": "b", "title": "Highlights before you restart", "category": "new"}]}}, f)
            # Light and dark captures follow debug.appearance only with a theme for each.
            config = os.path.join(work, "cmux.json")
            with open(config, "w") as f:
                json.dump({"appearance": {"theme": "light:Builtin Light,dark:Builtin Dark"}}, f)
            env["CMUX_NEXT_CONFIG_FILE"] = config
        if a.required_update:
            config = os.path.join(work, "cmux.json")
            with open(config, "w") as f:
                json.dump({"updates": {"automatic": "notify"}}, f)
            managed = os.path.join(work, "managed.plist")
            with open(managed, "wb") as f:
                plistlib.dump({"MinimumVersion": i2["CFBundleShortVersionString"]}, f)
            env.update(CMUX_NEXT_CONFIG_FILE=config, CMUX_NEXT_MANAGED_PREFS_FILE=managed)
            result["required"] = {"from": i1.get("CFBundleShortVersionString"), "minimum": i2["CFBundleShortVersionString"]}
        elif a.downloads_off:
            config = env.get("CMUX_NEXT_CONFIG_FILE") or os.path.join(work, "cmux.json")
            settings = {}
            if os.path.exists(config):
                with open(config) as f:
                    settings = json.load(f)
            updates = settings.setdefault("updates", {})
            updates.pop("downloadAutomatically", None)
            updates["automatic"] = "notify"  # checks, then asks before it downloads (the base folded the toggle in here)
            with open(config, "w") as f:
                json.dump(settings, f)
            env["CMUX_NEXT_CONFIG_FILE"] = config
        binary = os.path.join(v1, "Contents/MacOS", i1["CFBundleExecutable"])
        arguments = ["-SUAutomaticallyUpdate", "YES"] if a.sparkle_auto else []
        if a.language:
            arguments += ["-AppleLanguages", f"({a.language})"]
        app = subprocess.Popen([binary, *arguments], env=env, cwd=os.path.join(work, "cwd"), stdin=subprocess.DEVNULL,
                               stdout=open(os.path.join(out, "v1.log"), "w"), stderr=subprocess.STDOUT, start_new_session=True)
        v1_pid = app.pid
        remember_app(v1_pid)
        remember_tag()
        result["v1_pid"] = v1_pid
        log("v1 pid", v1_pid, "build", i1["CFBundleVersion"])
        if not marks.wait(lambda rows: first(rows, "launch.first_window_frame_committed", pid=v1_pid), 120):
            raise SystemExit("v1 showed no window")
        if not wait_socket(sock, 60):
            raise SystemExit(f"v1's control socket {sock} did not open")
        if a.surface_shots:
            result["v1_last_highlights"] = rpc(sock, "updates.highlights", {"last": True}).get("result")
            main_window_settled(sock, out, "the Updated card's page loaded at its height")
            result["v1_updated_shots"] = surface_shots(sock, out, "v1-updated", log, popover=False)
        if a.island_lifecycle:
            # Launch: the Updated card's page only. A launch check may stage the update already, so
            # the highlights page must follow the card, not be absent.
            state = island_state(sock)
            island_check(result, "v1-launch", state, updatedCard="true", updatedPage="true", highlights=state.get("card"))
            rpc(sock, "debug.update_surfaces", {"action": "dismiss-updated"})
            deadline = time.monotonic() + 5
            while island_state(sock).get("updatedCard") == "true" and time.monotonic() < deadline:
                time.sleep(0.2)  # the sidebar applies the dismissal on its next model pass
            state = island_state(sock)
            idle = state.get("card") == "false"
            island_check(result, "v1-after-dismiss", state, updatedCard="false", updatedPage="false",
                         highlights=state.get("card"), **({"sidebarWebViews": 0} if idle else {}))
            result["island_lifecycle"]["v1-after-dismiss"]["idle"] = idle
            log("island lifecycle", json.dumps(result["island_lifecycle"]))
        if not first(marks.read(), "updater_created", pid=v1_pid):
            raise SystemExit("v1 did not start the harness updater (is it a DEBUG build with the harness keys?)")
        if a.scenario and a.scenario != "attempt-staged":
            run_attempt_scenario(a, sock, marks, v1_pid, result)
            return
        # Sparkle's launch check may already run; an explicit check makes the run deterministic.
        if a.push:
            # The release push a NIGHTLY gets when a build publishes, simulated: the launch check has read the
            # feed (v1 only, nothing found), the feed now lists v2, and the push reads it; the found build
            # must download by itself, as a scheduled read's does.
            deadline = time.monotonic() + 60
            while not read_feed_reads(feed_reads):
                if time.monotonic() > deadline:
                    raise SystemExit("v1's launch check never read the feed")
                time.sleep(0.2)  # sleep-ok: bounded wait for the loopback feed's first read
            wait_stable(lambda: len(read_feed_reads(feed_reads)), "the launch check's feed reads", timeout=30, interval=0.5, reads=4)
            with open(os.path.join(feed, "appcast.xml"), "w") as f:
                f.write(pushed_appcast)
            deadline = time.monotonic() + 30
            while True:
                reply = rpc(sock, "debug.updater", {"action": "push", "build": i2["CFBundleVersion"]})
                if (reply.get("result") or {}).get("pushed") is True:
                    break
                # The control methods register as the app finishes launching.
                if time.monotonic() > deadline or (reply.get("error") or {}).get("code") != "method_not_found":
                    raise SystemExit(f"the simulated push failed: {json.dumps(reply)[:400]}")
                time.sleep(0.5)  # sleep-ok: bounded retry until the control method registers
            result["push_reads_before"] = len(read_feed_reads(feed_reads))
            log("push", json.dumps(reply)[:200])
        elif not a.sparkle_auto:
            log("check", json.dumps(rpc(sock, "action.run", {"id": CHECK_ACTION}))[:200])
        # With automatic downloads (the default) the update stages with no click; with --downloads-off
        # the check stops on the update-found step.
        ends = ["phase.ready", "phase.note", "phase.available"]
        staged = marks.wait(lambda rows: next((first(rows, end, pid=v1_pid) for end in ends if first(rows, end, pid=v1_pid)), None),
                            a.stage_timeout)
        if a.required_update:
            # Staged with automatic downloads off: only the requirement could download it.
            result["required"]["staged_without_click"] = bool(staged and staged["name"] == "phase.ready")
            result["required"]["phases"] = [r["name"] for r in marks.read() if r["pid"] == v1_pid and r["name"].startswith("phase.")]
            log("required update", json.dumps(result["required"]))
        # The host's own cmux settings may opt into automatic downloads (a shared capture Mac's
        # ~/.config/cmux, another lane's): then staging straight to ready is right, not a skip.
        auto_downloads = bool((rpc(sock, "updates.status").get("result") or {}).get("automatic_downloads"))
        result["automatic_downloads"] = auto_downloads
        if not a.required_update and not a.sparkle_auto and auto_downloads and a.scenario is None:
            # The default: one click. The found update downloads and stages by itself (no Update
            # step), and the staged update waits for Restart to Update, the only click.
            if not staged or staged["name"] != "phase.ready":
                raise SystemExit(f"the update did not stage without a click: {staged and staged['name']}; "
                                 f"{json.dumps(rpc(sock, 'updates.status'))[:1500]}")
            rows = marks.read()
            result["one_click"] = {"clicks_before_stage": [r["name"] for r in rows if r["pid"] == v1_pid
                                                           and r["name"] in ("download_clicked", "install_clicked")],
                                   "phases": [r["name"] for r in rows if r["pid"] == v1_pid and r["name"].startswith("phase.")]}
            if result["one_click"]["clicks_before_stage"] or "phase.available" in result["one_click"]["phases"]:
                raise SystemExit(f"the update asked before staging: {json.dumps(result['one_click'])}")
            relaunched = wait_exit(v1_pid, 0 if a.click_at_stage else 5) is not None
            if relaunched or first(marks.read(), "install_started", pid=v1_pid):
                raise SystemExit("the staged update installed or relaunched before Restart to Update")
            log("one click: staged with no click", json.dumps(result["one_click"]))
        if not a.required_update and not a.sparkle_auto and not auto_downloads:
            # Automatic downloads off (--downloads-off, or this host's own settings): the check must stop on the
            # update-found step. Anything else (straight to staged) skipped the first ask.
            if not staged or staged["name"] != "phase.available":
                raise SystemExit(f"the check did not stop on the update-found step: {staged and staged['name']}")
            result["asked"] = answer_found_step(a, sock, marks, v1_pid)
            staged = result["asked"]["staged"]
        if not staged or staged["name"] != "phase.ready":
            status = rpc(sock, "updates.status")
            raise SystemExit(f"no staged update: {json.dumps(status)[:1500]}")
        log("staged")
        if a.delta:
            # Incremental: the staged update came from the delta, and the full archive was never read.
            paths = [p.split("?")[0] for p in served_paths(os.path.join(out, "server.log"))]
            result["delta"]["downloaded"] = [p for p in paths if p.endswith((".delta", ".zip"))]
            log("delta downloads", json.dumps(result["delta"]["downloaded"]))
            if "/update.delta" not in paths or "/update.zip" in paths:
                raise SystemExit(f"the update did not come from the delta: {json.dumps(result['delta'])}")
        if not a.click_at_stage:
            # A person clicks seconds or hours after the card appears; the staging work is done by then.
            kept = marks.wait(lambda rows: first(rows, "keep_previous_end", pid=v1_pid), 120)
            log("staging work done" if kept else "staging work still running after 120 s; clicking anyway")
        elif a.click_delay:
            # A person who installs right away (Leo's NIGHTLY: staged 22:07:57Z, clicked 22:08:00Z).
            wait_until = staged["unix_ms"] / 1000 + a.click_delay
            time.sleep(max(0.0, wait_until - time.time()))  # sleep-ok: the simulated person's delay before the click
            log(f"clicking {a.click_delay} s after the update staged")
        if a.notes:
            # The notes load after staging (one fetch, verified); read until they count, 10 s at most.
            deadline = time.monotonic() + 10
            while True:
                highlights = rpc(sock, "updates.highlights").get("result")
                if (highlights or {}).get("source") == "whatsNew" or time.monotonic() > deadline:
                    break
                time.sleep(0.5)
            result["highlights"] = highlights
            log("highlights", json.dumps(highlights, ensure_ascii=False)[:2000])
        if a.surface_shots:
            result["ready_shots"] = surface_shots(sock, out, "ready", log, popover=True)
        if a.island_lifecycle:
            items = len((result.get("highlights") or {}).get("items") or [])
            shown = result["ready_shots"].get("ready-light-popover-shown", {})
            island_check(result, "v1-staged", dict(island_state(sock), items=items, popoverShown=shown.get("shown")),
                         card="true", highlights="true", items=3, popoverShown="true")
        if a.changelog_shots:
            result["ready_changelog_shots"] = changelog_shots(sock, out, "ready", log, "open-changes", popover=True)
        if terminals:
            for terminal in terminals:
                terminal.start(v1)
                owned.add(terminal.pid)
            for terminal in unplaced:
                terminal.start(v1)
                owned.add(terminal.pid)
            remember_tag()  # the tag's cmux-tui daemon runs the counters' terminals
            for agent in agents:
                agent.start()
                owned.add(agent.harness_pid)
                owned.add(agent.host_before.get("host_pid"))
            remember_tag()
            result["busy_before_install"] = {
                "agents": [{"session": agent.session, "host": agent.identity(), "daemon": agent.daemon_pid,
                            "turn_results": sum(e.get("kind") == "turn_result" for e in agent.events())}
                           for agent in agents],
                "commands": [{"terminal": terminal.term, "pid": terminal.pid} for terminal in terminals],
            }
            if any(row["turn_results"] or not row["host"]["harness_pid"]
                   or not sessions_alive(row["host"]["harness_pid"])
                   for row in result["busy_before_install"]["agents"]):
                raise SystemExit("an agent turn is not running before the install")
            if any(not terminal.pid or not sessions_alive(terminal.pid) for terminal in terminals):
                raise SystemExit("a terminal counter is not running before the install")
            if unplaced:
                # Past the reap grace with no tab: only the attach stream keeps each one, as the app keeps an agent's.
                time.sleep(a.unplaced_age)
                gone = [terminal.term for terminal in unplaced if not terminal.running_unplaced()]
                result["unplaced_before_install"] = {"count": len(unplaced), "returning": a.unplaced_return,
                                                     "age_s": a.unplaced_age, "ended_before_install": gone}
                log("unplaced before install", json.dumps(result["unplaced_before_install"]))
                if gone:
                    raise SystemExit(f"{len(gone)} unplaced terminals ended before the install: the attach did not keep them")
            result["ptys_before_install"] = pty_holders(i1["CFBundleIdentifier"])
            print("PTYS-BEFORE " + json.dumps(result["ptys_before_install"]), flush=True)
            result["busy_snapshot"] = rpc(sock, "debug.window_snapshot", {"path": os.path.join(out, "busy-before-install.png")})
            log("busy before install", json.dumps(result["busy_before_install"]))
        if a.readonly_install:
            os.chmod(os.path.dirname(v1), 0o555)
        if a.break_staged:
            staged_dir = os.path.join(os.environ["HOME"], "Library/Caches", i1["CFBundleIdentifier"],
                                      "org.sparkle-project.Sparkle/Installation")
            result["broken_staged"] = os.listdir(staged_dir) if os.path.isdir(staged_dir) else []
            shutil.rmtree(staged_dir, ignore_errors=True)
        if a.scenario == "attempt-staged":
            # Check for Updates while the update waits: the staged card stays (Sparkle skips the check).
            log("check while staged", json.dumps(rpc(sock, "action.run", {"id": CHECK_ACTION}))[:200])
            status = rpc(sock, "updates.status").get("result") or {}
            answered = any("check while an update waits" in line for line in status.get("log") or [])
            result["staged_check"] = {"badge": status.get("badge"), "card": status.get("card"), "answered_by_staged": answered,
                                      "card_marks": card_marks(marks.read(), v1_pid)}
            log("staged check", json.dumps(result["staged_check"]))
            if not status.get("badge") or not answered:
                raise SystemExit("a check while the update waits did not keep the staged update card")
        install_action = ATTEMPT_ACTION if a.scenario == "attempt-staged" else INSTALL_ACTION
        if ("asked" in result or "one_click" in result) and a.scenario is None:
            # The answer to the ready step: the Update Ready card's Restart to Update.
            install_action = "debug.updater press restart"
        result["install_action"] = install_action
        for terminal in unplaced:
            threading.Thread(target=terminal.follow_update, args=(v1, a.unplaced_return_delay), daemon=True).start()
        t_send = time.time()
        if install_action == "debug.updater press restart":
            reply = rpc(sock, "debug.updater", {"action": "press", "button": "restart"})
        else:
            reply = rpc(sock, "action.run", {"id": install_action})
        t_reply = time.time()
        log("install", json.dumps(reply)[:200])
        if a.break_staged or a.readonly_install:
            sheet = marks.wait(lambda rows: first(rows, "failure_content.*", pid=v1_pid), 60)
            # A moment for the sheet to open after the failure state (it opens in the same turn).
            presented = marks.wait(lambda rows: first(rows, "failure_sheet_presented", pid=v1_pid), 5)
            result["break_staged"] = {"failure_content": sheet and sheet["name"], "sheet_presented": bool(presented),
                                          "seconds_after_click": sheet and round(sheet["unix_ms"] / 1000 - t_send, 1),
                                          "app_still_running": sessions_alive(v1_pid),
                                       "status": rpc(sock, "updates.status") if sessions_alive(v1_pid) else None}
            log("break staged", json.dumps(result["break_staged"])[:2000])
            if not (sheet and presented and "downloadManually" in sheet["name"]):
                raise SystemExit("the failed install did not open a failure sheet with Download Manually")
            return
        t_exit = wait_exit(v1_pid, 60)
        if t_exit is None:
            # The click did nothing visible to the process: record what the updater says, then try
            # the way out a person has (Quit; Sparkle installs a staged update when the app quits).
            result["click"] = "no exit within 60 s"
            result["status_after_click"] = rpc(sock, "updates.status")
            log("CLICK DID NOTHING", json.dumps(result["status_after_click"])[:3000])
            log("quit", json.dumps(rpc(sock, "action.run", {"id": "quitKeepSessions"}))[:200])
            result["quit_exit"] = wait_exit(v1_pid, 60) is not None
            def installed(_):
                try:
                    with open(os.path.join(v1, "Contents/Info.plist"), "rb") as f:
                        build = plistlib.load(f)["CFBundleVersion"]
                except (OSError, ValueError, KeyError):
                    return None
                return build if build == i2["CFBundleVersion"] else None
            # The installer swaps the bundle after the app exits.
            result["installed_build_after_quit"] = wait_path(os.path.dirname(v1), installed, 60) or "unchanged"
            log("after quit", result["quit_exit"], result["installed_build_after_quit"])
            raise SystemExit("the install click did nothing")
        result["click"] = "exited"
        app.wait(5)
        restored = marks.wait(lambda rows: all(first(rows, m, not_pid=v1_pid) for m in RESTORED_MARKS[:2]) and rows,
                              a.relaunch_timeout)
        if not restored:
            raise SystemExit("the relaunched app showed no window")
        # The later launch marks arrive within a few seconds; read what came.
        marks.wait(lambda rows: all(first(rows, m, not_pid=v1_pid) for m in RESTORED_MARKS), 20)
        # Home's first page (launch.home.first_page): the post-update launch's own end, when Home is the page it opens.
        marks.wait(lambda rows: first(rows, "launch.home.first_page", not_pid=v1_pid), 20)
        rows = marks.read()
        click = first(rows, "install_clicked", pid=v1_pid)["unix_ms"]
        # The relaunched app: the process whose window drew first after the click. The first row of any
        # other pid was a helper's or an earlier launch's, and every click_to_v2 mark read null (ask-ad4a68e740).
        v2_pid = next((r["pid"] for r in rows if r["pid"] != v1_pid and r["unix_ms"] >= click
                      and r["name"] == RESTORED_MARKS[0]), None)
        if v2_pid is None:
            raise SystemExit("no process drew a window after the click")
        remember_app(v2_pid)
        remember_tag()
        result["v2_pid"] = v2_pid
        with open(os.path.join(v1, "Contents/Info.plist"), "rb") as f:
            result["installed_build"] = plistlib.load(f)["CFBundleVersion"]
        if a.handoff:
            handed = marks.wait(lambda rows: first(rows, "launch.daemon_version_handoff", not_pid=v1_pid), 60)
            result["daemon_handoff_mark"] = bool(handed)
        if terminals:
            relaunched = first(rows, "launch.first_window_frame_committed", not_pid=v1_pid)["unix_ms"] / 1000
            # Capture the relaunched app while every agent is still blocked on its FIFO.
            wait_socket(sock, 30)
            result["busy_relaunched_snapshot"] = rpc(sock, "debug.window_snapshot",
                {"path": os.path.join(out, "busy-after-relaunch.png")})
            result["terminal_survivals"] = [terminal.check(v1, click / 1000, relaunched, handoff=a.handoff)
                                            for terminal in terminals]
            remember_tag()  # the relaunched daemons run now
            # The holder outlives the update: the same pid, as many PTYs as before the click.
            result["ptys_after_relaunch"] = pty_holders(i1["CFBundleIdentifier"])
            print("PTYS-AFTER " + json.dumps(result["ptys_after_relaunch"]), flush=True)
            before = {(r["pid"], r["ptys"]) for r in result["ptys_before_install"]}
            result["ptys_unchanged"] = bool(before) and before == {(r["pid"], r["ptys"]) for r in result["ptys_after_relaunch"]}
            result["agent_survivals"] = [agent.check(handoff=a.handoff) for agent in agents]
            # Keep the original single-session keys for existing receipt consumers.
            result["terminal_survival"] = result["terminal_survivals"][0]
            result["agent_survival"] = result["agent_survivals"][0]
            terminal_ok = all(terminal_survived(r, a.handoff) for r in result["terminal_survivals"])
            if unplaced:
                rows_unplaced = [terminal.check_unplaced(a.unplaced_settle) for terminal in unplaced]
                returning = [r for r in rows_unplaced if r["returns"]]
                abandoned = [r for r in rows_unplaced if not r["returns"]]
                result["unplaced_survivals"] = rows_unplaced
                result["unplaced_summary"] = {
                    "returning": len(returning), "returning_kept": sum(unplaced_survived(r) for r in returning),
                    "abandoned": len(abandoned), "abandoned_ended": sum(unplaced_survived(r) for r in abandoned),
                    "returning_ended_after_s": sorted(r["ended_after_s"] for r in returning if r["ended_after_s"] is not None),
                    "abandoned_ended_after_s": sorted(r["ended_after_s"] for r in abandoned if r["ended_after_s"] is not None),
                    "return_delay_s": a.unplaced_return_delay, "settle_s": a.unplaced_settle,
                }
                # One line a fleet step's log keeps, whatever the run's status.
                print("UNPLACED " + json.dumps(result["unplaced_summary"]), flush=True)
                terminal_ok = terminal_ok and all(unplaced_survived(r) for r in rows_unplaced)
            agent_ok = all(r["harness_alive_after_swap"] and r["same_host"] and r["transcript_prefix_preserved"]
                           and r["gate_released"] and r["turn_results"] == 1 and r["turn_status"] == "completed"
                           and not r["outcome_unknown"]
                           and r["before_gate_chunks"] == 1 and r["after_gate_chunks"] == 1
                           # Since #40826 the update's quit hands acpmux to the new build (AcpmuxUpdateHandoff):
                           # the daemon may change; the agent's host and harness are what must survive.
                           and (r["host_adopted"] if a.handoff else (r["daemon_before"] == r["daemon_after"] or r["same_host"]))
                           for r in result["agent_survivals"])
            result["session_survival_passed"] = terminal_ok and agent_ok
            log("session survival", json.dumps({k: result[k] for k in
                ("terminal_survivals", "agent_survivals", "session_survival_passed")}))
            if not result["session_survival_passed"]:
                raise SystemExit("sessions did not survive the update; inspect timeline.json")

        def at(name, pid):
            r = first(rows, name, pid=pid)
            return None if r is None else r["unix_ms"] - click

        timeline = {
            "click_unix_ms": click,  # the click's wall clock, for logs kept beside the marks (update-click-ab.sh frames=1)
            "socket_send_to_click_ms": click - t_send * 1000,
            "socket_reply_ms": (t_reply - t_send) * 1000,
            "click_to": {n: at(n, v1_pid) for n in ["install_started", "install_handed_to_sparkle", "phase.installing",
                                                     "feedback_state", "feedback_frame", "feedback_frame.stalled",
                                                     "feedback_frame_2", "feedback_frame_2.stalled",
                                                     "windows_*", "keep_previous_start", "keep_previous_end", "will_relaunch",
                                                     "main_window_closed.*", "main_window_closed.remaining_0", "will_terminate",
                                                     "prewarm_wait_start", "prewarm_wait_end.done", "prewarm_wait_end.partial"]},
            "click_to_v1_exit_ms": t_exit * 1000 - click,
            # How the click decided: from a read made before it (read_ahead) or by reading the feed (feed_read).
            "click_decided": next((r["name"].split(".", 1)[1] for r in rows if r["pid"] == v1_pid
                                   and r["name"].startswith("install_click.")), None),
            # Appcast reads (--feed-latency-ms) that started between the click and v1's exit: the click's own.
            "click_feed_reads": [round(r["start_ms"] - click) for r in read_feed_reads(feed_reads)
                                 if click <= r["start_ms"] <= t_exit * 1000] if a.feed_latency_ms else None,
            "click_to_v2": {n: at(n, v2_pid) for n in ["process_start", "updater_created"] + RESTORED_MARKS
                            + ["launch.home.first_page"]},
            # Every mark of v1 after the click (its quit steps) and of v2 to its first frame plus 10 s:
            # where the click-to-frame time went, without guessing names up front.
            "v1_after_click": {r["name"]: r["unix_ms"] - click for r in reversed(rows) if r["pid"] == v1_pid and r["unix_ms"] >= click},
            "v2_marks": {r["name"]: r["unix_ms"] - click for r in reversed(rows) if r["pid"] == v2_pid
                         and r["unix_ms"] - click <= (at(RESTORED_MARKS[0], v2_pid) or 0) + 10_000},
        }
        try:
            with open(updater_log, "rb") as f:
                f.seek(updater_log_start)
                appended = f.read().decode("utf-8", "replace").splitlines()
        except OSError:
            appended = []
        result["prewarm_log"] = [line for line in appended if "launch pre-warm" in line]
        result["timeline"] = timeline
        result["rows"] = rows
        result["v2_marks"] = sorted({r["name"] for r in rows if r["pid"] == v2_pid and not r["name"].startswith("launch.")})
        log(json.dumps(timeline, indent=1))
        # The detector: the person's clicks from the found update to the relaunch (the app's own
        # count, update_clicks_N at will_relaunch, and the click marks). One is the contract.
        clicks = [r["name"] for r in rows if r["pid"] == v1_pid and r["name"] in ("download_clicked", "install_clicked")]
        counted = next((int(r["name"].rsplit("_", 1)[1]) for r in rows
                        if r["pid"] == v1_pid and r["name"].startswith("update_clicks_")), None)
        result["update_clicks"] = {"marks": clicks, "app_count": counted}
        log("update clicks", json.dumps(result["update_clicks"]))
        if "one_click" in result and (len(clicks) != 1 or counted != 1):
            raise SystemExit(f"the update needed {counted if counted is not None else len(clicks)} clicks, not one: {clicks}")
        # The relaunched app as the user sees it, and what its updater says.
        try:
            wait_socket(sock, 30)
            shot = os.path.join(out, "v2-window.png")
            result["v2_snapshot"] = rpc(sock, "debug.window_snapshot", {"path": shot}, timeout=30)
            result["v2_status"] = rpc(sock, "updates.status")
            if a.surface_shots:
                result["v2_last_highlights"] = rpc(sock, "updates.highlights", {"last": True}).get("result")
                result["updated_shots"] = surface_shots(sock, out, "updated", log, popover=False)
            if a.island_lifecycle:
                state = island_state(sock)
                island_check(result, "v2-updated", dict(state, drawn=float(state.get("updatedHeight", "0")) > 0),
                             updatedCard="true", updatedPage="true", drawn=True)
            # After the lifecycle check: "See What's New" marks the update seen, so the card goes.
            if a.changelog_shots:
                result["updated_changelog_shots"] = changelog_shots(sock, out, "updated", log, "open-whats-new", popover=False)
        except OSError as error:
            result["v2_socket_error"] = str(error)
        if a.rollback:
            result["rollback"] = rollback_hop(a, marks, sock, v1, (v1_pid, v2_pid), remember_app, remember_tag, log)
            if a.rollback_twice and result["rollback"].get("pid"):
                result["rollback_twice"] = rollback_hop(a, marks, sock, v1, (v1_pid, v2_pid, result["rollback"]["pid"]),
                                                        remember_app, remember_tag, log)
            log("rollback", json.dumps({k: v for k, v in result.items() if k.startswith("rollback")}, indent=1))
        if a.second_hop:
            result["second_hop"] = second_hop(a, work, feed, keys, name, public_key, harness, base, marks, sock, v1,
                                              (v1_pid, v2_pid), click_after_keep=not a.click_at_stage)
            remember_tag()
            log("second hop", json.dumps(result["second_hop"]))
    finally:
        if a.readonly_install and os.path.isdir(os.path.dirname(v1)):
            os.chmod(os.path.dirname(v1), 0o755)
        with open(os.path.join(out, "timeline.json"), "w") as f:
            json.dump(result, f, indent=1)
        for terminal in unplaced:
            terminal.stop_streams()
        for pid, identity in owned_apps.items():
            current = TagTeardown._table().get(pid)
            if current and current[1:] == identity:
                try:
                    os.kill(pid, signal.SIGTERM)
                    wait_exit(pid, 20)
                except ProcessLookupError:
                    pass
        # End the tag's sessions: acpmux (its agents with it), the cmux-tui session (its terminals
        # with it), then any process left inside the bundle copies, by exact pid.
        result["session_processes_left"] = end_tag(teardowns, owned, acp_home, a.sessions, log)
        if server:
            server.terminate()
            server.wait(10)
            server = None
        result["leftovers"] = [command[:200] for _, command in processes_under(work)]
        log("LEFTOVERS", result["leftovers"])
        with open(os.path.join(out, "timeline.json"), "w") as f:
            json.dump(result, f, indent=1)
        if server:
            server.terminate()
            server.wait(10)
        shutil.rmtree(keys, ignore_errors=True)
        if result.get("pinned_test_feed"):
            subprocess.run(["defaults", "delete", result["bundle_id"], "cmux.next.updates.testFeedURL"], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        # What's New's record for this tag (the old app writes it when the update stages).
        if result.get("bundle_id"):
            record = os.path.join(os.environ["HOME"], "Library/Application Support/cmux-next", result["bundle_id"], "last-update.json")
            if os.path.exists(record):
                with open(record) as f:
                    result["last_update_record_left"] = f.read()
                os.unlink(record)
            with open(os.path.join(out, "timeline.json"), "w") as f:
                json.dump(result, f, indent=1)
    if a.island_lifecycle:
        log("island lifecycle", json.dumps(result.get("island_lifecycle")))
        if result.get("island_failures") or len(result.get("island_lifecycle", {})) != 4:
            raise SystemExit(f"island lifecycle failed: {result.get('island_failures')}, "
                             f"phases {sorted(result.get('island_lifecycle', {}))} of 4")


if __name__ == "__main__":
    main()
