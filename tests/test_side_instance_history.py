#!/usr/bin/env python3
"""side-instance.sh keeps the builds a remake replaces, rolls back to one in a rename, and clones a copy with its data.

Leo, 2026-12-10: "you can roll back and clone and whatever the thing really quickly. we want it to feel as ergonomic
as an electron app". A warm DEV slot remakes its side instance on every rebuild (loop.py remake_side): before this,
the build it replaced was deleted, so going back meant another incremental build (minutes). PlistBuddy, codesign,
xattr and defaults are stand-ins (test_side_instance_remake_clears_old_identity.py's), so this runs anywhere with
bash and python3; nothing is launched.
"""

import json
import os
import plistlib
import shutil
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_side_instance_remake_clears_old_identity import BUDDY

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/side-instance.sh"


class SideInstanceHistoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="side-instance-history-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = self.tmp / "home"
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for tool, body in {"PlistBuddy": BUDDY, "codesign": "#!/bin/sh\nexit 0\n", "xattr": "#!/bin/sh\nexit 0\n",
                           "defaults": f"#!/bin/sh\necho \"$*\" >>'{self.tmp}/defaults.log'\n"}.items():
            (bin_dir / tool).write_text(body)
            (bin_dir / tool).chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.home), "CMUX_SIDE_ROOT": str(self.tmp / "side"),
                    "SIDE_INSTANCE_PLISTBUDDY": str(bin_dir / "PlistBuddy"),
                    "PATH": f"{bin_dir}:{os.environ['PATH']}"}
        self.env.pop("CMUX_SIDE_KEEP", None)
        # Spares are made in the background after a make; tests make them in the foreground (`spare`).
        self.env["CMUX_SIDE_SPARE"] = "0"

    def build(self, commit: str, bundle_id: str = "com.cmuxterm.app.debug.warm-a", tag: str = "warm-a") -> Path:
        app = self.tmp / "builds" / commit / "cmux DEV warm-a.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/MacOS/cmux").write_text(f"build {commit}\n")
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": bundle_id, "CFBundleExecutable": "cmux", "CFBundleVersion": "1",
                           "CMUXCommit": commit, "LSEnvironment": {"CMUX_TAG": tag}}, f)
        return app

    def run_side(self, *args: str, check: bool = True, env: dict | None = None) -> subprocess.CompletedProcess:
        result = subprocess.run(["bash", str(SCRIPT), *args], env=env or self.env, capture_output=True, text=True)
        if check and result.returncode != 0:
            self.fail(f"side-instance.sh {' '.join(args)} exited {result.returncode}:\n{result.stdout}\n{result.stderr}")
        return result

    def marker(self, name: str = "warm-a") -> dict:
        text = (self.tmp / "side" / name / ".side-instance").read_text()
        return dict(line.split("=", 1) for line in text.splitlines())

    def running_commit(self, name: str = "warm-a") -> str:
        return (Path(self.marker(name)["app"]) / "Contents/MacOS/cmux").read_text().split()[1]

    def history(self, name: str = "warm-a") -> list[dict]:
        return json.loads(self.run_side("history", name, "--json").stdout)["builds"]

    def test_a_remake_keeps_the_build_it_replaces(self):
        for commit in ("aaaa1111", "bbbb2222", "cccc3333"):
            self.run_side("make", "warm-a", "--from", str(self.build(commit)))
        rows = self.history()
        self.assertEqual([r["commit"] for r in rows], ["cccc3333", "bbbb2222", "aaaa1111"])
        self.assertEqual([r["n"] for r in rows], [0, 1, 2])
        self.assertTrue(rows[0]["state"].startswith("in place"))
        # Kept copies are not *.app folders: Launch Services never registers them for the copy's URL scheme.
        for row in rows[1:]:
            self.assertFalse(row["app"].endswith(".app"), row["app"])
            self.assertTrue((Path(row["app"]) / "Contents/Info.plist").is_file())

    def test_rollback_swaps_in_the_build_before_and_a_second_rollback_goes_back(self):
        self.run_side("make", "warm-a", "--from", str(self.build("aaaa1111")))
        self.run_side("make", "warm-a", "--from", str(self.build("bbbb2222")))
        before = self.marker()
        out = self.run_side("rollback", "warm-a").stdout
        self.assertIn("rolled back to aaaa1111", out)
        self.assertEqual(self.running_commit(), "aaaa1111")
        # The same identity and app path: its data, settings and sign-in are the ones it had.
        self.assertEqual({k: self.marker()[k] for k in ("app", "bundle", "key")}, {k: before[k] for k in ("app", "bundle", "key")})
        self.assertEqual([r["commit"] for r in self.history()], ["aaaa1111", "bbbb2222"])
        self.run_side("rollback", "warm-a")
        self.assertEqual(self.running_commit(), "bbbb2222")

    def test_rollback_by_commit_prefix_and_its_refusals(self):
        for commit in ("aaaa1111", "bbbb2222", "cccc3333"):
            self.run_side("make", "warm-a", "--from", str(self.build(commit)))
        self.run_side("rollback", "warm-a", "AAAA")
        self.assertEqual(self.running_commit(), "aaaa1111")
        self.assertIn("no build of commit dddd", self.run_side("rollback", "warm-a", "dddd", check=False).stderr)
        self.assertIn("takes 1 to 2", self.run_side("rollback", "warm-a", "9", check=False).stderr)
        self.run_side("make", "warm-b", "--from", str(self.build("eeee5555")))
        self.assertIn("no earlier build", self.run_side("rollback", "warm-b", check=False).stderr)

    def test_history_keeps_the_newest_cmux_side_keep(self):
        env = {**self.env, "CMUX_SIDE_KEEP": "2"}
        for commit in ("aaaa1111", "bbbb2222", "cccc3333", "dddd4444"):
            self.run_side("make", "warm-a", "--from", str(self.build(commit)), env=env)
        self.assertEqual([r["commit"] for r in self.history()], ["dddd4444", "cccc3333", "bbbb2222"])
        env["CMUX_SIDE_KEEP"] = "0"
        self.run_side("make", "warm-a", "--from", str(self.build("eeee5555")), env=env)
        # 0 keeps none: the history is emptied (the old delete-on-remake).
        self.assertEqual([r["commit"] for r in self.history()], ["eeee5555"])

    def test_clone_carries_the_data_under_its_own_identity(self):
        self.run_side("make", "warm-a", "--from", str(self.build("aaaa1111")), "--live-code")
        src = self.marker()
        chats = self.home / ".acpmux/builds" / src["key"]
        chats.mkdir(parents=True)
        (chats / "sessions.db").write_text("chat 1\n")
        # Bound at a short path (a Unix socket path is at most 104 bytes), then renamed into the data root.
        short = Path(tempfile.mkdtemp(prefix="sih-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, short, ignore_errors=True)
        with socket.socket(socket.AF_UNIX) as s:
            s.bind(str(short / "d.sock"))
        os.rename(short / "d.sock", chats / "daemon.sock")
        (chats / "daemon.pid").write_text("4242\n")
        signin = self.home / "Library/Application Support/cmux-next" / src["bundle"]
        signin.mkdir(parents=True)
        (signin / "credentials.json").write_text('{"token": "t"}\n')
        chief = self.home / ".cmux/chief" / f"{src['key']}@acct"
        chief.mkdir(parents=True)
        (chief / "state.json").write_text("{}\n")
        cfg = self.tmp / "side/warm-a/config"
        (cfg / "cmux-next.json").write_text('{"theme": "dark"}\n')
        (cfg / "web-dev.json").write_text('{"url": "http://127.0.0.1:5173"}\n')

        out = self.run_side("clone", "warm-a", "fork-1").stdout
        self.assertIn("fork-1: cloned from warm-a in", out)
        new = self.marker("fork-1")
        self.assertNotEqual(new["bundle"], src["bundle"])
        self.assertNotEqual(new["socket"], src["socket"])
        # Named from the app the copy came from, not nested under warm-a's side id.
        self.assertTrue(new["bundle"].startswith("com.cmuxterm.app.debug.warm-a.side-fork-1-"), new["bundle"])
        self.assertEqual(new["live"], "1")
        self.assertEqual((self.home / ".acpmux/builds" / new["key"] / "sessions.db").read_text(), "chat 1\n")
        self.assertFalse((self.home / ".acpmux/builds" / new["key"] / "daemon.sock").exists())
        self.assertFalse((self.home / ".acpmux/builds" / new["key"] / "daemon.pid").exists())
        self.assertTrue((self.home / "Library/Application Support/cmux-next" / new["bundle"] / "credentials.json").is_file())
        self.assertTrue((self.home / ".cmux/chief" / f"{new['key']}@acct/state.json").is_file())
        new_cfg = self.tmp / "side/fork-1/config"
        self.assertEqual((new_cfg / "cmux-next.json").read_text(), '{"theme": "dark"}\n')
        self.assertFalse((new_cfg / "web-dev.json").exists(), "the clone must not share the source's web dev server")
        env = plistlib.load(open(Path(new["app"]) / "Contents/Info.plist", "rb"))["LSEnvironment"]
        self.assertEqual(env["CMUX_NEXT_CONFIG_FILE"], str(new_cfg.resolve() / "cmux-next.json"))
        # The source is untouched, and later writes stay apart.
        (chats / "sessions.db").write_text("chat 1\nchat 2\n")
        self.assertEqual((self.home / ".acpmux/builds" / new["key"] / "sessions.db").read_text(), "chat 1\n")
        self.assertIn("exists", self.run_side("clone", "warm-a", "fork-1", check=False).stderr)

    def test_clone_takes_the_warm_spare_and_never_a_stale_one(self):
        self.run_side("make", "warm-a", "--from", str(self.build("aaaa1111")), "--spare")
        self.run_side("spare", "warm-a")
        spare = self.marker("warm-a-f1")
        self.assertEqual(spare["spare_for"], "warm-a")
        self.assertIn("warm spare of warm-a", self.run_side("list").stdout)
        # Named from the slot's app, not nested under warm-a's side id.
        self.assertEqual(spare["bundle"].count(".side-"), 1, spare["bundle"])
        self.assertIn("current", self.run_side("spare", "warm-a").stdout)
        src = self.marker()
        chats = self.home / ".acpmux/builds" / src["key"]
        chats.mkdir(parents=True)
        (chats / "sessions.db").write_text("chat 1\n")
        out = self.run_side("clone", "warm-a").stdout
        self.assertIn("from the warm spare", out)
        new = self.marker("warm-a-f1")
        self.assertNotIn("spare_for", new)
        self.assertEqual((self.home / ".acpmux/builds" / new["key"] / "sessions.db").read_text(), "chat 1\n")
        # A spare of the build before a rollback is stale: clone copies the build in place instead.
        self.run_side("make", "warm-a", "--from", str(self.build("bbbb2222")), "--spare")
        self.run_side("spare", "warm-a")
        self.run_side("rollback", "warm-a")
        out = self.run_side("clone", "warm-a", "fork-2").stdout
        self.assertNotIn("from the warm spare", out)
        self.assertEqual((Path(self.marker("fork-2")["app"]) / "Contents/MacOS/cmux").read_text(), "build aaaa1111\n")
        # remove takes the spare with it.
        self.run_side("remove", "warm-a")
        self.assertFalse(any("spare_for=warm-a" in m.read_text() for m in (self.tmp / "side").glob("*/.side-instance")))

    def test_make_with_data_clones_an_installed_apps_data(self):
        dev = self.build("aaaa1111", bundle_id="com.cmuxterm.app.debug.next", tag="next")
        own = self.home / ".acpmux/builds/com.cmuxterm.app.debug.next"
        own.mkdir(parents=True)
        (own / "sessions.db").write_text("dev chats\n")
        self.run_side("make", "fork-dev", "--from", str(dev), "--with-data")
        new = self.marker("fork-dev")
        self.assertEqual((self.home / ".acpmux/builds" / new["key"] / "sessions.db").read_text(), "dev chats\n")
        self.assertIn("one of them", self.run_side("make", "x", "--from", str(dev), "--with-data", "--fresh", check=False).stderr)

    def test_remove_clears_identities_only_history_holds(self):
        self.run_side("make", "warm-a", "--from", str(self.build("aaaa1111", bundle_id="com.cmuxterm.app.nightly", tag="cmux-next")))
        self.run_side("make", "warm-a", "--from", str(self.build("bbbb2222")))
        self.run_side("rollback", "warm-a")
        # Rolled back to the nightly identity: the debug identity's data stays while history holds that build.
        debug_key = self.history()[1]["bundle"]
        held = self.home / "Library/Caches" / debug_key
        held.mkdir(parents=True)
        self.run_side("remove", "warm-a")
        self.assertFalse(held.exists())
        self.assertFalse((self.tmp / "side/warm-a").exists())


if __name__ == "__main__":
    unittest.main()
