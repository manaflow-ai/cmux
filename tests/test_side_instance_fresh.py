#!/usr/bin/env python3
"""side-instance.sh make NAME --fresh: a from-zero copy for onboarding.

Leo, 2026-12-07: "ok but that was too happy of a path / my things are already configured / how do we get a
from-zero state of stuff". A copy showed Accessibility Done (it read the installed NIGHTLY helper's grants) and every
agent CLI of the account Connected. A fresh copy gets a new bundle id per make, its own Screen Sharing helper under a
new id, HOME=NAME/home (the account's login PATH, so installed agent CLIs stay found), no kept sign-in, and its TCC rows reset; remove resets them
again. PlistBuddy, codesign, xattr, defaults, security and tccutil are stand-ins.
"""

import os
import sys
import importlib.util
import plistlib
import subprocess
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
remake = _script_module.load(HERE / "test_side_instance_remake_clears_old_identity.py", "remake")


class SideInstanceFreshTests(remake.SideInstanceRemakeTests):
    def setUp(self):
        super().setUp()
        bin_dir = self.tmp / "bin"
        log = self.tmp / "tcc.log"
        (bin_dir / "tccutil").write_text(f"#!/bin/sh\necho \"$*\" >>'{log}'\n")
        (bin_dir / "security").write_text("#!/bin/sh\nfor a; do last=$a; done\n"
                                          "[ \"$1\" = create-keychain ] && : >\"$last\"\nexit 0\n")
        for tool in ("tccutil", "security"):
            (bin_dir / tool).chmod(0o755)
        self.env.update(SIDE_INSTANCE_TCCUTIL=str(bin_dir / "tccutil"), SIDE_INSTANCE_SECURITY=str(bin_dir / "security"),
                        SIDE_INSTANCE_BOOT_ID="1",
                        SIDE_INSTANCE_FRESH_PATH="/Users/me/.local/bin:/opt/homebrew/bin:/usr/bin")

    def nightly_with_helper(self) -> Path:
        app = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        helper = app / "Contents/Library/cmux NIGHTLY Helper.app"
        (helper / "Contents/MacOS").mkdir(parents=True)
        exe = helper / "Contents/MacOS/cmux-screen-sharing"
        exe.write_text("#!/bin/sh\n")
        exe.chmod(0o755)
        with open(helper / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.screen-sharing"}, f)
        return app

    def make_fresh(self, app: Path) -> dict:
        subprocess.run(["bash", str(remake.SCRIPT), "make", "pr-1", "--from", str(app), "--fresh", "--label", "cmux fresh"],
                       env=self.env, check=True, capture_output=True, text=True)
        marker = self.tmp / "side/pr-1/.side-instance"
        return dict(line.split("=", 1) for line in marker.read_text().splitlines())

    def test_each_fresh_make_is_a_new_identity_with_its_own_helper_and_home(self):
        app = self.nightly_with_helper()
        first = self.make_fresh(app)
        copy = Path(first["app"])
        plist = plistlib.load(open(copy / "Contents/Info.plist", "rb"))
        env = plist["LSEnvironment"]
        side = (self.tmp / "side").resolve()
        self.assertEqual(env["HOME"], str(side / "pr-1/home"))
        # From zero resets config and sign-ins, never hides installed CLIs (Leo, 2026-12-08: "i saw "install" for
        # claude and codex and it was a bit weird since they were already installed"): the account's PATH.
        self.assertNotIn("ACPMUX_HARNESS_SEARCH", env)
        self.assertEqual(env["PATH"], "/Users/me/.local/bin:/opt/homebrew/bin:/usr/bin")
        self.assertTrue((self.tmp / "side/pr-1/home/Library/Keychains/login.keychain-db").exists())
        lib = copy / "Contents/Library"
        self.assertEqual(sorted(p.name for p in lib.iterdir()), ["cmux fresh Helper.app"])
        helper = plistlib.load(open(lib / "cmux fresh Helper.app/Contents/Info.plist", "rb"))
        self.assertEqual(helper["CFBundleIdentifier"], first["helper"])
        self.assertRegex(first["helper"], r"^com\.cmuxterm\.app\.side-pr-1-[0-9a-f]{6}-f[0-9a-f]{6}\.screen-sharing$")
        self.assertEqual(first["fresh"], "1")
        tcc = (self.tmp / "tcc.log").read_text()
        self.assertIn(f"reset All {first['bundle']}", tcc)
        self.assertIn(f"reset All {first['helper']}", tcc)
        # The CLI follows the copy's HOME, and the app's acpmux home under the account's.
        out = subprocess.run(["bash", str(remake.SCRIPT), "cli-env", "pr-1"], env=self.env, check=True,
                             capture_output=True, text=True).stdout
        self.assertIn(f"HOME={side}/pr-1/home", out)
        self.assertIn(f".acpmux/builds/{first['key']}", out)
        second = self.make_fresh(app)
        self.assertNotEqual(first["bundle"], second["bundle"])
        self.assertNotEqual(first["helper"], second["helper"])
        self.assertIn(f"delete {first['bundle']}", (self.tmp / "defaults.log").read_text())

    def test_fresh_never_restores_a_kept_session(self):
        app = self.nightly_with_helper()
        self.make(app)
        config = self.tmp / "side/pr-1/config/cmux-next.json"
        config.write_text('{"cloud":{"autoCloud":true}}\n')
        subprocess.run(["bash", str(remake.SCRIPT), "remove", "pr-1", "--keep-sign-in"], env=self.env, check=True,
                       capture_output=True, text=True)
        self.make_fresh(app)
        self.assertFalse(config.exists())
        self.assertFalse((self.tmp / "side/.kept-sign-in/pr-1").exists())

    def test_remove_resets_the_fresh_copys_tcc_rows(self):
        ident = self.make_fresh(self.nightly_with_helper())
        (self.tmp / "tcc.log").write_text("")
        subprocess.run(["bash", str(remake.SCRIPT), "remove", "pr-1"], env=self.env, check=True, capture_output=True,
                       text=True)
        tcc = (self.tmp / "tcc.log").read_text()
        self.assertIn(f"reset All {ident['bundle']}", tcc)
        self.assertIn(f"reset All {ident['helper']}", tcc)


# The inherited tests run once, in their own file.
for _name in [n for n in dir(remake.SideInstanceRemakeTests) if n.startswith("test_")]:
    setattr(SideInstanceFreshTests, _name, None)

if __name__ == "__main__":
    unittest.main()
