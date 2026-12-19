#!/usr/bin/env python3
"""scripts/live-code/live-mode.py: the parts that need no app build.

A fake control socket answers like a tagged app (system.identify, snapshot.get), so these check
the NIGHTLY refusal, the status line, the session comparison across a restart, the commit match,
the bundle swap's renames and the patch count from the live folder's log.

  python3 tests/test_live_mode.py
"""
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

# An applied patch asks the chat running these tests for a frame (scripts/cmux-next/live_frames.py): not here.
os.environ.pop("ACPMUX_SESSION_ID", None)
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("live_mode", ROOT / "scripts/live-code/live-mode.py")
live_mode = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(live_mode)


class FakeApp:
    """A unix socket answering one JSON line per connection from `answers` by method."""

    def __init__(self, path, answers):
        self.path, self.answers = path, answers
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(path)
        self.server.listen(8)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn:
                data = b""
                while not data.endswith(b"\n"):
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                request = json.loads(data)
                result = self.answers.get(request["method"], {})
                conn.sendall((json.dumps({"id": request["id"], "result": result}) + "\n").encode())

    def close(self):
        self.server.close()


def topology(workspaces):
    """`snapshot.get`'s topology: {workspace: [(tab, terminal, dead)]}."""
    return {"loaded": True, "workspaces": [
        {"id": ws, "screens": [{"panes": [{"tabs": [{"id": t, "terminal": term, "dead": dead} for t, term, dead in tabs]}]}]}
        for ws, tabs in workspaces.items()]}


class LiveModeTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="lm-", dir="/tmp")  # a unix socket path stays short
        self.home = Path(self.dir) / "home"
        self.home.mkdir()
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        self.old_account_home = live_mode.account_home
        live_mode.account_home = lambda: str(self.home)  # the live folder and cache follow the account home
        self.apps = []

    def tearDown(self):
        for app in self.apps:
            app.close()
        live_mode.account_home = self.old_account_home
        if self.old_home is not None:
            os.environ["HOME"] = self.old_home

    def fake(self, answers):
        path = os.path.join(self.dir, "s.sock")
        self.apps.append(FakeApp(path, answers))
        return path

    def bundle(self, name, executable="cmux"):
        app = Path(self.dir) / name
        (app / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
        (app / "Contents/MacOS" / executable).write_text(name)
        import plistlib
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleExecutable": executable, "CMUXCommit": "abcdef1234567890"}, f)
        return app

    def test_slug_matches_reload_sh(self):
        self.assertEqual(live_mode.slug("My Tag_2"), "my-tag-2")
        self.assertEqual(live_mode.slug("--x--y--"), "x-y")

    def test_same_commit_takes_full_or_abbreviated_names(self):
        self.assertTrue(live_mode.same_commit("abcdef1", "abcdef1234567890"))
        self.assertFalse(live_mode.same_commit("abcdef2", "abcdef1234567890"))
        self.assertFalse(live_mode.same_commit("abc", "abcdef1234567890"))  # too short to name one
        self.assertFalse(live_mode.same_commit("", "abcdef1234567890"))

    def test_a_nightly_is_refused_with_what_it_can_and_cannot_do(self):
        path = self.fake({"system.ping": {}, "system.identify": {
            "bundle_id": "com.cmuxterm.app.nightly-next", "app_bundle_path": "/Applications/cmux NIGHTLY.app", "pid": 1}})
        with self.assertRaises(live_mode.Refused) as refused:
            live_mode.identify(path)
        text = str(refused.exception)
        self.assertIn("tagged DEV build", text)
        self.assertIn("cmux#13742", text)
        self.assertIn("try-pr.sh", text)

    def test_sessions_kept_counts_workspaces_tabs_and_running_terminals(self):
        before = live_mode.topology_sessions(topology({"ws_1": [("tab_1", "term_1", False), ("tab_2", "term_2", False)]}))
        same = live_mode.topology_sessions(topology({"ws_1": [("tab_1", "term_1", False), ("tab_2", "term_2", False)]}))
        self.assertEqual(live_mode.kept(before, same),
                         {"workspaces": "1/1", "tabs": "2/2", "terminals": "2/2", "all": True, "lost": []})
        dead = live_mode.topology_sessions(topology({"ws_1": [("tab_1", "term_1", False), ("tab_2", "term_2", True)]}))
        result = live_mode.kept(before, dead)
        self.assertFalse(result["all"])
        self.assertEqual(result["terminals"], "1/2")
        self.assertEqual(result["lost"], ["term_2"])
        gone = live_mode.topology_sessions(topology({}))
        self.assertEqual(live_mode.kept(before, gone)["workspaces"], "0/1")

    def test_move_renames_a_bundle_and_replaces_the_target(self):
        source = self.bundle("live.app")
        target = Path(self.dir) / "installed" / "cmux DEV t.app"
        target.mkdir(parents=True)
        (target / "old").write_text("old")
        inode = os.stat(source / "Contents/MacOS/cmux").st_ino
        live_mode.move(source, target)
        self.assertFalse(source.exists())
        self.assertFalse((target / "old").exists())
        self.assertEqual(os.stat(target / "Contents/MacOS/cmux").st_ino, inode)  # a rename, not a copy

    def test_status_line_says_live_with_the_commit_and_patches(self):
        app = self.bundle("cmux DEV t.app")
        root = live_mode.cache_root("t")
        live_mode.write_state(root, {"mode": "live", "commit": "abcdef1234567890", "since": "2026-11-05T12:00:00Z",
                                     "binary": live_mode.binary_id(app), "entry": str(root / "abcdef123456")})
        folder = live_mode.live_folder()
        folder.mkdir(parents=True)
        (folder / "live-code.log").write_text("\n".join([
            "live code: watching /x", "live code: applied patch-1.dylib functions=3",
            "live code: watching /x", "live code: applied patch-2.dylib functions=1",
            "live code: applied patch-3.dylib functions=1", "live code: patch-4.dylib refused: size",
            "live code: rolled back undo-1.rollback functions=1"]) + "\n")
        path = self.fake({"system.ping": {}, "system.identify": {
            "bundle_id": "com.cmuxterm.app.debug.t", "tag": "t", "app_bundle_path": str(app), "pid": 1}})
        args = live_mode.argparse.Namespace(socket=path, tag="t", tree=ROOT)
        result = live_mode.status(args)
        self.assertEqual(result["mode"], "live")
        self.assertEqual((result["applied"], result["refused"]), (1, 1))  # since the last start, less the undo
        line = live_mode.line(result)
        self.assertIn("Swift live mode: on", line)
        self.assertIn("abcdef123456", line)
        self.assertEqual((root.parent / "tree").read_text().strip(), str(live_mode.TREE))

    def test_status_is_off_when_the_installed_binary_is_not_the_live_one(self):
        app = self.bundle("cmux DEV t.app")
        root = live_mode.cache_root("t")
        live_mode.write_state(root, {"mode": "live", "commit": "abcdef1234567890", "binary": "0:0"})
        path = self.fake({"system.ping": {}, "system.identify": {
            "bundle_id": "com.cmuxterm.app.debug.t", "tag": "t", "app_bundle_path": str(app), "pid": 1}})
        result = live_mode.status(live_mode.argparse.Namespace(socket=path, tag="t", tree=ROOT))
        self.assertEqual(result["mode"], "normal")  # a reload replaced it: live mode is not on
        self.assertEqual(live_mode.line(result), "Swift live mode: off, cmux DEV t runs its normal build")

    def test_existing_and_new_next_module_files_patch_and_deleted_or_unsupported_files_wait(self):
        app = f"{live_mode.SOURCES}/CmuxNextApp/Home/A.swift"
        design = f"{live_mode.SOURCES}/CmuxNextDesign/B.swift"
        shared = "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Cell.swift"
        other = f"{live_mode.SOURCES}/OtherModule/C.swift"
        new = f"{live_mode.SOURCES}/CmuxNextApp/New.swift"
        deleted = f"{live_mode.SOURCES}/CmuxNextApp/Deleted.swift"
        same = f"{live_mode.SOURCES}/CmuxNextApp/Same.swift"
        built = {app: (1, "a"), design: (1, "b"), shared: (1, "m"), other: (1, "c"), deleted: (1, "d"), same: (1, "s")}
        now_sources = {app: (2, "a2"), design: (2, "b2"), shared: (2, "m2"), other: (2, "c2"), new: (2, "n"), same: (9, "s")}
        patchable, waiting = live_mode.changed_sources(built, now_sources)
        self.assertEqual(patchable, sorted([app, design, new, shared]))  # a touch with the same bytes is no edit
        self.assertEqual(waiting, sorted([deleted, other]))

    def test_the_socket_is_found_under_the_account_home_when_home_is_another(self):
        account, step = Path(self.dir) / "account", Path(self.dir) / "step"
        sock = account / ".local/state/cmux/cmux-debug-mine.sock"
        sock.parent.mkdir(parents=True)
        sock.write_text("")
        saved, home = live_mode.account_home, os.environ.get("HOME")
        live_mode.account_home, os.environ["HOME"] = (lambda: str(account)), str(step)
        try:
            self.assertEqual(live_mode.tagged_socket("mine"), str(sock))
        finally:
            live_mode.account_home = saved
            os.environ["HOME"] = home or ""

    def test_the_watcher_skips_its_build_once_a_stop_took_the_lock(self):
        root = Path(self.dir) / "cache"
        saved = live_mode.build_optimized_locked
        live_mode.build_optimized_locked = lambda *a: self.fail("built after live mode ended")
        try:
            self.assertIsNone(live_mode.build_optimized(Path(self.dir), "mine", root, "/x.app", root / "log",
                                                        wanted=lambda: False))
        finally:
            live_mode.build_optimized_locked = saved

    def test_state_is_written_whole_by_a_rename(self):
        root = Path(self.dir) / "cache" / "mine"
        live_mode.write_state(root, {"mode": "live", "binary": "b"})
        self.assertEqual(live_mode.read_state(root), {"mode": "live", "binary": "b"})
        self.assertEqual(sorted(p.name for p in root.iterdir()), ["state.json"])

    def test_the_preview_names_the_live_build_socket_only_while_live(self):
        # acpmux's turn frames read this file (hub/turn_frames.rs LIVE_PREVIEW) to shoot the
        # live-code build's window in the chat's preview window (RFD 0152).
        root = Path(self.dir) / "Library/Caches/cmux-next/live-mode" / "mine"
        named = root.parent / "preview.json"
        live_mode.write_state(root, {"mode": "live", "binary": "b", "tag": "Mine"})
        self.assertEqual(json.loads(named.read_text()),
                         {"socket": live_mode.tagged_socket("mine"), "tag": "Mine"})
        live_mode.write_state(root, {"mode": "live", "binary": None, "tag": "Mine"})
        self.assertFalse(named.exists(), "a failed swap leaves no preview name")
        live_mode.write_state(root, {"mode": "live", "binary": "b", "tag": "Mine"})
        live_mode.write_state(root, {"mode": "normal", "binary": "c", "tag": "Mine"})
        self.assertFalse(named.exists(), "stop takes the preview back to the chat's app")

    def test_the_live_folder_and_cache_follow_the_account_home_not_home(self):
        os.environ["HOME"] = str(Path(self.dir) / "step")
        self.assertEqual(live_mode.live_folder(), self.home / "Library/Caches/cmux-next/live-code")
        self.assertEqual(live_mode.cache_root("mine"), self.home / "Library/Caches/cmux-next/live-mode/mine")

    def test_a_scan_hashes_only_files_whose_mtime_moved(self):
        tree = Path(self.dir) / "tree"
        source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
        source.parent.mkdir(parents=True)
        source.write_text("one")
        first = live_mode.swift_sources(tree)
        rel = str(source.relative_to(tree))
        stale = {rel: (first[rel][0], "remembered")}
        self.assertEqual(live_mode.swift_sources(tree, stale)[rel][1], "remembered")
        source.write_text("two")
        os.utime(source, ns=(first[rel][0] + 10**9, first[rel][0] + 10**9))
        self.assertNotEqual(live_mode.swift_sources(tree, stale)[rel][1], "remembered")

    def test_a_file_event_rescans_only_the_paths_it_names(self):
        tree = Path(self.dir) / "tree"
        base = tree / live_mode.SOURCES / "CmuxNextApp"
        base.mkdir(parents=True)
        (base / "A.swift").write_text("one")
        (base / "B.swift").write_text("one")
        seen = live_mode.swift_sources(tree)
        a, b = (str((base / n).relative_to(tree)) for n in ("A.swift", "B.swift"))
        for name in ("A.swift", "B.swift"):
            (base / name).write_text("two")
            os.utime(base / name, ns=(seen[a][0] + 10**9,) * 2)
        (base / "notes.txt").write_text("x")
        now = live_mode.rescanned(tree, seen, [str(base / "A.swift"), str(base / "notes.txt"), "/elsewhere/C.swift"])
        self.assertEqual(live_mode.changed_sources(seen, now), ([a], []))  # B changed too, but no event named it
        (base / "A.swift").unlink()
        self.assertNotIn(a, live_mode.rescanned(tree, now, [str(base / "A.swift")]))

    def test_the_watcher_patches_a_save_its_file_event_names_with_no_poll(self):
        tree = Path(self.dir) / "tree"
        source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
        source.parent.mkdir(parents=True)
        source.write_text("one")
        root = live_mode.cache_root("mine")
        entry = root / "entry"
        entry.mkdir(parents=True)
        live_mode.save_sources(entry / "sources.json", live_mode.swift_sources(tree))
        live_mode.save_sources(root / "watch-baseline.json", live_mode.swift_sources(tree))
        app = self.bundle("live.app")
        live_folder = Path(self.dir) / "tagged-live"
        live_mode.write_state(root, {"mode": "live", "app": str(app), "binary": live_mode.binary_id(app),
                                     "tree": str(tree), "entry": str(entry), "folder": str(live_folder)})
        rel = str(source.relative_to(tree))
        waits, patched = [], []
        test = self

        class Events:
            def wait(self, timeout, settle=0.0):
                waits.append(timeout)
                if len(waits) == 1:
                    source.write_text("two")
                    os.utime(source, ns=(source.stat().st_mtime_ns + 10**9,) * 2)
                    return time.time(), {str(source)}
                if len(waits) == 2:
                    return None, set()  # nothing in `timeout`: no scan
                live_mode.write_state(root, {**live_mode.read_state(root), "mode": "off"})
                return None, set()

        def apply_edits(tree_, entry_, files, folder):
            patched.append((files, folder))
            return {"files": files, "exit": 0, "seconds": 0.1,
                    "output": "patch.py: /live/patch-1-2.dylib lookup_s=0.001 compile_s=0.90 link_s=0.20 "
                              "place_s=0.001 total_s=1.20 started=100.000 files=1"}

        saved = live_mode.file_events, live_mode.apply_edits, live_mode.swift_sources
        live_mode.file_events = lambda folder: Events()
        live_mode.apply_edits = apply_edits
        scans = []
        live_mode.swift_sources = lambda *a: scans.append(a) or saved[2](*a)
        try:
            args = type("Args", (), {"tag": "mine", "tree": tree})()
            self.assertEqual(live_mode.watch(args), 0)
        finally:
            live_mode.file_events, live_mode.apply_edits, live_mode.swift_sources = saved
        test.assertEqual(len(scans), 1)  # the first pass (saves since the baseline); the event's save is rescanned alone
        self.assertEqual(patched, [([rel], live_folder)])
        self.assertEqual(waits[1], 0.05)  # a patch waiting for the app's applied line is checked often

    def test_a_watcher_reloads_its_inputs_after_another_build_is_adopted(self):
        from unittest.mock import patch

        root = live_mode.cache_root("mine")
        app = self.bundle("live.app")
        states, sources = [], []
        for name in ("old", "new"):
            tree = Path(self.dir) / name
            source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
            source.parent.mkdir(parents=True)
            source.write_text("one")
            entry = root / name
            entry.mkdir(parents=True)
            live_mode.save_sources(entry / "sources.json", live_mode.swift_sources(tree))
            states.append({"mode": "live", "kind": "dev", "app": str(app),
                           "binary": live_mode.binary_id(app), "tree": str(tree),
                           "entry": str(entry), "folder": str(entry / "live-code")})
            sources.append(source)
        live_mode.write_state(root, states[0])
        live_mode.save_sources(root / "watch-baseline.json", live_mode.swift_sources(Path(states[0]["tree"])))
        patched, restarts = [], []

        class Restarted(Exception):
            pass

        def restart(executable, argv):
            restarts.append((executable, argv))
            raise Restarted()

        class Events:
            calls = 0

            def wait(self, timeout, settle=0.0):
                self.calls += 1
                if self.calls == 1 and not restarts:
                    live_mode.write_state(root, states[1])
                    live_mode.save_sources(root / "watch-baseline.json",
                                           live_mode.swift_sources(Path(states[1]["tree"])))
                    for source in sources:
                        source.write_text("two")
                        os.utime(source, ns=(source.stat().st_mtime_ns + 10**9,) * 2)
                    return time.time(), {str(sources[0])}
                live_mode.write_state(root, {**states[1], "mode": "off"})
                return None, set()

        def apply(tree, entry, files, folder):
            patched.append((tree, entry, files, folder))
            return {"files": files, "exit": 0, "seconds": 0.1, "output": ""}

        args = type("Args", (), {"tag": "mine", "tree": Path(states[0]["tree"])})()
        with patch.object(live_mode, "file_events", side_effect=lambda folder: Events()), \
                patch.object(live_mode, "apply_edits", side_effect=apply), \
                patch.object(live_mode.os, "execv", side_effect=restart):
            with self.assertRaises(Restarted):
                live_mode.watch(args)
            self.assertEqual(patched, [], "the old watcher must not publish from its old compile entry")
            self.assertEqual(restarts[0][0], sys.executable)
            self.assertEqual(restarts[0][1][-4:], ["--tag", "mine", "--tree", states[1]["tree"]])
            # exec keeps the PID; the replacement watcher must read the newly adopted baseline.
            self.assertEqual(live_mode.watch(args), 0)
        self.assertEqual(patched, [(Path(states[1]["tree"]), Path(states[1]["entry"]),
                                    [str(sources[1].relative_to(states[1]["tree"]))],
                                    Path(states[1]["folder"]))])

    def test_a_watcher_waits_for_adoptions_matching_source_baseline(self):
        from unittest.mock import patch

        tree = Path(self.dir) / "tree"
        source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
        source.parent.mkdir(parents=True)
        source.write_text("A")
        root = live_mode.cache_root("mine")
        root.mkdir(parents=True)
        old = live_mode.swift_sources(tree)
        live_mode.save_sources(root / "watch-baseline.json", old)
        source.write_text("B")
        built = live_mode.swift_sources(tree)
        source.write_text("A")  # reverted after the replacement build compiled B
        # A coarse mtime clock (Linux) can stamp B and this revert alike: the scan would keep B's hash.
        reverted = built[str(source.relative_to(tree))][0] + 10**9
        os.utime(source, ns=(reverted, reverted))
        app = self.bundle("live.app")
        entry = root / "new"
        entry.mkdir()
        live_mode.save_sources(entry / "sources.json", built)
        state = {"mode": "live", "kind": "dev", "app": str(app), "binary": live_mode.binary_id(app),
                 "tree": str(tree), "entry": str(entry), "folder": str(entry / "live-code")}
        adoption = live_mode.SwapLock(root)
        adoption.__enter__()
        live_mode.write_state(root, state)  # adopt is paused before publishing its baseline
        released = []

        def finish_adoption(_):
            live_mode.save_sources(root / "watch-baseline.json", built)
            adoption.__exit__()
            released.append(True)

        class Events:
            def wait(self, timeout, settle=0.0):
                live_mode.write_state(root, {**state, "mode": "off"})
                return None, set()

        args = type("Args", (), {"tag": "mine", "tree": tree})()
        try:
            with patch.object(live_mode.time, "sleep", side_effect=finish_adoption), \
                    patch.object(live_mode, "file_events", return_value=Events()), \
                    patch.object(live_mode, "apply_edits", return_value={"exit": 0, "seconds": 0.1, "output": ""}) as apply:
                self.assertEqual(live_mode.watch(args), 0)
            self.assertEqual(released, [True])
            apply.assert_called_once_with(tree, entry, [str(source.relative_to(tree))], entry / "live-code")
        finally:
            if not released:
                adoption.__exit__()

    def test_a_save_s_phases_join_the_app_s_applied_line(self):
        log = Path(self.dir) / "live-code.log"
        log.write_text("old line\n")
        phases = live_mode.Phases(Path(self.dir) / "phases.jsonl", log=log)
        seen = {"S/A.swift": (int(99.5 * 1e9), "h")}
        phases.add(["S/A.swift"], None, seen, 100.0, 100.01, {
            "exit": 0, "seconds": 1.3,
            "output": "patch.py: /live/patch-7-1.dylib lookup_s=0.002 compile_s=0.90 link_s=0.25 place_s=0.001 "
                      "total_s=1.20 started=100.050 files=1"})
        self.assertFalse((Path(self.dir) / "phases.jsonl").exists())
        with open(log, "a") as f:
            f.write("applied patch-7-1.dylib functions=3 load_ms=12 at=101.300\n")
        phases.settle()
        row = json.loads((Path(self.dir) / "phases.jsonl").read_text())
        self.assertEqual((row["saved_to_heard_s"], row["compile_s"], row["link_s"], row["load_ms"]), (0.5, 0.9, 0.25, 12))
        self.assertEqual((row["placed_at"], row["placed_to_applied_s"], row["saved_to_applied_s"]), (101.25, 0.05, 1.8))
        self.assertEqual(phases.wait_s(), live_mode.POLL_S)

    def test_without_file_events_the_watcher_scans_every_poll(self):
        if sys.platform == "darwin":
            self.skipTest("macOS has FSEvents")
        events = live_mode.file_events(self.dir)
        self.assertIsInstance(events, live_mode.PollEvents)

    def test_a_save_after_the_start_snapshot_patches_from_the_watch_baseline(self):
        tree = Path(self.dir) / "tree"
        source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
        source.parent.mkdir(parents=True)
        source.write_text("one")
        baseline = Path(self.dir) / "watch-baseline.json"
        live_mode.save_sources(baseline, live_mode.swift_sources(tree))
        source.write_text("two")  # saved before the watcher's first scan
        seen = live_mode.load_sources(baseline)
        os.utime(source, ns=(seen[str(source.relative_to(tree))][0] + 10**9,) * 2)
        patchable, waiting = live_mode.changed_sources(seen, live_mode.swift_sources(tree, seen))
        self.assertEqual((patchable, waiting), ([str(source.relative_to(tree))], []))

    def test_the_tree_hash_follows_edits_and_new_files_without_touching_the_index(self):
        tree = Path(self.dir) / "repo"
        tree.mkdir()
        run = lambda *a: subprocess.run(["git", "-C", str(tree), *a], check=True, capture_output=True)  # noqa: E731
        run("init", "-q")
        (tree / "a.txt").write_text("a")
        run("add", "a.txt")
        run("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "a")
        clean = live_mode.tree_hash(tree)
        self.assertTrue(clean)
        (tree / "a.txt").write_text("b")
        edited = live_mode.tree_hash(tree)
        (tree / "new.txt").write_text("n")
        added = live_mode.tree_hash(tree)
        self.assertEqual(len({clean, edited, added}), 3)
        staged = subprocess.run(["git", "-C", str(tree), "diff", "--cached", "--name-only"], capture_output=True, text=True)
        self.assertEqual(staged.stdout, "")  # the person's index is untouched

    def test_status_without_a_tag_reads_the_recorded_live_tag(self):
        live_mode.write_state(live_mode.cache_root("older"), {"mode": "live", "tag": "older", "since": "2026-11-05T10:00:00Z"})
        live_mode.write_state(live_mode.cache_root("newer"), {"mode": "live", "tag": "newer", "since": "2026-11-05T11:00:00Z"})
        live_mode.write_state(live_mode.cache_root("off"), {"mode": "normal", "tag": "off", "since": "2026-11-05T12:00:00Z"})
        self.assertEqual(live_mode.recorded_live_tag(), "newer")

    def test_a_launch_that_fails_puts_the_old_build_back_and_starts_it(self):
        installed, live = self.bundle("cmux DEV t.app"), self.bundle("live.app")
        keep = Path(self.dir) / "before.app"
        old_inode = os.stat(installed / "Contents/MacOS/cmux").st_ino
        launched, written, calls = [], [], {"n": 0}
        saved = (live_mode.sessions, live_mode.quit_keep_sessions, live_mode.launch, live_mode.wait_ready, live_mode.answers,
                 live_mode.bundle_pids)
        live_mode.bundle_pids = lambda app: []

        def wait_ready(path):
            calls["n"] += 1
            if calls["n"] == 1:
                raise live_mode.Refused("did not answer")

        live_mode.sessions = lambda path: {"workspaces": [], "tabs": [], "terminals": [], "loaded": True}
        live_mode.quit_keep_sessions = lambda pid: None
        live_mode.launch = lambda app, bundle: launched.append(os.stat(Path(app) / "Contents/MacOS/cmux").st_ino) or "open"
        live_mode.wait_ready, live_mode.answers = wait_ready, lambda path: False
        try:
            with self.assertRaises(live_mode.Refused) as refused:
                live_mode.swap("sock", {"app_bundle_path": str(installed), "pid": 1, "bundle_id": "b"},
                               into=live, keep_as=keep, swapped=written.append)
        finally:
            (live_mode.sessions, live_mode.quit_keep_sessions, live_mode.launch, live_mode.wait_ready,
             live_mode.answers, live_mode.bundle_pids) = saved
        self.assertIn("the build that ran before is back", str(refused.exception))
        self.assertEqual(os.stat(installed / "Contents/MacOS/cmux").st_ino, old_inode)
        self.assertTrue((live / "Contents/MacOS/cmux").exists() and not keep.exists())
        self.assertEqual(launched[-1], old_inode)  # the old build is what started last
        self.assertIsNone(written[-1])  # the state says the swap did not happen

    def test_a_replacement_hung_before_its_socket_is_quit_before_the_old_build_starts(self):
        installed, live = self.bundle("cmux DEV t.app"), self.bundle("live.app")
        keep = Path(self.dir) / "before.app"
        events = []
        saved = (live_mode.quit_keep_sessions, live_mode.launch, live_mode.answers, live_mode.bundle_pids, live_mode.wait_ready)
        live_mode.answers = lambda path: False  # hung before it opened its socket
        live_mode.bundle_pids = lambda app: [4242] if Path(app) == installed else []
        live_mode.quit_keep_sessions = lambda pid: events.append(("quit", pid))
        live_mode.launch = lambda app, bundle: events.append(("launch", str(app))) or "open"
        live_mode.wait_ready = lambda path: None
        try:
            # installed is the live build that hung; keep holds the build that ran before.
            os.rename(installed, keep)
            os.rename(live, installed)
            live_mode.undo_failed_launch("sock", {"bundle_id": "b"}, installed, live, keep, None)
        finally:
            (live_mode.quit_keep_sessions, live_mode.launch, live_mode.answers, live_mode.bundle_pids,
             live_mode.wait_ready) = saved
        self.assertEqual(events, [("quit", 4242), ("launch", str(installed))])

    def test_a_replacement_that_will_not_quit_leaves_the_old_build_unstarted(self):
        installed, live = self.bundle("cmux DEV t.app"), self.bundle("live.app")
        keep = Path(self.dir) / "before.app"
        launched = []

        def stuck(pid):
            raise live_mode.Refused("did not quit")

        saved = (live_mode.quit_keep_sessions, live_mode.launch, live_mode.answers, live_mode.bundle_pids)
        live_mode.answers, live_mode.bundle_pids = (lambda path: False), (lambda app: [4242])
        live_mode.quit_keep_sessions, live_mode.launch = stuck, (lambda app, bundle: launched.append(app))
        try:
            os.rename(installed, keep)
            os.rename(live, installed)
            with self.assertRaises(live_mode.Refused) as refused:
                live_mode.undo_failed_launch("sock", {"bundle_id": "b"}, installed, live, keep, None)
        finally:
            live_mode.quit_keep_sessions, live_mode.launch, live_mode.answers, live_mode.bundle_pids = saved
        self.assertIn("not started", str(refused.exception))
        self.assertEqual(launched, [])
        self.assertTrue((installed / "Contents/MacOS/cmux").exists() and (live / "Contents/MacOS/cmux").exists())

    def test_an_app_that_answers_but_never_loads_is_a_failed_start(self):
        saved = (live_mode.answers, live_mode.sessions, live_mode.time.sleep)
        live_mode.answers = lambda path: True
        live_mode.sessions = lambda path: {"workspaces": [], "tabs": [], "terminals": [], "loaded": False}
        live_mode.time.sleep = lambda seconds: None
        try:
            with self.assertRaises(live_mode.Refused):
                live_mode.wait_ready("/tmp/sock", timeout_answer=1, timeout_loaded=0)
        finally:
            live_mode.answers, live_mode.sessions, live_mode.time.sleep = saved

    def test_a_second_start_or_stop_is_refused_while_one_runs(self):
        root = live_mode.cache_root("t")
        with live_mode.SwapLock(root):
            with self.assertRaises(live_mode.Refused) as refused:
                with live_mode.SwapLock(root):
                    pass
        self.assertIn("another live mode start or stop runs", str(refused.exception))
        with live_mode.SwapLock(root):  # free again once the first ends
            pass

    def test_a_failed_swap_puts_labs_live_code_back(self):
        writes, saved = [], live_mode.live_code_setting
        live_mode.live_code_setting = lambda path, on: writes.append(on)

        def failing():
            raise live_mode.Refused("did not answer")

        try:
            with self.assertRaises(live_mode.Refused):
                live_mode.with_setting_back("sock", True, True, failing)
            with self.assertRaises(live_mode.Refused):
                live_mode.with_setting_back("sock", True, False, failing)  # unchanged: nothing to undo
            self.assertEqual(live_mode.with_setting_back("sock", True, True, lambda: "ok"), "ok")
        finally:
            live_mode.live_code_setting = saved
        self.assertEqual(writes, [False])

    def live_build(self, root, commit, tree):
        """A cached live code build of `commit` that compiled `tree` as it is now, held by the tag's
        live derived data."""
        entry = root / commit[:12]
        (entry / "live.app").mkdir(parents=True)
        (entry / "build").mkdir()
        (entry / "build/xcodebuild.log").write_text("")
        live_mode.save_sources(entry / "sources.json", live_mode.swift_sources(tree))
        (entry / "reusable").write_text(commit + "\n")
        (root / "derived-data.commit").write_text(commit + "\n")
        return entry

    def app_tree(self):
        """A git checkout with one CmuxNextApp file and one shared-package file, committed."""
        tree = Path(self.dir) / "tree"
        source = tree / live_mode.SOURCES / "CmuxNextApp/A.swift"
        source.parent.mkdir(parents=True)
        source.write_text("one")
        shared = tree / "Packages/Shared/Kit/Sources/Kit/K.swift"
        shared.parent.mkdir(parents=True)
        shared.write_text("k")
        (tree / "webviews/src").mkdir(parents=True)
        (tree / "webviews/src/a.ts").write_text("a")
        run = lambda *a: subprocess.run(["git", "-C", str(tree), *a], check=True, capture_output=True)  # noqa: E731
        run("init", "-q")
        run("add", "-A")
        run("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base")
        return tree, source

    def commit_of(self, tree):
        return subprocess.run(["git", "-C", str(tree), "rev-parse", "HEAD"], capture_output=True,
                              text=True, check=True).stdout.strip()

    def test_the_last_live_build_is_reused_when_everything_since_patches_in(self):
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        built = self.commit_of(tree)
        entry = self.live_build(root, built, tree)
        source.write_text("two")  # a pull or an edit inside an existing CmuxNextApp file
        reused = live_mode.reusable_build(root, tree)
        self.assertEqual(reused, (entry, built, [str(source.relative_to(tree))]))

    def test_untracked_files_in_a_directory_git_never_tracked_do_not_block_reuse(self):
        # 2026-12-10: a reload measure's rpp-out/ (logs, result.txt) inside the checkout sent every
        # one-file reload to a full build ("uncommitted changes besides CmuxNext Swift").
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        built = self.commit_of(tree)
        entry = self.live_build(root, built, tree)
        source.write_text("two")
        (tree / "rpp-out").mkdir()
        (tree / "rpp-out/result.txt").write_text("first_s 1103 rc=0")
        (tree / "rpp-out/agent.env").write_text("x")
        self.assertTrue(live_mode.only_app_swift_changed(tree, built))
        self.assertEqual(live_mode.reusable_build(root, tree), (entry, built, [str(source.relative_to(tree))]))

    def test_any_other_build_input_that_changed_builds_instead(self):
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        self.live_build(root, self.commit_of(tree), tree)
        source.write_text("two")
        for other, text in [("Packages/Shared/Kit/Sources/Kit/K.swift", "k2"),  # a shared package
                            ("webviews/src/x.ts", "x"),  # untracked: a new file in a tracked directory
                            ("Package.swift", "p"),  # untracked: a new file at the top level
                            (f"{live_mode.SOURCES}/CmuxNextApp/Resources/en.xcstrings", "{}")]:
            path = tree / other
            path.parent.mkdir(parents=True, exist_ok=True)
            before = path.read_text() if path.exists() else None
            path.write_text(text)
            self.assertIsNone(live_mode.reusable_build(root, tree), other)
            path.write_text(before) if before is not None else path.unlink()
        self.assertIsNotNone(live_mode.reusable_build(root, tree))
        (root / "derived-data.commit").write_text("f" * 40 + "\n")  # a commit git does not know
        (root / ("f" * 12) / "live.app").mkdir(parents=True)
        (root / ("f" * 12) / "build").mkdir()
        (root / ("f" * 12) / "build/xcodebuild.log").write_text("")
        live_mode.save_sources(root / ("f" * 12) / "sources.json", live_mode.swift_sources(tree))
        (root / ("f" * 12) / "reusable").write_text("f" * 40 + "\n")
        self.assertIsNone(live_mode.reusable_build(root, tree))

    def test_dirty_submodule_cannot_be_hidden_from_live_build_reuse(self):
        tree, source = self.app_tree()
        sub = Path(self.dir) / "sub"
        sub.mkdir()

        def run(directory, *args):
            subprocess.run(["git", "-C", str(directory), *args], check=True, capture_output=True)

        run(sub, "init", "-q")
        (sub / "lib.txt").write_text("original")
        run(sub, "add", "-A")
        run(sub, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "sub")
        run(tree, "-c", "protocol.file.allow=always", "submodule", "add", "-q", str(sub), "vendor/sub")
        run(tree, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qam", "submodule")
        commit = self.commit_of(tree)
        run(tree, "config", "diff.ignoreSubmodules", "all")
        source.write_text("two")
        self.assertTrue(live_mode.only_app_swift_changed(tree, commit))
        (tree / "vendor/sub/lib.txt").write_text("changed build input")
        self.assertFalse(live_mode.only_app_swift_changed(tree, commit))

    def test_a_change_that_cannot_patch_in_builds_instead(self):
        tree, app_file = self.app_tree()
        root = live_mode.cache_root("t")
        self.assertIsNone(live_mode.reusable_build(root, tree))  # no live build yet
        entry = self.live_build(root, self.commit_of(tree), tree)
        # A new Swift file inside a CmuxNext module patches live, so the build IS reused!
        new = tree / live_mode.SOURCES / "CmuxNextApp/New.swift"
        new.write_text("enum NewHelper { static func hi() -> Int { 1 } }\n")
        reused = live_mode.reusable_build(root, tree)
        self.assertIsNotNone(reused)
        self.assertIn(f"{live_mode.SOURCES}/CmuxNextApp/New.swift", reused[2])
        new.unlink()
        # A deleted Swift file still waits for a rebuild, so the build is not reused.
        saved_text = app_file.read_text()
        app_file.unlink()
        self.assertIsNone(live_mode.reusable_build(root, tree))
        app_file.write_text(saved_text)
        (root / "derived-data.commit").unlink()  # a build that stopped half way: its intermediates are gone
        self.assertIsNone(live_mode.reusable_build(root, tree))
        self.assertTrue(entry.is_dir())

    def start_with(self, tree, fresh, head="2222222222222222222222222222222222222222"):
        """start_locked with a fake app at abcdef12 and the checkout at `head`, the swap, setting and
        patch compile stubbed; what it returned, and whether it built."""
        app = self.bundle("cmux DEV t.app")  # CMUXCommit abcdef1234567890
        root = live_mode.cache_root("t")
        built, applied = [], []
        stubs = {
            "git": lambda tree_, *argv: head,
            "build_live": lambda *a: built.append(a) or 1.0,
            "live_code_setting": lambda *a: "set",
            "swap": lambda path, ident, into, keep_as, swapped=None: {
                "binary": "1:1", "restart_s": 1, "quit_s": 0, "launch_s": 1, "into_was": str(into),
                "sessions": {"workspaces": "1/1", "tabs": "1/1", "terminals": "1/1", "all": True, "lost": []}},
            "apply_edits": lambda tree_, entry, files: applied.append(files) or {"files": files, "exit": 0},
            "detach": lambda *a, **k: "log",
        }
        saved = {name: getattr(live_mode, name) for name in stubs}
        for name, stub in stubs.items():
            setattr(live_mode, name, stub)
        try:
            args = live_mode.argparse.Namespace(tree=tree, fresh=fresh, setting_done=False)
            ident = {"app_bundle_path": str(app), "bundle_id": "com.cmuxterm.app.debug.t", "pid": 1}
            return live_mode.start_locked(args, "sock", ident, "t", root), built, applied
        finally:
            for name, original in saved.items():
                setattr(live_mode, name, original)

    def test_a_build_of_a_checkout_with_another_uncommitted_edit_is_never_reused(self):
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        shared = tree / "Packages/Shared/Kit/Sources/Kit/K.swift"
        shared.write_text("dirty")  # compiled into the build, then reverted
        entry = self.live_build(root, self.commit_of(tree), tree)
        (entry / "reusable").unlink()  # start marks only a build of a checkout dirty in CmuxNextApp Swift alone
        self.assertFalse(live_mode.only_app_swift_changed(tree, self.commit_of(tree)))
        shared.write_text("k")
        source.write_text("two")
        self.assertIsNone(live_mode.reusable_build(root, tree))

    def test_start_marks_a_clean_build_reusable_and_a_dirty_one_not(self):
        tree, _ = self.app_tree()
        head = self.commit_of(tree)
        saved = live_mode.git
        live_mode.git = lambda tree_, *argv: head
        try:
            for dirty, expect in [(False, True), (True, False)]:
                shared = tree / "Packages/Shared/Kit/Sources/Kit/K.swift"
                shared.write_text("dirty" if dirty else "k")
                root = live_mode.cache_root("t")
                (root / "derived-data.commit").unlink(missing_ok=True)
                built = []
                stubs = {"build_live": lambda *a: built.append(a) or 1.0, "live_code_setting": lambda *a: "set",
                         "swap": lambda *a, **k: {"binary": "1:1", "restart_s": 1, "quit_s": 0, "launch_s": 1,
                                                  "sessions": {"all": True}},
                         "apply_edits": lambda *a: {"files": [], "exit": 0}, "detach": lambda *a, **k: "log"}
                originals = {name: getattr(live_mode, name) for name in stubs}
                for name, stub in stubs.items():
                    setattr(live_mode, name, stub)
                try:
                    app = self.bundle("cmux DEV t.app")
                    with open(app / "Contents/Info.plist", "wb") as f:
                        live_mode.plistlib.dump({"CFBundleExecutable": "cmux", "CMUXCommit": head}, f)
                    args = live_mode.argparse.Namespace(tree=tree, fresh=True, setting_done=False)
                    live_mode.start_locked(args, "sock", {"app_bundle_path": str(app)}, "t", root)
                finally:
                    for name, original in originals.items():
                        setattr(live_mode, name, original)
                self.assertEqual(len(built), 1)
                self.assertEqual((root / head[:12] / "reusable").is_file(), expect, dirty)
        finally:
            live_mode.git = saved

    def test_start_reuses_the_last_live_build_with_no_build_and_patches_the_difference(self):
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        built_commit = self.commit_of(tree)
        entry = self.live_build(root, built_commit, tree)
        source.write_text("two")
        result, built, applied = self.start_with(tree, fresh=False)
        self.assertEqual(built, [])  # no build: the app at abcdef12 need not be HEAD 22222222
        self.assertEqual(result["into_was"], str(entry / "live.app"))
        self.assertEqual(applied, [[str(source.relative_to(tree))]])
        self.assertEqual((result["built_commit"], result["commit"][:4]), (built_commit, "2222"))
        self.assertIsNone(result["built_s"])
        text = live_mode.summary("start", result)
        self.assertIn(f"live code build of {built_commit[:12]}, patched up to 222222222222", text)
        self.assertIn("no build", text)
        self.assertEqual(live_mode.read_state(root)["built_commit"], built_commit)

    def test_start_fresh_keeps_the_commit_check_and_builds(self):
        tree, _ = self.app_tree()
        self.live_build(live_mode.cache_root("t"), self.commit_of(tree), tree)
        with self.assertRaises(live_mode.Refused) as refused:
            self.start_with(tree, fresh=True)  # building HEAD: the app must be at HEAD, as before
        self.assertIn("check that commit out", str(refused.exception))

    def test_start_fresh_builds_even_when_heads_own_build_is_cached(self):
        tree, _ = self.app_tree()
        head = "abcdef1234567890abcdef1234567890abcdef12"  # the app's commit, so the commit check passes
        self.live_build(live_mode.cache_root("t"), head, tree)
        _, built, _ = self.start_with(tree, fresh=False, head=head)
        self.assertEqual(built, [])  # cached: a restart and a patch
        _, built, _ = self.start_with(tree, fresh=True, head=head)
        self.assertEqual(len(built), 1)

    def test_heads_own_cached_build_is_rebuilt_when_it_was_not_marked_reusable(self):
        tree, _ = self.app_tree()
        head = "abcdef1234567890abcdef1234567890abcdef12"  # the app's commit, so the commit check passes
        entry = self.live_build(live_mode.cache_root("t"), head, tree)
        (entry / "reusable").unlink()  # built while another input was uncommitted
        _, built, _ = self.start_with(tree, fresh=False, head=head)
        self.assertEqual(len(built), 1)

    def test_status_line_says_what_the_reused_build_was_patched_up_to(self):
        line = live_mode.line({"mode": "live", "tag": "t", "commit": "2222222222222222", "since": "now",
                               "built_commit": "1111111111111111"})
        self.assertIn("live code build of 111111111111, patched up to 222222222222 since now", line)
        same = live_mode.line({"mode": "live", "tag": "t", "commit": "2222222222222222", "since": "now",
                               "built_commit": "2222222222222222"})
        self.assertIn("live code build of 222222222222 since now", same)

    def test_patch_receipt_names_the_exact_new_dylib(self):
        log = Path(self.dir) / "live-code.log"
        receipt = "applied patch-7-1.dylib functions=3 load_ms=12 at=101.300\n"
        log.write_text(receipt)
        offset = log.stat().st_size
        output = "patch.py: /a path/patch-7-1.dylib lookup_s=0.001"
        wait = live_mode.wait_patch_receipt
        self.assertIn("no app receipt", wait(log, offset, output, timeout=0))
        with log.open("a") as f:
            f.write("applied patch-8-1.dylib functions=3 load_ms=12 at=101.301\n")
        self.assertIn("no app receipt", wait(log, offset, output, timeout=0))
        with log.open("a") as f:
            f.write(receipt)
        self.assertIsNone(wait(log, offset, output, timeout=0))
        self.assertIn("no dylib name", wait(log, offset, "compiled", timeout=0))

    def test_patch_receipt_refuses_layout_changes(self):
        log = Path(self.dir) / "live-code.log"
        log.write_text("patch-7-1.dylib refused: type layout changed\n")
        output = "patch.py: /live/patch-7-1.dylib total_s=1"
        self.assertIn("layout changed", live_mode.wait_patch_receipt(log, 0, output, timeout=0))

    def test_a_reload_of_a_running_live_dev_build_patches_instead_of_building(self):
        # scripts/reload.sh asks reload-patch first: exit 0 is the reload, 3 builds.
        tree, source = self.app_tree()
        root = live_mode.cache_root("t")
        dev = root / "dev"
        (dev / "build").mkdir(parents=True)
        (dev / "build/xcodebuild.log").write_text("")
        out = dev / "sources.next.json"
        live_mode.snapshot(live_mode.argparse.Namespace(tree=tree, out=str(out)))
        out.rename(dev / "sources.json")
        (dev / "inputs.next.json").rename(dev / "inputs.json")
        args = live_mode.argparse.Namespace(tag="t", tree=tree)
        self.assertEqual(live_mode.reload_patch(args), 3)  # live mode never adopted this tag
        live_mode.write_state(root, {"mode": "live", "kind": "dev", "tag": "t", "app": "/a.app", "binary": "1:1",
                                     "tree": str(tree), "entry": str(dev), "folder": str(dev / "live-code")})
        applied, result = [], {"exit": 0, "receipt": True, "pid": 42}
        receipt_wait = live_mode.wait_patch_receipt

        def apply(tree_, entry, files, folder=None):
            applied.append(files)
            folder.mkdir(parents=True, exist_ok=True)
            if result["receipt"] and not result["exit"]:
                with (folder / "live-code.log").open("a") as f:
                    f.write("applied patch-7-1.dylib functions=3 load_ms=12 at=101.300\n")
            if result.get("replace_pid"):
                result["pid"] += 1
            return {**result, "files": files, "output": "patch.py: /live/patch-7-1.dylib total_s=1"}

        stubs = {"identify": lambda path: {"app_bundle_path": "/a.app", "pid": result["pid"]},
                 "binary_id": lambda app: "1:1", "apply_edits": apply,
                 "wait_patch_receipt": lambda log, offset, output: receipt_wait(log, offset, output, timeout=0)}
        saved = {name: getattr(live_mode, name) for name in stubs}
        for name, stub in stubs.items():
            setattr(live_mode, name, stub)
        try:
            self.assertEqual(live_mode.reload_patch(args), 3)  # nothing changed: the reload builds as asked
            source.write_text("two")
            self.assertEqual(live_mode.reload_patch(args), 0)
            self.assertEqual(applied, [[str(source.relative_to(tree))]])
            result["receipt"] = False
            self.assertEqual(live_mode.reload_patch(args), 3)  # compiled but never applied; old receipt cannot pass
            result["receipt"] = True
            result["replace_pid"] = True
            self.assertEqual(live_mode.reload_patch(args), 3)  # the tag changed process after publication
            result["replace_pid"] = False
            result["exit"] = 1  # a refused patch (a layout change): build
            self.assertEqual(live_mode.reload_patch(args), 3)
            result["exit"] = 0
            new = tree / live_mode.SOURCES / "CmuxNextApp/New.swift"
            new.write_text("new")  # a new Swift file in a CmuxNext module patches live
            self.assertEqual(live_mode.reload_patch(args), 0)
            new.unlink()
            shared = tree / "Packages/Shared/Kit/Sources/Kit/K.swift"
            shared.write_text("dirty")  # another input of the build changed
            self.assertEqual(live_mode.reload_patch(args), 3)
            shared.write_text("k")
            self.assertEqual(live_mode.reload_patch(args), 0)
            live_mode.binary_id = lambda app: "2:2"  # a different app runs under the tag
            self.assertEqual(live_mode.reload_patch(args), 3)
        finally:
            for name, original in saved.items():
                setattr(live_mode, name, original)

    def test_status_with_no_app_running(self):
        args = live_mode.argparse.Namespace(socket=os.path.join(self.dir, "none.sock"), tag="t", tree=ROOT)
        self.assertEqual(live_mode.line(live_mode.status(args)), "Swift live mode: off (cmux DEV t is not running)")


if __name__ == "__main__":
    unittest.main(verbosity=2)
