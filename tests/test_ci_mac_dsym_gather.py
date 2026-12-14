"""cmux-tui-mac-cargo-builds.sh gathers each cargo group's .dSYM as a real bundle, never as cargo's relative link.

With the builds at once, each group builds in target/groups/N, where cargo makes release/<bin>.dSYM a relative link
to deps/<bin>-<hash>.dSYM. The gather loop copied it with cp -Rp, which copies a link as a link, so
target/<triple>/release/<bin>.dSYM pointed at a deps/ dir that does not hold it. build_result.py pack then failed
(cmux run 49114832138: "acpmux-standalone.dSYM does not exist") and no at-once Mac leg stored a result.
"""
from __future__ import annotations

import importlib.util
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-tui-mac-cargo-builds.sh"
SPEC = importlib.util.spec_from_file_location("build_result_dsym_gather", ROOT / "scripts/ci/build_result.py")
build_result = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = build_result
SPEC.loader.exec_module(build_result)

TRIPLE = "x86_64-apple-darwin"


def gather_loop() -> str:
    match = re.search(r"^  for dsym in target/groups/.*?^  done$", SCRIPT.read_text(), re.M | re.S)
    assert match, "the dSYM gather loop moved; update this test"
    return match.group(0)


class DsymGather(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tui = self.root / "cmux-tui"
        group = self.tui / "target/groups/7" / TRIPLE / "release"
        dwarf = group / "deps/acpmux_standalone-0123abcd.dSYM/Contents/Resources/DWARF"
        dwarf.mkdir(parents=True)
        (dwarf / "acpmux-standalone").write_text("dwarf\n")
        (dwarf.parent.parent / "Info.plist").write_text("plist\n")
        # cargo's link, relative, as in a group's release dir.
        (group / "acpmux-standalone.dSYM").symlink_to("deps/acpmux_standalone-0123abcd.dSYM")
        (self.tui / "target" / TRIPLE / "release").mkdir(parents=True)
        (self.root / "dist").mkdir()
        (self.root / "dist" / "acpmux").write_text("bin\n")

    def run_gather(self):
        subprocess.run(["bash", "-c", f"set -euo pipefail\nt={TRIPLE}\n{gather_loop()}"], cwd=self.tui, check=True,
                       stdin=subprocess.DEVNULL, timeout=300)

    def test_the_gathered_dsym_is_a_real_bundle(self):
        self.run_gather()
        gathered = self.tui / "target" / TRIPLE / "release/acpmux-standalone.dSYM"
        self.assertFalse(gathered.is_symlink(), "gathered dSYM is still cargo's relative link")
        self.assertEqual((gathered / "Contents/Resources/DWARF/acpmux-standalone").read_text(), "dwarf\n")

    def test_pack_stores_the_gathered_dsym(self):
        self.run_gather()
        rel = f"cmux-tui/target/{TRIPLE}/release/acpmux-standalone.dSYM"
        manifest = build_result.pack(self.root / "store", "k", ["dist", rel], self.root,
                                     {"BUILD_RESULT_COMMIT": "a" * 40})
        self.assertIn(f"{rel}/Contents/Resources/DWARF/acpmux-standalone", manifest["files"])


if __name__ == "__main__":
    unittest.main()
