#!/usr/bin/env python3
"""scripts/ci/floor_symbols.py: which imports it checks, and its lookup on this host (cmux#72783)."""
from __future__ import annotations

import gzip
import importlib.util
import json
import platform
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("floor_symbols", ROOT / "scripts/ci/floor_symbols.py")
floor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(floor)

IMPORTS = """\
/x/CmuxNextApp.framework/Versions/A/CmuxNextApp [arm64]:
    -imports:
      0x0000  _$sytWV  (from libswiftCore)
      0x00C0  _$sScI7FailureScI_s5ErrorTn [weak-import] (from libswift_Concurrency)
      0x01AB  _$s6Sentry0A3SDKC9isEnabledSbvgZ  (from Sentry)
      0x0222  _deflate  (from libz)
      0x0300  _$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF  (from libswiftos)
"""

LINKED = """\
/x/CmuxNextApp.framework/Versions/A/CmuxNextApp [arm64]:
    -linked_dylibs:
        attributes     load path
                       /System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftUI
                       @rpath/Sentry.framework/Versions/A/Sentry
                       /usr/lib/libz.1.dylib
        weak-link      /usr/lib/swift/libswiftos.dylib
"""


class ParseTests(unittest.TestCase):
    def test_strong_imports_only(self) -> None:
        got = floor.parse_imports(IMPORTS)
        self.assertIn(("_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF", "libswiftos"), got)
        self.assertIn(("_deflate", "libz"), got)
        self.assertNotIn("libswift_Concurrency", [src for _, src in got])  # [weak-import] binds to null, never crashes

    def test_linked_paths_and_leaves(self) -> None:
        paths = floor.parse_linked(LINKED)
        self.assertEqual(paths[-1], "/usr/lib/swift/libswiftos.dylib")
        self.assertIn("@rpath/Sentry.framework/Versions/A/Sentry", paths)
        self.assertEqual([floor.leaf(p) for p in paths], ["SwiftUI", "Sentry", "libz", "libswiftos"])


EXPORTS = """\
/usr/lib/swift/libswiftos.dylib [arm64e]:
    -exports:
        offset      symbol
        0x00001234  _$s2os6LoggerV5debugyyAA14OSLogMessageVF
        0x00005678  _os_log_type_enabled
    -linked_dylibs:
        attributes       load path
        re-export        /usr/lib/libobjc.A.dylib
"""


class SnapshotTests(unittest.TestCase):
    def test_parse_exports(self) -> None:
        self.assertEqual(floor.parse_exports(EXPORTS),
                         {"_$s2os6LoggerV5debugyyAA14OSLogMessageVF", "_os_log_type_enabled"})

    def test_against_a_record(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = f"{tmp}/r.json.gz"
            with gzip.open(path, "wt") as f:
                json.dump({"os": "26.3", "dylibs": {"/usr/lib/swift/libswiftos.dylib": [
                    "_$s2os6LoggerV5debugyyAA14OSLogMessageVF"]}}, f)
            snap = floor.Snapshot(path)
        self.assertEqual(snap.os, "26.3")
        self.assertTrue(snap.handle("/usr/lib/swift/libswiftos.dylib"))
        self.assertTrue(snap.has("/usr/lib/swift/libswiftos.dylib", "_$s2os6LoggerV5debugyyAA14OSLogMessageVF"))
        # The crash of cmux#72783: the 26.3 record has no Logger.isEnabled(type:).
        self.assertFalse(snap.has("/usr/lib/swift/libswiftos.dylib", "_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF"))
        self.assertIsNone(snap.handle("/System/Library/Frameworks/New.framework/Versions/A/New"))
        self.assertEqual(snap.unknown, {"/System/Library/Frameworks/New.framework/Versions/A/New"})


@unittest.skipUnless(platform.system() == "Darwin", "dlsym of macOS dylibs")
class ResolverTests(unittest.TestCase):
    def test_present_and_missing(self) -> None:
        r = floor.Resolver()
        self.assertTrue(r.has("/usr/lib/libz.1.dylib", "_deflate"))
        self.assertFalse(r.has("/usr/lib/libz.1.dylib", "_no_such_symbol_cmux_72783"))
        self.assertIsNone(r.handle("/usr/lib/libno_such_dylib_cmux.dylib"))


if __name__ == "__main__":
    unittest.main()
