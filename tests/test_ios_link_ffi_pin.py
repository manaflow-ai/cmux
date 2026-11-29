#!/usr/bin/env python3
"""A rebuilt CmuxMobileLinkFFI.xcframework keeps the seed's times only where its bytes are the seed's."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ios_link_ffi_pin as pin

SEED_NS = 1_767_225_600_000_000_000  # 202601010000, the seed's pinned time


def framework(root: Path, header: str, library: bytes) -> Path:
    xcf = root / "CmuxMobileLinkFFI.xcframework"
    slice_ = xcf / "ios-arm64/CmuxMobileLinkFFI.framework"
    (slice_ / "Headers").mkdir(parents=True)
    (slice_ / "Modules").mkdir()
    (xcf / "Info.plist").write_text("<plist/>")
    (slice_ / "Headers/CmuxMobileLinkFFI.h").write_text(header)
    (slice_ / "Modules/module.modulemap").write_text("framework module CmuxMobileLinkFFI {}")
    (slice_ / "CmuxMobileLinkFFI").write_bytes(library)
    return xcf


class PinFrameworkTimes(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.seed = framework(self.root / "seed", "int f(void);", b"lib-1")
        for path in [self.seed, *self.seed.rglob("*")]:
            os.utime(path, ns=(SEED_NS, SEED_NS))
        self.recorded = pin.record(self.seed)

    def mtime(self, xcf, relative):
        return (xcf / relative).stat().st_mtime_ns

    def test_unchanged_headers_and_modulemap_take_the_seed_time_and_a_changed_library_does_not(self):
        built = framework(self.root / "built", "int f(void);", b"lib-2")

        restored, changed = pin.replay(built, self.recorded)

        slice_ = "ios-arm64/CmuxMobileLinkFFI.framework/"
        for relative in ("Info.plist", slice_ + "Headers/CmuxMobileLinkFFI.h", slice_ + "Modules/module.modulemap",
                         slice_ + "Headers", slice_.rstrip("/"), ""):
            self.assertEqual(self.mtime(built, relative), SEED_NS, relative)
        self.assertNotEqual(self.mtime(built, slice_ + "CmuxMobileLinkFFI"), SEED_NS)
        self.assertEqual(changed, 1)
        self.assertEqual(restored, len(self.recorded) - 1)

    def test_a_changed_header_keeps_its_new_time(self):
        built = framework(self.root / "built", "int g(void);", b"lib-1")
        header = "ios-arm64/CmuxMobileLinkFFI.framework/Headers/CmuxMobileLinkFFI.h"

        pin.replay(built, self.recorded)

        self.assertNotEqual(self.mtime(built, header), SEED_NS)

    def test_a_folder_with_a_new_file_keeps_its_new_time(self):
        built = framework(self.root / "built", "int f(void);", b"lib-1")
        (built / "ios-arm64/CmuxMobileLinkFFI.framework/Headers/Extra.h").write_text("")
        headers = "ios-arm64/CmuxMobileLinkFFI.framework/Headers"

        pin.replay(built, self.recorded)

        self.assertNotEqual(self.mtime(built, headers), SEED_NS)

    def test_the_cli_round_trips_through_a_manifest(self):
        manifest = self.root / "link-ffi-files.json"
        built = framework(self.root / "built", "int f(void);", b"lib-1")
        script = str(ROOT / "scripts/ci/ios_link_ffi_pin.py")
        subprocess.run([sys.executable, "-I", script, "record", str(self.seed), str(manifest)], check=True)
        out = subprocess.run([sys.executable, "-I", script, "replay", str(built), str(manifest)],
                             check=True, capture_output=True, text=True).stdout
        self.assertIn("0 changed", out)
        self.assertEqual(self.mtime(built, "Info.plist"), SEED_NS)


class Wiring(unittest.TestCase):
    def test_the_seed_records_and_the_verdict_replays_after_a_miss_before_the_stamp(self):
        seed = (ROOT / ".github/workflows/ios-fast-verdict-seed.yml").read_text()
        self.assertIn('ios_link_ffi_pin.py record cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework "$DD_ROOT/link-ffi-files.json"', seed)
        self.assertLess(seed.index("touch -h -t 202601010000"), seed.index("ios_link_ffi_pin.py record"))
        verdict = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        replay = verdict.index("ios_link_ffi_pin.py replay")
        self.assertLess(verdict.index("bash scripts/ci/ios_link_ffi.sh 8"), replay)
        self.assertLess(replay, verdict.index('> "$stamp"'))


if __name__ == "__main__":
    unittest.main()
