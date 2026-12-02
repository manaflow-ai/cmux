#!/usr/bin/env python3
"""scripts/ci/floor_symbols.py: which imports it checks, and its lookup on this host (cmux#72783)."""
from __future__ import annotations

import importlib.util
import platform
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


@unittest.skipUnless(platform.system() == "Darwin", "dlsym of macOS dylibs")
class ResolverTests(unittest.TestCase):
    def test_present_and_missing(self) -> None:
        r = floor.Resolver()
        self.assertTrue(r.has("/usr/lib/libz.1.dylib", "_deflate"))
        self.assertFalse(r.has("/usr/lib/libz.1.dylib", "_no_such_symbol_cmux_72783"))
        self.assertIsNone(r.handle("/usr/lib/libno_such_dylib_cmux.dylib"))


if __name__ == "__main__":
    unittest.main()
