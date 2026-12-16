#!/usr/bin/env python3
"""side-instance.sh make over an existing NAME clears the state of the identity it replaces.

Remaking NAME from a different app (a nightly's copy, then a DEV's) gives the copy a new bundle id
and build key, and remove deletes only the identity the marker names: the first identity's
~/.acpmux, ~/.cmux/chief and preferences were left behind for good (#35544 review, F1).
PlistBuddy, codesign, xattr and defaults are stand-ins, so this runs anywhere with bash and python3.
"""

import os
import plistlib
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/side-instance.sh"

# Print, Set, Add and Delete on :a:b:0 paths, the subset side-instance.sh uses.
BUDDY = textwrap.dedent('''\
    #!/usr/bin/env python3
    import plistlib, sys
    args = sys.argv[1:]; path = args[-1]; cmds = [args[i + 1] for i in range(0, len(args) - 1, 2)]
    data = plistlib.load(open(path, "rb"))
    def walk(keys):
        node = data
        for k in keys[:-1]: node = node[int(k)] if isinstance(node, list) else node[k]
        last = keys[-1]
        return node, int(last) if isinstance(node, list) else last
    for cmd in cmds:
        verb, rest = cmd.split(" ", 1)
        key, _, value = rest.partition(" ")
        node, last = walk(key.lstrip(":").split(":"))
        if verb == "Print":
            try: v = node[last]
            except (KeyError, IndexError): sys.exit(1)
            print(v if not isinstance(v, (dict, list)) else "Dict {"); continue
        if verb == "Delete":
            try: del node[last]
            except (KeyError, IndexError): sys.exit(1)
            continue
        if verb == "Set":
            if isinstance(node, dict) and last not in node: sys.exit(1)
            node[last] = value; continue
        kind, _, v = value.partition(" ")
        if isinstance(node, dict) and last in node: sys.exit(1)
        v = {"string": v, "dict": {}, "array": []}[kind]
        if isinstance(node, list): node.insert(last, v)
        else: node[last] = v
    plistlib.dump(data, open(path, "wb"))
''')


class SideInstanceRemakeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="side-instance-remake-"))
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

    def app(self, name: str, bundle_id: str, tag: str) -> Path:
        app = self.tmp / f"{name}.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": bundle_id, "CFBundleExecutable": "cmux", "CFBundleVersion": "1",
                           "LSEnvironment": {"CMUX_TAG": tag}}, f)
        return app

    def make(self, app: Path) -> dict:
        subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(app)], env=self.env, check=True,
                       capture_output=True, text=True)
        marker = self.tmp / "side/pr-1/.side-instance"
        return dict(line.split("=", 1) for line in marker.read_text().splitlines())

    def state_of(self, ident: dict) -> list[Path]:
        paths = [self.home / ".acpmux/builds" / ident["key"], self.home / ".cmux/chief" / ident["key"],
                 self.home / ".cmux/chief" / f"{ident['key']}@acct",
                 self.home / "Library/Application Support/cmux-next/builds" / ident["key"],
                 # a build from before NEXT's own folder
                 self.home / "Library/Application Support/cmux/builds" / ident["key"],
                 self.home / "Library/Caches" / ident["bundle"]]
        for p in paths:
            p.mkdir(parents=True, exist_ok=True)
        return paths

    def test_remake_from_another_app_clears_the_replaced_identity(self):
        first = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))
        old_state = self.state_of(first)
        second = self.make(self.app("dev", "com.cmuxterm.app.debug.next", "next"))
        self.assertNotEqual(first["bundle"], second["bundle"])
        self.assertEqual([p for p in old_state if p.exists()], [])
        self.assertIn(f"delete {first['bundle']}", (self.tmp / "defaults.log").read_text())

    def test_remake_from_the_same_app_keeps_its_state(self):
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        first = self.make(nightly)
        state = self.state_of(first)
        self.assertEqual(self.make(nightly), first)
        self.assertEqual([p for p in state if not p.exists()], [])

    def test_remake_refuses_while_a_helper_of_the_copy_runs(self):
        first = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))
        state = self.state_of(first)
        # The app quit (no pid recorded) but its terminal daemon still runs from the copy.
        ps = self.tmp / "bin/ps"
        ps.write_text(f"#!/bin/sh\necho '  4242 {first['app']}/Contents/MacOS/cmux-daemon'\n")
        ps.chmod(0o755)
        result = subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(self.app("dev", "com.cmuxterm.app.debug.next", "next"))],
                                env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stop pr-1 first", result.stderr)
        self.assertEqual([p for p in state if not p.exists()], [])
        self.assertIn(f"bundle={first['bundle']}", (self.tmp / "side/pr-1/.side-instance").read_text())

    def test_process_in_another_bundle_with_similar_path_does_not_prevent_remake(self):
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        args = ["bash", str(SCRIPT), "make", "pr-1", "--from", str(nightly), "--keep-icon"]
        subprocess.run(args, env=self.env, check=True, capture_output=True, text=True)
        marker = self.tmp / "side/pr-1/.side-instance"
        copy = dict(line.split("=", 1) for line in marker.read_text().splitlines())["app"]
        # A foreign app's executable path contains the copy path as a suffix.
        ps = self.tmp / "bin/ps"
        ps.write_text(f"#!/bin/sh\necho '  4242 /other{copy}/Contents/MacOS/cmux'\n")
        ps.chmod(0o755)
        result = subprocess.run(args, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_list_does_not_report_a_recorded_helper_as_the_app(self):
        root = self.tmp / "side/pr-1"
        root.mkdir(parents=True)
        app = self.app("copy", "com.cmuxterm.app.nightly.side-pr-1", "cmux-next")
        (root / ".side-instance").write_text(f"app={app}\n")
        (root / "pid").write_text("4242\n")
        ps = self.tmp / "bin/ps"
        for executable, expected in [("cmux-daemon", "(stopped)"), ("cmux", "(running, pid 4242)")]:
            with self.subTest(executable=executable):
                ps.write_text(f"#!/bin/sh\necho '{app}/Contents/MacOS/{executable}'\n")
                ps.chmod(0o755)
                result = subprocess.run(["bash", str(SCRIPT), "list"], env=self.env, check=True,
                                        capture_output=True, text=True)
                self.assertIn(expected, result.stdout)

    def test_a_copy_shows_the_sim_icon_and_keep_icon_keeps_the_original(self):
        """Leo, 2026-11-22: "for our 'fake shell offline simulator of the app' type things, maybe we ought to give them
        different icons?" A copy's Dock icon was the NIGHTLY's (CFBundleIconName in Assets.car)."""
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        info = nightly / "Contents/Info.plist"
        data = plistlib.load(open(info, "rb"))
        data.update(CFBundleIconName="AppIcon-Nightly", CFBundleIconFile="AppIcon-Nightly")
        plistlib.dump(data, open(info, "wb"))
        app = Path(self.make(nightly)["app"])
        plist = plistlib.load(open(app / "Contents/Info.plist", "rb"))
        self.assertEqual(plist["CFBundleIconFile"], "AppIcon-Side")
        self.assertNotIn("CFBundleIconName", plist)
        icns = app / "Contents/Resources/AppIcon-Side.icns"
        self.assertEqual(icns.read_bytes()[:4], b"icns")
        self.assertEqual(icns.read_bytes(), (SCRIPT.parent / "side-icon/AppIcon-Side.icns").read_bytes())
        subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(nightly), "--keep-icon"], env=self.env,
                       check=True, capture_output=True, text=True)
        plist = plistlib.load(open(app / "Contents/Info.plist", "rb"))
        self.assertEqual((plist["CFBundleIconName"], plist["CFBundleIconFile"]), ("AppIcon-Nightly", "AppIcon-Nightly"))
        self.assertFalse(icns.exists())

    def test_live_code_points_the_copy_at_its_own_live_folder(self):
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(nightly), "--live-code"], env=self.env,
                       check=True, capture_output=True, text=True)
        ident = dict(line.split("=", 1) for line in (self.tmp / "side/pr-1/.side-instance").read_text().splitlines())
        env = plistlib.load(open(Path(ident["app"]) / "Contents/Info.plist", "rb"))["LSEnvironment"]
        live = self.tmp / "side/pr-1/live-code"
        self.assertEqual(env["CMUX_LIVE_CODE_DIR"], str(live.resolve()))
        self.assertTrue(live.is_dir())
        self.assertEqual(ident["live"], "1")
        self.assertNotIn("CMUX_LIVE_CODE_DIR", plistlib.load(open(Path(self.make(nightly)["app"]) / "Contents/Info.plist", "rb"))["LSEnvironment"])

    def test_neutral_shell_gives_the_copys_terminals_a_prompt_with_no_host_name(self):
        """hot-verify.py's look copies showed `cmux@cmux23 ~ %` in every terminal, and the privacy check withheld the
        new-tab shot and the video for the worker's name (2026-11-16). --neutral-shell names a folder of neutral zsh
        files in CMUX_CAPTURE_SHELL_HOME, which the app hands its terminals' zsh as ZDOTDIR."""
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(nightly), "--neutral-shell"], env=self.env,
                       check=True, capture_output=True, text=True)
        ident = dict(line.split("=", 1) for line in (self.tmp / "side/pr-1/.side-instance").read_text().splitlines())
        env = plistlib.load(open(Path(ident["app"]) / "Contents/Info.plist", "rb"))["LSEnvironment"]
        home = Path(env["CMUX_CAPTURE_SHELL_HOME"])
        self.assertEqual(home, (self.tmp / "side/pr-1/shell-home").resolve())
        self.assertIn("PROMPT='$ '", (home / ".zshrc").read_text())
        self.assertTrue((home / ".zshenv").is_file())
        zsh = shutil.which("zsh")
        if zsh:
            # The account's own files would set a prompt naming the host; ZDOTDIR keeps zsh from reading them.
            account = self.tmp / "account"
            account.mkdir()
            (account / ".zshrc").write_text("PROMPT='%n@%m %1~ %# '\n")
            (account / ".zshenv").write_text("PROMPT='leak '\n")
            shown = subprocess.run([zsh, "-i", "-c", 'print -rn -- "$PROMPT"'], capture_output=True, text=True,
                                   env={"PATH": os.environ["PATH"], "HOME": str(account), "ZDOTDIR": str(home),
                                        "TERM": "dumb"}, timeout=30).stdout
            self.assertEqual(shown, "$ ")
        # A copy made again without the flag (the copy comes fresh from the app) has none.
        plain = plistlib.load(open(Path(self.make(nightly)["app"]) / "Contents/Info.plist", "rb"))["LSEnvironment"]
        self.assertNotIn("CMUX_CAPTURE_SHELL_HOME", plain)
        self.assertFalse(home.exists())

    def test_bundle_env_overrides_the_source_launch_environment(self):
        nightly = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        source = plistlib.load(open(nightly / "Contents/Info.plist", "rb"))
        source["LSEnvironment"]["CLOUD_ENVIRONMENTS_ENABLED"] = "false"
        plistlib.dump(source, open(nightly / "Contents/Info.plist", "wb"))
        subprocess.run(["bash", str(SCRIPT), "make", "pr-1", "--from", str(nightly),
                        "--bundle-env", "CLOUD_ENVIRONMENTS_ENABLED=true"],
                       env=self.env, check=True, capture_output=True, text=True)
        copy = Path(dict(line.split("=", 1) for line in (self.tmp / "side/pr-1/.side-instance").read_text().splitlines())["app"])
        env = plistlib.load(open(copy / "Contents/Info.plist", "rb"))["LSEnvironment"]
        self.assertEqual(env["CLOUD_ENVIRONMENTS_ENABLED"], "true")

    def test_remove_clears_the_current_identity(self):
        ident = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))
        state = self.state_of(ident)
        subprocess.run(["bash", str(SCRIPT), "remove", "pr-1"], env=self.env, check=True, capture_output=True, text=True)
        self.assertEqual([p for p in state if p.exists()], [])
        self.assertFalse((self.tmp / "side/pr-1").exists())


    def test_a_folder_holding_only_a_looks_capture_home_is_remade(self):
        # a fleet Mac's hv-fleet held only capture/home (a look's, from before make's marker) and refused every look.
        stale = self.tmp / "side/pr-1/capture/home/.claude"
        stale.mkdir(parents=True)
        ident = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))
        self.assertTrue(Path(ident["app"]).is_dir())
        self.assertTrue(stale.is_dir(), "the capture home is kept")

    def test_a_folder_that_is_not_a_side_instance_is_moved_aside_not_refused(self):
        foreign = self.tmp / "side/pr-1/notes.txt"
        foreign.parent.mkdir(parents=True)
        foreign.write_text("someone else's")
        ident = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))
        self.assertTrue(Path(ident["app"]).is_dir())
        aside = list((self.tmp / "side").glob("pr-1.stale-*"))
        self.assertEqual(len(aside), 1)
        self.assertEqual((aside[0] / "notes.txt").read_text(), "someone else's")

if __name__ == "__main__":
    unittest.main()
