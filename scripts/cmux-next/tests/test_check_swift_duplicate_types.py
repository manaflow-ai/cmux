#!/usr/bin/env python3
"""check-swift-duplicate-types.py: a type two pull requests each add to one module is caught from
the sources, before a compile (2026-12-05: #75012 and #74898 each added
`MobileHostSupervisor.SessionExposureError`; the nightly a53b5c9 did not compile until #75227),
and what Swift allows twice is left alone."""

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "check-swift-duplicate-types.py"
SPEC = importlib.util.spec_from_file_location("check_swift_duplicate_types", SCRIPT)
assert SPEC and SPEC.loader
check = importlib.util.module_from_spec(SPEC)
sys.modules["check_swift_duplicate_types"] = check
SPEC.loader.exec_module(check)


def found(*sources: str) -> dict:
    with tempfile.TemporaryDirectory() as tmp:
        files = []
        for n, source in enumerate(sources):
            path = Path(tmp) / f"F{n}.swift"
            path.write_text(source, encoding="utf-8")
            files.append(path)
        return {key[0]: len(places) for key, places in check.duplicates(files).items()}


class DuplicateTypes(unittest.TestCase):
    def test_the_sessionexposureerror_break_is_caught(self):
        one = """public import Foundation

extension MobileHostSupervisor {
    /// Why ``setSessionExposure(sessionID:allowed:)`` did not apply a change.
    public enum SessionExposureError: Error, LocalizedError, Equatable, Sendable {
        case hostUnavailable
        case rejected(String)
        public var errorDescription: String? {
            switch self { case .hostUnavailable: return "not running {" ; default: return "}" }
        }
    }
}
"""
        self.assertEqual(found(one, one.replace("apply a change", "change it")),
                         {"MobileHostSupervisor.SessionExposureError": 2})

    def test_a_nested_type_and_the_same_type_in_an_extension_are_one_scope(self):
        self.assertEqual(
            found("final class Host {\n    struct Reply {}\n}\n",
                  "extension Host {\n    struct Reply {}\n}\n"),
            {"Host.Reply": 2},
        )

    def test_file_scope_types_and_typealiases_twice(self):
        self.assertEqual(found("struct Row {}\ntypealias Key = String\n",
                               "enum Row {}\ntypealias Key = Int\n"),
                         {"Row": 2, "Key": 2})

    def test_one_declaration_each_is_clean(self):
        self.assertEqual(found("struct A {}\nextension A { enum B {} }\n",
                               "struct C {}\nextension A { enum D {} }\n"), {})

    def test_what_swift_allows_twice_is_left_alone(self):
        # private and fileprivate: the file is the scope.
        self.assertEqual(found("private struct Keys {}\n", "fileprivate enum Keys {}\n"), {})
        self.assertEqual(found("extension A { private enum Keys {} }\n",
                               "extension A { private enum Keys {} }\n"), {})
        # A type local to a function or a closure.
        self.assertEqual(found("func f() { struct Local {} }\n",
                               "func g() { struct Local {} }\nlet x = { () -> Int in enum E {}; return 1 }\n"),
                         {})
        # The branches of one #if.
        self.assertEqual(found("#if os(macOS)\nstruct Pane {}\n#else\nstruct Pane {}\n#endif\n"), {})
        # Scoped imports.
        self.assertEqual(found("import typealias Daemon.SurfaceID\nimport struct A.B\n",
                               "@preconcurrency import typealias Daemon.SurfaceID\n"), {})
        # Constrained extensions with different clauses.
        self.assertEqual(found("extension Box where T == Int { struct Item {} }\n",
                               "extension Box where T == String { struct Item {} }\n"), {})
        # Words and braces inside comments and strings.
        self.assertEqual(found('// struct Fake {\nlet s = "struct Fake { }"\n/* enum Fake { */\nstruct Real {}\n',
                               'let t = """\nstruct Fake {\n"""\nlet u = "\\(f("{"))"\n'), {})

    def test_the_same_branch_of_one_if_twice_is_caught(self):
        # The same branch in two files compiles together: caught. Different conditions: left alone.
        self.assertEqual(found("#if DEBUG\nstruct Probe {}\n#endif\n", "#if DEBUG\nstruct Probe {}\n#endif\n"),
                         {"Probe": 2})
        self.assertEqual(found("#if os(iOS)\nstruct Probe {}\n#endif\n", "#if os(macOS)\nstruct Probe {}\n#endif\n"),
                         {})
        self.assertEqual(found("#if DEBUG\nstruct Probe {}\nstruct Probe {}\n#endif\n"), {"Probe": 2})

    def test_main_names_each_place_and_exits_1(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "A.swift", Path(tmp) / "B.swift"
            a.write_text("struct Twice {}\n", encoding="utf-8")
            b.write_text("\n\nstruct Twice {}\n", encoding="utf-8")
            self.assertEqual(check.main([str(a), str(b)]), 1)
            b.write_text("struct Once {}\n", encoding="utf-8")
            self.assertEqual(check.main([str(a), str(b)]), 0)


class Wave9TwoPassAndPoolTests(unittest.TestCase):
    @staticmethod
    def _load_mod():
        import importlib.util

        script = Path(__file__).resolve().parents[1] / "check-swift-duplicate-types.py"
        spec = importlib.util.spec_from_file_location("wave9_sdt_mod", script)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod, script

    def test_python39_ast_and_managed_fork_pool_lifecycle(self) -> None:
        import ast
        from unittest import mock

        mod, script = self._load_mod()
        ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))

        fake_ok = mock.MagicMock()
        fake_ctx = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_ok
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
            with mod._managed_fork_pool(2) as pool:
                self.assertIs(pool, fake_ok)
        fake_ok.close.assert_called_once()
        fake_ok.terminate.assert_not_called()
        fake_ok.join.assert_called_once()

        fake_err = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_err
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
            with self.assertRaises(KeyboardInterrupt):
                with mod._managed_fork_pool(2) as pool:
                    self.assertIs(pool, fake_err)
                    raise KeyboardInterrupt("stop")
        fake_err.terminate.assert_called_once()
        fake_err.close.assert_not_called()
        fake_err.join.assert_called_once()

    def test_comment_gap_between_keyword_and_name_still_catches_duplicate_in_peer_file(self) -> None:
        mod, _ = self._load_mod()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            a = root / "A.swift"
            b = root / "B.swift"
            c = root / "C.swift"
            a.write_text("struct /* comment */ SharedType {}\n", encoding="utf-8")
            b.write_text("struct SharedType {}\n", encoding="utf-8")
            c.write_text("struct UniqueOnly {}\n", encoding="utf-8")
            dups = mod.duplicates([a, b, c], root)
            self.assertEqual(list(dups.keys()), [("SharedType", "", ())])
            self.assertEqual(dups[("SharedType", "", ())], ["A.swift:1", "B.swift:1"])

    def test_fast_strip_matches_general_strip_on_edge_cases(self) -> None:
        mod, _ = self._load_mod()
        samples = [
            'struct A { let url = "https://example.com" // "quote in comment"\n }\n',
            'let escaped = "a\\\"b"\nlet unterminated = "abc\nstruct B {}\n',
            'let eof_backslash = "abc\\',
            'struct Plain { let x = 1 }\n',
        ]
        for s in samples:
            fast = mod.strip(s)
            # Compare against general path by adding a dummy /* */ block comment and removing its spaces
            slow = mod.strip("/**/" + s)[4:]
            self.assertEqual(fast, slow, f"strip mismatch on {s!r}")


if __name__ == "__main__":
    unittest.main()
