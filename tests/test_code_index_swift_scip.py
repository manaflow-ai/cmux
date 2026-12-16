"""scripts/code-index/swift_scip.py: an index store's occurrences become SCIP a reader can answer callers from.

No Xcode needed: a fake store stands in for libIndexStore (the real one runs in the live-code seed job and in
scripts/measure/swift-scip-index.sh on a fleet Mac).
"""
from __future__ import annotations

import gzip
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("swift_scip", ROOT / "scripts/code-index/swift_scip.py")
swift_scip = importlib.util.module_from_spec(spec)
sys.modules["swift_scip"] = swift_scip
spec.loader.exec_module(swift_scip)
S = swift_scip

STRUCT, METHOD, PROTOCOL, EXT, FUNC = 6, 16, 8, 9, 12
SYMBOLS = {
    "s:4Demo5ModelV": ("Model", STRUCT, S.LANG_SWIFT),
    "s:4Demo5ModelV6reloadyyF": ("reload()", METHOD, S.LANG_SWIFT),
    "s:4Demo5ModelV4move2toyS_F": ("move(to:)", METHOD, S.LANG_SWIFT),
    "s:4Demo5ModelV4move2byyS_F": ("move(by:)", METHOD, S.LANG_SWIFT),
    "s:4Demo8LoadableP": ("Loadable", PROTOCOL, S.LANG_SWIFT),
    "s:e:s:4Demo5ModelV": ("Model", EXT, S.LANG_SWIFT),
    "s:4Demo5ModelV5helpyyF": ("help()", METHOD, S.LANG_SWIFT),
    "c:@F@ghostty_surface_new": ("ghostty_surface_new", FUNC, 0),
    "s:SS": ("String", STRUCT, S.LANG_SWIFT),  # an SDK type: no definition here
}


class FakeStore:
    def __init__(self, root: str):
        self.root = root

    def unit_names(self):
        return ["u1", "sdk"]

    def unit(self, name):
        if name == "sdk":
            return "Swift", True, [("r-sdk", "/sdk/String.swift")]
        return "Demo", False, [("r1", f"{self.root}/Sources/Demo/Model.swift"),
                               ("r2", f"{self.root}/.build/checkouts/x/Dep.swift")]

    def occurrences(self, record, symbols):
        symbols.update(SYMBOLS)
        if record != "r1":
            return [(1, 1, "s:SS", S.DEFINITION, [])]
        D, R, C = S.DEFINITION, S.REFERENCE, S.CALL
        return [
            (1, 8, "s:4Demo8LoadableP", D, []),
            (2, 8, "s:4Demo5ModelV", D, []),
            (2, 15, "s:4Demo8LoadableP", R, [(S.REL_BASEOF, "s:4Demo5ModelV")]),
            (3, 10, "s:4Demo5ModelV6reloadyyF", D, [(S.REL_CHILDOF, "s:4Demo5ModelV")]),
            (4, 9, "s:4Demo5ModelV4move2toyS_F", R | C, [(S.REL_CALLEDBY, "s:4Demo5ModelV6reloadyyF")]),
            (5, 9, "c:@F@ghostty_surface_new", R | C, [(S.REL_CALLEDBY, "s:4Demo5ModelV6reloadyyF")]),
            (6, 9, "s:SS", R, [(S.REL_CONTAINEDBY, "s:4Demo5ModelV6reloadyyF")]),
            (8, 10, "s:4Demo5ModelV4move2toyS_F", D, [(S.REL_CHILDOF, "s:4Demo5ModelV")]),
            (9, 10, "s:4Demo5ModelV4move2byyS_F", D, [(S.REL_CHILDOF, "s:4Demo5ModelV")]),
            (11, 1, "s:e:s:4Demo5ModelV", D, []),
            (11, 11, "s:4Demo5ModelV", R, [(S.REL_EXTENDEDBY, "s:e:s:4Demo5ModelV")]),
            (12, 10, "s:4Demo5ModelV5helpyyF", D, [(S.REL_CHILDOF, "s:e:s:4Demo5ModelV")]),
            (13, 5, "s:4Demo5ModelV6reloadyyF", R | C | S.IMPLICIT, []),
        ]


class SwiftScipTest(unittest.TestCase):
    def convert(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            index, stats = S.convert(FakeStore(str(root)), root, log=lambda *_: None)
            out = root / "swift.scip.gz"
            out.write_bytes(gzip.compress(index))
            return index, stats, S.check(out)

    def test_documents_are_the_checkouts_own_files(self):
        index, stats, checked = self.convert()
        self.assertEqual(stats["documents"], 1)  # not the SDK's, not a SwiftPM checkout's
        self.assertIn(b"Sources/Demo/Model.swift", index)

    def test_symbols_name_module_type_and_member(self):
        index, _stats, _checked = self.convert()
        self.assertIn(b"scip-swift swift cmux . Demo/Model#reload().", index)
        # Two functions with one base name in one type: told apart by their labels.
        self.assertIn(b"scip-swift swift cmux . Demo/Model#move(to).", index)
        self.assertIn(b"scip-swift swift cmux . Demo/Model#move(by).", index)
        # A member defined in an extension belongs to the extended type.
        self.assertIn(b"scip-swift swift cmux . Demo/Model#help().", index)
        # The FFI call keeps its C symbol; an SDK type with no definition here is left out.
        self.assertIn(b"scip-swift c cmux . ghostty_surface_new().", index)
        self.assertNotIn(b"String", index)
        self.assertIn(b"usr: s:4Demo5ModelV6reloadyyF", index)

    def test_callers_come_from_enclosing_ranges(self):
        _index, _stats, checked = self.convert()
        calls = "\n".join(checked["sample_calls"])
        self.assertIn("Demo/Model#reload(). -> scip-swift swift cmux . Demo/Model#move(to).", calls)
        self.assertIn("Demo/Model#reload(). -> scip-swift c cmux . ghostty_surface_new().", calls)
        self.assertEqual(checked["implementation_relationships"], 1)  # Model conforms to Loadable

    def test_implicit_occurrences_are_dropped(self):
        _index, stats, _checked = self.convert()
        self.assertEqual(stats["occurrences"], 10)


if __name__ == "__main__":
    unittest.main()
