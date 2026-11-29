"""cmux-tui/bindings/codegen/swift_window_rules: CmuxNextWindowRules' typed front from cmux-tui/spec/window-rules-ops.json."""

from __future__ import annotations

import copy
import tempfile
import unittest
from pathlib import Path

from codegen.swift_window_rules import generate
from codegen.swift_window_rules.generate import HEADER_MARK, SpecError, render

SPEC = generate.load(generate.DEFAULT_SPEC)


class SwiftWindowRulesTest(unittest.TestCase):
    def test_the_spec_renders_one_file_per_group_with_the_header(self):
        files = render(SPEC)
        self.assertEqual(sorted(files), sorted(f"WindowRules+{g}.generated.swift" for g in SPEC["files"]))
        for text in files.values():
            self.assertEqual(text.splitlines()[0], HEADER_MARK)
            self.assertIn("extension WindowRules {", text)

    def test_an_op_with_a_literal_fallback_returns_it(self):
        targets = render(SPEC)["WindowRules+Targets.generated.swift"]
        self.assertIn('public func refusal(notFound: Bool, quiet: Bool) -> Refusal {', targets)
        self.assertIn('as: Reply.self)?.refusal ?? .shown', targets)
        self.assertIn('public func step(_ index: Int, by offset: Int, count: Int) -> Int? {', targets)

    def test_wire_renames_keys_and_whole_requests(self):
        panes = render(SPEC)["WindowRules+Panes.generated.swift"]
        self.assertIn('case action = "do"', panes)
        self.assertIn('return call("window_panes_split", facts, as: SplitPlan.self)', panes)
        self.assertIn("Request(text: message)", panes)

    def test_encode_null_sends_nil_fields(self):
        editors = render(SPEC)["WindowRules+Editors.generated.swift"]
        self.assertIn("try container.encode(configured, forKey: .configured)", editors)
        self.assertIn("self.`default` = `default`", editors)

    def test_a_case_with_a_wire_value_renders_its_raw_value(self):
        workspaces = render(SPEC)["WindowRules+Workspaces.generated.swift"]
        self.assertIn('case noQuestion = "none"', workspaces)
        self.assertIn("    case leaveConversation\n", workspaces)

    def test_an_unknown_type_is_refused(self):
        spec = copy.deepcopy(SPEC)
        spec["ops"]["window_target_tab_ids"]["reply"] = {"ids": "[Nope]"}
        with self.assertRaisesRegex(SpecError, "unknown type Nope"):
            generate.validate(spec)

    def test_out_rewrites_only_changed_files_and_drops_stale_ones(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            (out / "WindowRules+Gone.generated.swift").write_text(HEADER_MARK + "\n", encoding="utf-8")
            generate.write(render(SPEC), out)
            self.assertFalse((out / "WindowRules+Gone.generated.swift").exists())
            target = out / "WindowRules+Targets.generated.swift"
            stamp = target.stat().st_mtime_ns
            generate.write(render(SPEC), out)
            self.assertEqual(target.stat().st_mtime_ns, stamp)

    def test_check_refuses_a_type_or_op_still_written_by_hand(self):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "Hand.swift").write_text(
                'extension WindowRules {\n    public struct Named {}\n    func f() { call("window_target_step", 1) }\n}\n',
                encoding="utf-8")
            problems = generate.check(SPEC, Path(folder))
        self.assertEqual(len(problems), 2, problems)

    def test_a_hand_type_is_not_rendered_and_may_stay_declared(self):
        spaces = render(SPEC)["WindowRules+Spaces.generated.swift"]
        self.assertNotIn("enum SpaceDelete", spaces)
        self.assertNotIn("enum CwdChange", spaces)
        self.assertIn("public var cwd: CwdChange?", spaces)
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "Hand.swift").write_text("extension WindowRules {\n    public enum SpaceDelete {}\n}\n", encoding="utf-8")
            self.assertEqual(generate.check(SPEC, Path(folder)), [])

    def test_a_whole_reply_with_a_fallback_and_a_tuple_return(self):
        files = render(SPEC)
        self.assertIn("as: SpaceDelete.self) ?? .runs", files["WindowRules+Spaces.generated.swift"])
        browser = files["WindowRules+Browser.generated.swift"]
        self.assertIn("-> (decision: String, fit: String?, capability: String?)? {", browser)
        self.assertIn(".map { ($0.decision, $0.fit, $0.capability) }", browser)

    def test_a_fallback_with_a_tuple_return_is_refused(self):
        spec = copy.deepcopy(SPEC)
        spec["ops"]["window_browser_fit"]["or"] = []
        with self.assertRaises(SpecError):
            generate.validate(spec)

    def test_the_tree_checks_clean(self):
        self.assertEqual(generate.check(SPEC, generate.SOURCES_ROOT), [])


if __name__ == "__main__":
    unittest.main()
