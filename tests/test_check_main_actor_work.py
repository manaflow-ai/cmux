"""check-main-actor-work.py: which lines count as main-actor code, and the blocking-call rules.

plans/cmux-next/main-thread-guarantee-DESIGN.md, layer 1. Each scope case here was a wrong answer of the lexical
tracker on feat-cmux-next (2026-11-15): a `nonisolated` function with a default closure argument
(TerminalLaunchFrames.writeOne) gave its isolation to that closure, so its body counted as main-actor code.
Run: python3 -I tests/test_check_main_actor_work.py
"""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("check_main_actor_work", ROOT / "scripts/cmux-next/check-main-actor-work.py")
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)


def row(site: str, ui_type: str | None = None, lines: int = 1) -> "check.Row":
    return check.Row("Fixture.swift", check.squash(site), "why", "unmeasured", ui_type, lines)


def hits(source: str, default_main: bool = True, rows: list | None = None) -> list[tuple[int, str]]:
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "Fixture.swift"
        path.write_text(source, encoding="utf-8")
        return [(line, rule) for line, rule, _ in check.scan_file(str(path), default_main, rows)]


WRITE = "synchronous file write or file-system change"


class ScopeTests(unittest.TestCase):
    def test_nonisolated_function_with_default_closure_argument_is_off_main(self):
        source = """final class Frames {
    nonisolated static func writeOne(_ data: Data, to url: URL,
                                     stillWanted: () -> Bool = { true }) {
        try? data.write(to: url)
    }
    func onMain(_ data: Data, _ url: URL) {
        try? data.write(to: url)
    }
}
"""
        self.assertEqual(hits(source), [(7, WRITE)])

    def test_detached_closure_in_parentheses_is_off_main_and_the_await_after_it_is_main(self):
        source = """func load(path: String) async {
    guard let data = await Task.detached(operation: { try? Data(contentsOf: URL(filePath: path)) }).value,
          let object = try? JSONSerialization.jsonObject(with: data) else { return }
    _ = object
}
"""
        self.assertEqual(hits(source), [(3, "JSON / property-list decode")])

    def test_background_work_lane_closure_is_off_main(self):
        source = """func save(_ data: Data, _ url: URL) async throws {
    try await work.run(.userBlocking, mayBlock: .files) { try data.blockingWrite(to: url, options: .atomic) }
    work.post(.utility, mayBlock: .files) {
        try? FileManager.default.removeItem(at: url)
    }
    try data.blockingWrite(to: url)
}
"""
        self.assertEqual(hits(source), [(6, WRITE)])

    def test_nonisolated_property_with_closure_in_parentheses_ends_at_its_line(self):
        # DaemonRecovery.swift's shape: the property's `{` is in its parentheses, and it has no body.
        source = """final class C {
    private nonisolated let m = Mutex<@Sendable () -> Bool>({ true })
    func f() {
        let d = try JSONDecoder().decode(T.self, from: data)
    }
}
"""
        self.assertEqual(hits(source), [(4, "JSON / property-list decode")])

    def test_main_actor_closure_in_parentheses_inside_nonisolated_code_is_main(self):
        source = """nonisolated func f(_ d: Data, _ u: URL) {
    run(handler: { @MainActor in
        try? d.write(to: u)
    })
}
"""
        self.assertEqual(hits(source), [(3, WRITE)])

    def test_nonisolated_target_default_is_off_main(self):
        self.assertEqual(hits("func f(_ d: Data, _ u: URL) { try? d.write(to: u) }\n", default_main=False), [])


class BlockingRuleTests(unittest.TestCase):
    def test_each_blocking_system_call_is_flagged_on_main(self):
        calls = {
            "SecItemCopyMatching(query as CFDictionary, &result)": "keychain call (securityd IPC; can wait on a prompt)",
            "SecTrustEvaluateWithError(trust, &error)": "trust evaluation (can fetch revocation over the network)",
            "AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)":
                "Accessibility IPC (waits up to 6 s on an app that does not answer)",
            "CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)": "window-server list query (CGWindowList*)",
            "getaddrinfo(host, nil, &hints, &info)": "DNS lookup",
            "waitpid(pid, &status, 0)": "child wait (waitpid blocks until the child exits)",
            "fsync(fd)": "fsync (waits for the disk)",
            "_ = Darwin.fsync(fd)": "fsync (waits for the disk)",
            "Darwin.waitpid(pid, &status, 0)": "child wait (waitpid blocks until the child exits)",
            "sqlite3_step(statement)": "SQLite statement",
            "try FileManager.default.removeItem(at: url)": WRITE,
            "try string.write(toFile: path, atomically: true, encoding: .utf8)": WRITE,
        }
        for call, rule in calls.items():
            with self.subTest(call=call):
                self.assertEqual(hits(f"func f() {{\n    {call}\n}}\n"), [(2, rule)])

    def test_scan_after_a_closed_one_line_loop_is_not_in_the_loop(self):
        # ActionRegistry.foldersLast (2026-12-14): its `hasPrefix` sat 8 lines under the `while` that closed the
        # function above it, and read as a scan inside that loop.
        source = ("func trim(_ items: inout [Int]) {\n    while items.last == 0 { items.removeLast() }\n}\n"
                  "func folders(_ names: [String]) -> [String] {\n    names.filter { $0.hasPrefix(\"folder.\") }\n}\n")
        self.assertEqual(hits(source), [])

    def test_scan_in_an_open_loop_body_is_flagged_and_the_window_ends_with_the_body(self):
        source = ("func f(_ s: String) {\n    var i = s.startIndex\n    while i < s.endIndex {\n"
                  "        if s[i...].hasPrefix(\"x\") { break }\n        i = s.index(after: i)\n    }\n"
                  "    _ = s.hasPrefix(\"y\")\n}\n")
        self.assertEqual(hits(source), [(4, check.LOOP_RULE)])

    def test_menu_remove_item_is_not_a_file_change(self):
        self.assertEqual(hits("func f(menu: NSMenu, item: NSMenuItem) {\n    menu.removeItem(item)\n    menu.removeItem(at: 0)\n}\n"), [])

    def test_untyped_row_silences_the_call_but_is_its_own_hit(self):
        # Lawrence, 2026-11-27: "The comment should have to name the UI type it touches, not how small the data is".
        source = "func f() {\n    try? Data().write(to: url)\n}\n"
        self.assertEqual(hits(source, rows=[row("try? Data().write(to: url)")]), [(2, check.UNTYPED_RULE)])

    def test_row_naming_an_appkit_or_core_animation_type_passes(self):
        for ui_type in ("NSView", "CATransaction"):
            with self.subTest(ui_type=ui_type):
                source = "func f() {\n    let p = Process()\n}\n"
                self.assertEqual(hits(source, rows=[row("let p = Process()", ui_type)]), [])

    def test_row_naming_a_data_type_is_untyped(self):
        for ui_type in ("NSData", "String", "", None):
            with self.subTest(ui_type=ui_type):
                source = "func f() {\n    let p = Process()\n}\n"
                self.assertEqual(hits(source, rows=[row("let p = Process()", ui_type)]), [(2, check.UNTYPED_RULE)])

    def test_untyped_row_counts_off_main_too(self):
        source = "nonisolated func f() {\n    fsync(fd)\n}\n"
        self.assertEqual(hits(source, rows=[row("fsync(fd)")]), [(2, check.UNTYPED_RULE)])

    def test_inline_comment_is_not_an_exemption(self):
        # RFD 0226 piece 3: an exemption is a row in main-actor-exemptions.toml; the comment path is gone.
        source = "func f() {\n    // main-actor-ok(NSView): why\n    let p = Process()\n}\n"
        found = hits(source)
        self.assertIn((2, check.INLINE_RULE), found)
        self.assertTrue(any(line == 3 for line, _ in found), found)

    def test_row_matching_no_line_or_two_is_stale(self):
        source = "func f() {\n    fsync(fd)\n    fsync(fd)\n}\n"
        self.assertIn((0, check.STALE_RULE), hits(source, rows=[row("fsync(other)", "NSView")]))
        self.assertIn((0, check.STALE_RULE), hits(source, rows=[row("fsync(fd)", "NSView")]))
        self.assertEqual(hits(source, rows=[row("fsync(fd)", "NSView", lines=2)]), [])

    def test_row_site_ignores_the_trailing_comment_and_spacing(self):
        source = 'func f() {\n    let   p = Process() // "x" launches\n    let u = "http://a" ; fsync(fd)\n}\n'
        self.assertEqual(hits(source, rows=[row("let p = Process()", "NSView"),
                                            row('let u = "http://a" ; fsync(fd)', "NSView")]), [])

    def test_exemptions_file_rows_load_and_bad_rows_stop(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / check.EXEMPTIONS
            path.parent.mkdir(parents=True)
            path.write_text('[[exemption]]\nfile = "A.swift"\nsite = "f(  x )"\nreason = "r"\nbound = "unmeasured"\n'
                            'ui_type = "NSView"\n', encoding="utf-8")
            loaded = check.load_exemptions(folder)
            self.assertEqual(loaded["A.swift"][0].site, "f( x )")
            self.assertTrue(loaded["A.swift"][0].typed)
            path.write_text('[[exemption]]\nfile = "A.swift"\nsite = "f()"\nreason = "r"\n', encoding="utf-8")
            with self.assertRaises(SystemExit):
                check.load_exemptions(folder)

    def test_repo_exemptions_file_has_no_stale_row(self):
        rows = check.load_exemptions(str(ROOT))
        self.assertTrue(rows)
        for relative, file_rows in rows.items():
            source = ROOT / relative
            self.assertTrue(source.exists(), relative)
            _, stale = check.row_lines(source.read_text(encoding="utf-8").split("\n"), file_rows)
            self.assertEqual(stale, [], relative)

    def test_same_calls_off_main_are_not_flagged(self):
        source = """nonisolated func f() {
    waitpid(pid, &status, 0)
    fsync(fd)
}
"""
        self.assertEqual(hits(source), [])


class Wave9FastTriggerAndSymlinkTests(unittest.TestCase):
    @staticmethod
    def _load_mod():
        import importlib.util

        script = Path(__file__).resolve().parents[1] / "scripts/cmux-next/check-main-actor-work.py"
        spec = importlib.util.spec_from_file_location("wave9_maw_mod", script)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod, script

    def test_python39_ast_all_needles_covered_and_managed_pool(self) -> None:
        import ast
        from unittest import mock

        mod, script = self._load_mod()
        ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))
        self.assertTrue(mod._USE_FAST_TRIGGER_B)
        for needle in mod._ALL_TRIGGER_NEEDLES_B:
            if needle == b"@MainActor":
                self.assertTrue(mod._has_trigger_b(b"@MainActor Task { }"))
                self.assertFalse(mod._has_trigger_b(b"@MainActor struct Clean {}"))
            elif needle in (b"while", b"repeat"):
                self.assertTrue(mod._has_trigger_b(needle + b" x.range(of: y)"))
                self.assertFalse(mod._has_trigger_b(needle + b" flag { step() }"))
            else:
                self.assertTrue(mod._has_trigger_b(b"prefix " + needle + b" suffix"), f"missing needle: {needle!r}")
        self.assertFalse(mod._has_trigger_b(b"struct Clean { let x = 1 }\n"))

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

    def test_scandir_skips_symlinked_dir_with_swift_ext(self) -> None:
        mod, _ = self._load_mod()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pkg = root / "Packages/macOS/CmuxNext"
            src = pkg / "Sources/App"
            ext = root / "external_dir"
            src.mkdir(parents=True)
            ext.mkdir()
            (pkg / "Package.swift").write_text(
                '.target(name: "App", swiftSettings: [.defaultIsolation(MainActor.self)])\n',
                encoding="utf-8",
            )
            (ext / "Leak.swift").write_text("func f() { _ = JSONDecoder() }\n", encoding="utf-8")
            (src / "Linked.swift").symlink_to(ext)
            (src / "Ok.swift").write_text("struct Ok {}\n", encoding="utf-8")
            hits = mod.collect(str(root))
            self.assertEqual(hits, {})


if __name__ == "__main__":
    unittest.main()
