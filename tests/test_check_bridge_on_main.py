"""check-bridge-on-main.py: a sync Rust bridge call in row code, and the whole settings file over the bridge.

The fixture is cmux#59531's shape (Leo, 2026-11-27: "can u guys take this thread:
https://manaflow-workspace.slack.com/archives/C0CG8V89NER/p1795759419492319"): `ChiefMascotPicks.picked` sent
`settings.fileRoot` to a `welcome.*` op, reached per row from the sidebar's `chiefAvatar:` closure. Both rules are
red on it and green on cmux#60927's fix (one key sent; the row reads a cache).
Run: python3 -I tests/test_check_bridge_on_main.py
"""
import importlib.util
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("check_bridge_on_main", ROOT / "scripts/cmux-next/check-bridge-on-main.py")
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)

RULE = """nonisolated func welcomeRule<In: Encodable, Out: Decodable>(_ op: String, _ input: In, fallback: @autoclosure () -> Out) -> Out {
    do { return try HomeRules.call(op, input) } catch { return fallback() }
}
"""

PICKS_BEFORE = """public final class ChiefMascotPicks {
    public func picked(_ chief: String?, in file: JSONValue?) -> String? {
        let input = PicksInput(chief: chief, picks: picks, file: file)
        let reply: PickedReply = welcomeRule("welcome.mascotPicked", input, fallback: PickedReply(picked: nil))
        return reply.picked
    }
}
"""

PICKS_AFTER = """public final class ChiefMascotPicks {
    public func picked(_ chief: String?, in file: JSONValue?) -> String? {
        let input = PicksInput(chief: chief, picks: picks, file: isDefault(chief) ? file.map(Self.mascotKey) : nil)
        let reply: PickedReply = welcomeRule("welcome.mascotPicked", input, fallback: PickedReply(picked: nil))
        return reply.picked
    }
}
"""

SERVICES = """final class AppServices {
    func chosenPicture(of chief: String?) -> URL? {
        chiefMascotPicks.picked(chief, in: settings?.fileRoot).flatMap { avatarURL(of: $0) }
    }
    var chiefFaces: [String: URL] {
        var out: [String: URL] = [:]
        for chief in chiefs { out[chief] = chosenPicture(of: chief) }
        return out
    }
}
"""

SIDEBAR_BEFORE = """final class SidebarBridge {
    func observe() {
        let rows = feed.laneRowSource(chiefAvatar: { [weak services] in SidebarChiefAvatar(home: services?.chiefFaces[$0]) })
    }
}
"""

SIDEBAR_AFTER = """final class SidebarBridge {
    func observe() {
        let rows = feed.laneRowSource(chiefAvatar: { [weak services] in SidebarChiefAvatar(home: services?.faceCache[$0]) })
    }
}
"""

VIEW = """struct ChiefRow: View {
    var body: some View {
        Text(HomeRules.callName(chief))
    }
}
struct ChiefList: View {
    let names: [String]
    var body: some View {
        ForEach(names, id: \\.self) { name in
            Text(welcomeRule("welcome.title", name, fallback: name))
        }
    }
}
struct Actions: View {
    var body: some View {
        Button(title) { welcomeRule("welcome.tap", 1, fallback: "") }
        Text(title).onTapGesture(count: 2) { _ = welcomeRule("welcome.double", 1, fallback: "") }
        Button(action: { _ = welcomeRule("welcome.action", 1, fallback: "") }) { Text(title) }
    }
}
struct Reviewed: View {
    var body: some View {
        // bridge-ok: one call per settings open, not per row
        Text(welcomeRule("welcome.once", 1, fallback: ""))
    }
}
"""


def run(files: dict[str, str]) -> dict[str, dict[str, list]]:
    with tempfile.TemporaryDirectory() as folder:
        sources = Path(folder) / check.PACKAGE / "Sources" / "App"
        sources.mkdir(parents=True)
        for name, text in files.items():
            (sources / name).write_text(text, encoding="utf-8")
        return {Path(f).name: rules for f, rules in check.collect(folder).items()}


class BridgeOnMainTests(unittest.TestCase):
    def test_59531_shape_is_red_on_both_rules(self):
        found = run({"WelcomeRule.swift": RULE, "ChiefMascotPicks.swift": PICKS_BEFORE,
                     "AppServices.swift": SERVICES, "SidebarBridge.swift": SIDEBAR_BEFORE})
        self.assertIn(check.FILE_RULE, found["AppServices.swift"])
        row = found["SidebarBridge.swift"][check.ROW_RULE]
        self.assertEqual(len(row), 1)
        self.assertIn("chiefAvatar: closure: chiefFaces -> chosenPicture -> picked -> Rust bridge", row[0][1])

    def test_60927_shape_is_green(self):
        found = run({"WelcomeRule.swift": RULE, "ChiefMascotPicks.swift": PICKS_AFTER,
                     "AppServices.swift": SERVICES, "SidebarBridge.swift": SIDEBAR_AFTER})
        self.assertNotIn("SidebarBridge.swift", found)
        self.assertNotIn(check.FILE_RULE, found.get("AppServices.swift", {}))

    def test_body_and_for_each_and_allow(self):
        found = run({"WelcomeRule.swift": RULE, "Views.swift": VIEW})
        lines = [line for line, _ in found["Views.swift"][check.ROW_RULE]]
        # ForEach's welcomeRule; `HomeRules.callName` is not a bridge call; a tap's handler runs per tap, not per
        # frame (WorkspaceTodoRow's beginEdit); bridge-ok skips
        self.assertEqual(lines, [10])

    def test_enum_case_pattern_and_dispatch_suspend_are_not_calls(self):
        # 2026-12-14 base reds: HomeRecipientSuggestionsView's cell matched `case .recipient(let item)` as a call of a
        # `recipient` function that reaches a rule, and ControlConnection.flush's `writeSource?.suspend()` as a call
        # of PaneController.suspend. Neither is a call of those; a real call in the same cell still is.
        rules = """final class Rules {
    func recipient(_ id: String) -> String { welcomeRule("welcome.recipient", id, fallback: id) }
    func suspend() { _ = welcomeRule("welcome.suspend", 1, fallback: 0) }
}
"""
        cells = """final class Cells {
    func cell(_ row: Row) -> NSView? {
        switch row {
        case .recipient(let item): return label(item)
        case .other, .recipient(let item): return label(item)
        }
    }
    func flush() {
        writeSource?.suspend()
    }
    func cellNamed(_ id: String) -> String {
        if case .recipient(let item) = row { return item }
        return recipient(id)
    }
}
"""
        found = run({"WelcomeRule.swift": RULE, "Rules.swift": rules, "Cells.swift": cells})
        lines = [line for line, _ in found["Cells.swift"][check.ROW_RULE]]
        self.assertEqual(lines, [13])

    def test_a_row_builders_press_handler_is_per_press(self):
        """TabGroupEditorPanel's `row(_:command:)` builds an AppKit row once and sets `row.onPress = { ... }`, which
        the row calls per press: a bridge call there runs per press, as in a Button's action. A bridge call in the
        builder itself still counts."""
        panel = """final class Panel {
    private func row(_ title: String) -> EditorRow {
        let row = EditorRow(title: title)
        row.onPress = { [weak self] in _ = welcomeRule("welcome.commit", 1, fallback: "") }
        row.subtitle = welcomeRule("welcome.subtitle", 1, fallback: "")
        return row
    }
}
"""
        found = run({"WelcomeRule.swift": RULE, "Panel.swift": panel})
        self.assertEqual([line for line, _ in found["Panel.swift"][check.ROW_RULE]], [5])


    def test_subscripted_file_root_is_not_the_whole_file(self):
        services = SERVICES.replace("settings?.fileRoot)", 'settings?.fileRoot["home"])')
        found = run({"WelcomeRule.swift": RULE, "ChiefMascotPicks.swift": PICKS_BEFORE, "AppServices.swift": services})
        self.assertNotIn(check.FILE_RULE, found.get("AppServices.swift", {}))

    def test_mask_keeps_length_and_lines(self):
        text = 'let a = "x(y" // c (\n/* {\n */ f("""\nq{\n""") #"r"#'
        masked = check.mask_code(text)
        self.assertEqual(len(masked), len(text))
        self.assertEqual(masked.count("\n"), text.count("\n"))
        self.assertNotIn("{", masked)

    def test_payload_ffi_from_headers_is_a_seed(self):
        """A `cmux_*` export that takes bytes or a C string, called straight from a row, is a sync bridge call;
        a scalar export (`cmux_motion_ease`) and the `_free` helper are not."""
        import subprocess
        header = """/* a doc comment naming cmux_not_a_decl(const char *x); */
int32_t cmux_layout_reducer_json(
    const uint8_t *request,
    size_t request_len,
    CmuxBytes *out);
double cmux_motion_ease(uint8_t curve, double t);
void cmux_layout_bytes_free(char *bytes);
"""
        row = """final class Feed {
    func flushRows() {
        _ = cmux_layout_reducer_json(ptr, len, &out)
        _ = cmux_motion_ease(1, 0.5)
    }
}
"""
        with tempfile.TemporaryDirectory() as folder:
            include = Path(folder) / "cmux-tui/crates/cmux-layout-reducer/include"
            include.mkdir(parents=True)
            (include / "cmux_layout_reducer.h").write_text(header, encoding="utf-8")
            sources = Path(folder) / check.PACKAGE / "Sources" / "App"
            sources.mkdir(parents=True)
            (sources / "Feed.swift").write_text(row, encoding="utf-8")
            subprocess.run(["git", "-C", folder, "init", "-q"], check=True)
            subprocess.run(["git", "-C", folder, "add", "-A"], check=True)
            self.assertEqual(check.payload_ffi(folder), ["cmux_layout_reducer_json"])
            hits = {Path(f).name: rules for f, rules in check.collect(folder).items()}
        lines = hits["Feed.swift"][check.ROW_RULE]
        self.assertEqual(len(lines), 1)
        self.assertIn("cmux_layout_reducer_json", lines[0][1])


    def test_parallel_summary_pool_matches_serial_and_skips_dir_symlinks(self):
        import os

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            sources = root / check.PACKAGE / "Sources" / "App"
            sources.mkdir(parents=True)
            ext_dir = root / "ext_dir"
            ext_dir.mkdir()
            os.symlink(ext_dir, sources / "FakeDir.swift")
            (sources / "WelcomeRule.swift").write_text(RULE, encoding="utf-8")
            (sources / "ChiefMascotPicks.swift").write_text(PICKS_BEFORE, encoding="utf-8")
            (sources / "AppServices.swift").write_text(SERVICES, encoding="utf-8")
            (sources / "SidebarBridge.swift").write_text(SIDEBAR_BEFORE, encoding="utf-8")
            for idx in range(260):
                (sources / f"Filler{idx:03d}.swift").write_text(
                    f"struct Filler{idx:03d} {{ let v = {idx} }}\n", encoding="utf-8"
                )
            import sys

            prev_mod = sys.modules.get(check.__name__)
            sys.modules[check.__name__] = check
            try:
                self.assertIs(getattr(sys.modules.get(check.__name__), "_summarize_chunk", None), check._summarize_chunk)
                par = check.collect(str(root))
                orig_cpus = check._usable_cpus
                try:
                    check._usable_cpus = lambda: 1
                    ser = check.collect(str(root))
                finally:
                    check._usable_cpus = orig_cpus
            finally:
                if prev_mod is None:
                    sys.modules.pop(check.__name__, None)
                else:
                    sys.modules[check.__name__] = prev_mod
            self.assertEqual(par, ser)
            by_name = {Path(f).name: rules for f, rules in par.items()}
            self.assertIn(check.FILE_RULE, by_name["AppServices.swift"])
            self.assertIn(check.ROW_RULE, by_name["SidebarBridge.swift"])


if __name__ == "__main__":
    unittest.main()
