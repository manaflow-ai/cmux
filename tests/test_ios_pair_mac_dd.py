#!/usr/bin/env python3
"""ios_pair_mac_dd.py: pair-e2e keeps one Mac DerivedData per slot and reuses it for a rerun of the same tree.

#74771 run 21 (f2e6e6dd, the tree of run 20's f9726c71) built the whole Mac app again on cmux25, about 46 min
(2026-12-06): cmux-next-ios-sim.sh deleted $work/mac-dd at the end of every run and its tag carried the run's PID.

Run: python3 tests/test_ios_pair_mac_dd.py
"""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios_pair_mac_dd.py"
TREE, OTHER = "a" * 40, "b" * 40
XCODE = "Xcode 27.2 Build version 27C5050a "


def tool(*args):
    done = subprocess.run([sys.executable, "-I", str(SCRIPT), *map(str, args)], capture_output=True, text=True)
    return done.returncode, done.stdout.strip(), done.stderr


class PairMacDerivedData(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "test-dd"
        self.root.mkdir()

    def built(self, tag, tree=TREE, xcode=XCODE):
        """A passed build of TREE kept in the slot: the app reload.sh made and the key the step wrote after it."""
        app = self.root / "mac-dd/Build/Products/Debug" / f"cmux DEV {tag}.app" / "Contents"
        app.mkdir(parents=True)
        self.assertEqual(tool("keep", self.root, tree, xcode, tag, "f9726c71" + "0" * 32)[0], 0)
        return app.parent

    def test_a_rerun_of_the_same_tree_reuses_the_tag_and_its_derived_data(self):
        self.built("iospair-f9726c71-4242")
        key = json.loads((self.root / "mac-dd.key").read_text())
        self.assertEqual((key["tree"], key["tag"], key["xcode"]), (TREE, "iospair-f9726c71-4242", XCODE))
        code, out, err = tool("pick", self.root, TREE, XCODE, "iospair-f2e6e6dd-777")
        self.assertEqual((code, out), (0, "reuse iospair-f9726c71-4242"), err)
        self.assertTrue((self.root / "mac-dd").is_dir())

    def test_another_tree_or_xcode_starts_fresh_and_leaves_none_behind(self):
        for tree, xcode in ((OTHER, XCODE), (TREE, "Xcode 27.3 Build version 27D1 ")):
            self.built("iospair-f9726c71-4242")
            code, out, _ = tool("pick", self.root, tree, xcode, "iospair-0123abcd-9")
            self.assertEqual((code, out), (0, "fresh iospair-0123abcd-9"))
            self.assertFalse((self.root / "mac-dd").exists(), "the other tree's DerivedData was kept: two per slot")
            self.assertFalse((self.root / "mac-dd.key").exists())

    def test_a_checkout_with_changes_keeps_nothing(self):
        # The step passes no tree when the checkout has tracked changes over HEAD (an ios-live patch).
        self.built("iospair-f9726c71-4242")
        self.assertEqual(tool("pick", self.root, "", XCODE, "iospair-0123abcd-9")[1], "fresh iospair-0123abcd-9")
        self.assertFalse((self.root / "mac-dd").exists())
        tool("keep", self.root, "", XCODE, "iospair-0123abcd-9", "c" * 40)
        self.assertFalse((self.root / "mac-dd.key").exists())

    def test_no_reuse_without_a_passed_build(self):
        # No key (the build was cut short or failed: the step removes it before building), no app, a foreign tag, or
        # the rig keychain a SIGKILLed run left beside the app (RigKeychain.start would refuse it).
        cases = {
            "no key": lambda app: (self.root / "mac-dd.key").unlink(),
            "no app": lambda app: app.rename(app.with_name("gone.app")),
            "a foreign tag": lambda app: (self.root / "mac-dd.key").write_text(json.dumps(
                {"tree": TREE, "xcode": XCODE, "tag": "livepair-cmux25-1"})),
            "a rig keychain left behind": lambda app: (app.parent / "pair-rig-keychain-iospair-f9726c71-4242").mkdir(),
        }
        for why, spoil in cases.items():
            spoil(self.built("iospair-f9726c71-4242"))
            self.assertEqual(tool("pick", self.root, TREE, XCODE, "iospair-0123abcd-9")[1], "fresh iospair-0123abcd-9", why)
            self.assertFalse((self.root / "mac-dd").exists(), why)

    def test_room(self):
        self.assertEqual(tool("room", self.root / "mac-dd", 0)[0], 0)
        code, out, _ = tool("room", self.root / "mac-dd", 10 ** 9)
        self.assertEqual(code, 1)
        self.assertIn("GiB free, under the 1000000000 GiB a kept Mac DerivedData leaves free", out)

    def test_the_sim_script_keeps_reuses_and_bounds_it(self):
        text = (ROOT / "scripts/ci/cmux-next-ios-sim.sh").read_text()
        pick = text.index("ios_pair_mac_dd.py pick")
        # The tag is picked before the phone build, which takes it as its dev tag.
        self.assertLess(pick, text.index('build_settings+=("CMUX_MOBILE_DEV_TAG=.$mac_tag")'))
        self.assertIn("git diff --quiet --ignore-submodules=all HEAD --", text)
        # The key goes before the build and comes back only after it passed; a failed reuse builds from nothing.
        build = text[text.index('mac_dd="$work/mac-dd"'):text.index("cmux_next_pair_e2e.py --mac-app")]
        self.assertIn('rm -f "$dd_root/mac-dd.key"', build)
        self.assertLess(build.index("./scripts/reload.sh"), build.index("ios_pair_mac_dd.py keep"))
        self.assertIn('if [[ $status -ne 0 && "$mac_dd_how" == reuse ]]; then', build)
        # The EXIT keeps it only with its key and room, else removes it, as every run's was.
        cleanup = text[text.index("cleanup() {"):text.index("# Cloud routing payloads contain")]
        self.assertIn('-f "$dd_root/mac-dd.key"', cleanup)
        self.assertIn("ios_pair_mac_dd.py room", cleanup)
        self.assertIn('rm -rf "$mac_dd"', cleanup)
        # ios-live's disk trim removes it first.
        host = (ROOT / "scripts/ios-live/host.sh").read_text()
        self.assertIn('for rel in ("test-dd/mac-dd", "test-src/cmux-tui/target", "test-dd"):', host)


if __name__ == "__main__":
    unittest.main()
