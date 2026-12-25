#!/usr/bin/env python3
"""scripts/cmux-next/check-floor-imports.py: a strong import the floor OS does not export is caught, for any API.

The case that found it: `os.Logger.isEnabled(type:)` compiles at the macOS 14 floor (the SDK says macOS 11) but macOS
26.3's libswiftos lacks `_$s2os6LoggerV9isEnabled4type...`, so the app died at launch there (run 46815048731). The
fixtures are `dyld_info`'s real output format for a two-line program built with `swiftc -target arm64-apple-macos14.0`.
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("check_floor_imports", ROOT / "scripts/cmux-next/check-floor-imports.py")
cfi = importlib.util.module_from_spec(spec)
assert spec and spec.loader
sys.modules["check_floor_imports"] = cfi
spec.loader.exec_module(cfi)

IS_ENABLED = "_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF"

DYLD = f"""\
fl [arm64]:
    -imports:
      0x0000  {IS_ENABLED}  (from libswiftos)
      0x0001  _$s2os6LoggerV9subsystem8categoryACSS_SStcfC  (from libswiftos)
      0x0002  _$sSbN  (from libswiftCore)
      0x0003  _$s2os9NewerThingVMa [weak-import] (from libswiftos)
      0x0004  _NSNewerFoundationThing  (from Foundation)
      0x0005  _$s8Dispatch9NewerTypeVMa  (from libswiftDispatch)
      0x0006  _$s9CmuxStuff1xyF  (from CmuxStuff)
fl [arm64]:
    -linked_dylibs:
        attributes     load path
                       /usr/lib/libSystem.B.dylib
                       /usr/lib/swift/libswiftCore.dylib
        weak-link      /usr/lib/swift/libswiftDispatch.dylib
                       /usr/lib/swift/libswiftos.dylib
                       /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation
                       @rpath/CmuxStuff.framework/Versions/A/CmuxStuff
"""
IMPORTS, LIBS = cfi.parse_dyld_imports(DYLD)

# macOS 26.3's libswiftos: no isEnabled.
OLD_OS = {
    "/usr/lib/swift/libswiftos.dylib": ({"_$s2os6LoggerV9subsystem8categoryACSS_SStcfC"}, []),
    "/usr/lib/swift/libswiftCore.dylib": ({"_$sSbN"}, []),
    "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation":
        (set(), ["/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"]),
    "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation": ({"_NSNewerFoundationThing"}, []),
}


def exports(table):
    return cfi.closure(lambda install: table.get(install))


class CheckFloorImportsTests(unittest.TestCase):
    def test_a_symbol_the_floor_lacks_is_caught(self) -> None:
        found = cfi.missing(IMPORTS, LIBS, exports(OLD_OS))
        self.assertEqual(found, [(IS_ENABLED, "/usr/lib/swift/libswiftos.dylib")])

    def test_the_fixed_import_set_passes(self) -> None:
        fixed = [(s, lib) for s, lib in IMPORTS if s != IS_ENABLED]
        self.assertEqual(cfi.missing(fixed, LIBS, exports(OLD_OS)), [])

    def test_weak_imports_weak_libraries_and_bundle_libraries_are_not_checked(self) -> None:
        self.assertNotIn("_$s2os9NewerThingVMa", [s for s, _ in IMPORTS])
        self.assertTrue(LIBS["libswiftDispatch"][1])
        self.assertFalse(LIBS["libswiftos"][1])
        self.assertEqual(LIBS["CmuxStuff"][0], "@rpath/CmuxStuff.framework/Versions/A/CmuxStuff")

    def test_a_reexported_librarys_symbol_counts(self) -> None:
        found = cfi.missing([("_NSNewerFoundationThing", "Foundation")], LIBS, exports(OLD_OS))
        self.assertEqual(found, [])

    def test_a_library_the_floor_lacks_is_reported(self) -> None:
        found = cfi.missing([("_x", "libswiftos")], LIBS, exports({}))
        self.assertEqual(found, [("<library>", "/usr/lib/swift/libswiftos.dylib")])

    def test_dyld_info_output_parses(self) -> None:
        text = ("/usr/lib/swift/libswiftos.dylib [arm64e]:\n    -exports:\n        offset      symbol\n"
                f"        0x00010C80  {IS_ENABLED}\n"
                "        [re-export] ___chkstk_darwin (____chkstk_darwin from libsystem_pthread)\n"
                "/System/Library/Frameworks/Foundation.framework/Foundation [arm64e]:\n    -linked_dylibs:\n"
                "        attributes     load path\n        re-export      /usr/lib/libobjc.A.dylib\n"
                "        weak-link      /System/Library/PrivateFrameworks/X.framework/Versions/A/X\n")
        self.assertEqual(cfi.parse_dyld_exports(text), ({IS_ENABLED, "___chkstk_darwin"}, ["/usr/lib/libobjc.A.dylib"]))

    def test_tbd_stubs_parse(self) -> None:
        text = """--- !tapi-tbd
tbd-version:     4
targets:         [ x86_64-macos, arm64e-macos ]
install-name:    '/usr/lib/swift/libswiftos.dylib'
reexported-libraries:
  - targets:         [ x86_64-macos, arm64e-macos ]
    libraries:       [ '/usr/lib/libobjc.A.dylib' ]
exports:
  - targets:         [ x86_64-macos, arm64e-macos ]
    symbols:         [ '_$s2os6LoggerV9subsystem8categoryACSS_SStcfC',
                       _plain_symbol ]
    objc-classes:    [ OSThing ]
undefineds:
  - targets:         [ arm64e-macos ]
    symbols:         [ _not_an_export ]
...
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64e-macos ]
install-name:    '/usr/lib/system/libsystem_c.dylib'
exports:
  - targets:         [ arm64e-macos ]
    symbols:         [ _printf ]
...
"""
        docs = cfi.parse_tbd(text)
        symbols, reexports = docs["/usr/lib/swift/libswiftos.dylib"]
        self.assertEqual(symbols, {"_$s2os6LoggerV9subsystem8categoryACSS_SStcfC", "_plain_symbol",
                                   "_OBJC_CLASS_$_OSThing", "_OBJC_METACLASS_$_OSThing"})
        self.assertEqual(reexports, ["/usr/lib/libobjc.A.dylib"])
        self.assertEqual(docs["/usr/lib/system/libsystem_c.dylib"], ({"_printf"}, []))

    def test_a_folded_overlays_previous_symbols_count_for_its_old_path(self) -> None:
        text = """--- !tapi-tbd
tbd-version:     4
install-name:    '/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit'
exports:
  - targets:         [ arm64e-macos ]
    symbols:         [ '$ld$previous$/usr/lib/swift/libswiftWebKit.dylib$$1$10.16$15.4$_$sSo18WKPDFConfigurationC6WebKitE4rectSo6CGRectVSgvg$',
                       _WKThing ]
...
"""
        docs = cfi.parse_tbd(text)
        self.assertEqual(docs["/usr/lib/swift/libswiftWebKit.dylib"][0],
                         {"_$sSo18WKPDFConfigurationC6WebKitE4rectSo6CGRectVSgvg"})
        self.assertIn("_WKThing", docs["/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit"][0])

    def test_short_names_match_nm(self) -> None:
        self.assertEqual(cfi.short_name("/usr/lib/swift/libswiftos.dylib"), "libswiftos")
        self.assertEqual(cfi.short_name("/usr/lib/libSystem.B.dylib"), "libSystem")
        self.assertEqual(cfi.short_name("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"), "Foundation")


if __name__ == "__main__":
    sys.exit(unittest.main())
