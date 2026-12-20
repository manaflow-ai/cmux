#!/usr/bin/env python3
"""guardrails.py's session-scale wake rules (the 1,200-workspace profile, 2026-12-03): quiet-write,
observable-generic, per-call-formatter, hot-path-ffi, store-scan, item-shared-read, nested-tracking and
main-hop-per-item (a warning).

Each rule judges only what a push adds (base debt never refuses); `guardrails.py --tree-hits RULE` lists the debt
the tree has. Every false-positive shape found in the tree when the rules were written has a case here.

Lane linux-guard (2026-12-06): CI runs these rules over the whole tree through scripts/cmux-next/main-thread-ratchet.py,
so a change to them runs this suite. By hand: python3 -I tests/test_cmux_next_guardrails_perf_classes.py
"""
import os
import importlib.util
from pathlib import Path
import sys
import unittest

_HERE = Path(__file__).resolve().parent
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
suite = _script_module.load(_HERE / "test_cmux_next_guardrails.py", "cmux_next_guardrails_suite")
guardrails = suite.guardrails
KIT = suite.KIT
WRAPPER = "Packages/macOS/CmuxNext/Sources/CmuxNextCompat/ObservationStream.swift"


def store(members: str, extra: str = "") -> str:
    """An `@Observable` class with an observed dictionary, set and array, an ignored one and a plain value."""
    return ("import Observation\n@MainActor @Observable\nfinal class Fronts {\n"
            "    var fronts: [String: Int] = [:]\n    private(set) var held: Set<String> = []\n"
            "    var titles: [String] = []\n    @ObservationIgnored var quiet: [String: Int] = [:]\n"
            "    var count = 0\n    var name: String { \"x\" }\n"
            f"{members}\n}}\n{extra}")


QUIET_REFUSED = {
    "an absent key's removeValue": "func gone(_ k: String) { fronts.removeValue(forKey: k) }",
    "removeValue read as a condition (CloudFrontedChats.gone)":
        "func gone(_ k: String) {\n        if let front = fronts.removeValue(forKey: k) { print(front) }\n    }",
    "a key set to nil": "func gone(_ k: String) { fronts[k] = nil }",
    "through self": "func gone(_ k: String) { self.fronts[k] = nil }",
    "in a weak closure": "func later(_ k: String) { Task { [weak self] in self?.fronts[k] = nil } }",
    "a filter assigned back": "func prune() { titles = titles.filter { !$0.isEmpty } }",
    "removeAll(where:)": "func prune() { titles.removeAll(where: \\.isEmpty) }",
    "a set's remove": "func release(_ k: String) { held.remove(k) }",
    "a sibling branch's insert": "func set(_ k: String, on: Bool) { if on { held.insert(k) } else { held.remove(k) } }",
}
QUIET_ALLOWED = {
    "read first": "func gone(_ k: String) { if fronts[k] != nil { fronts[k] = nil } }",
    "guard let first": "func gone(_ k: String) {\n        guard let old = fronts[k] else { return }\n        fronts[k] = nil\n"
                       "        print(old)\n    }",
    "contains first": "func release(_ k: String) { guard held.contains(k) else { return }; held.remove(k) }",
    "a filter kept only on a change": "func prune() {\n        let kept = titles.filter { !$0.isEmpty }\n"
                                      "        if kept.count != titles.count { titles = kept }\n    }",
    "an ignored collection": "func gone(_ k: String) { quiet.removeValue(forKey: k) }",
    "a toggle": "func toggle(_ k: String) { if held.remove(k) == nil { held.insert(k) } }",
    "a loop over its own keys": "func sync(_ live: Set<String>) {\n        let gone = fronts.keys.filter { !live.contains($0) }\n"
                                "        for k in gone { fronts[k] = nil }\n    }",
    "the key the function just put in": "func run(_ k: String) async {\n        held.insert(k)\n"
                                        "        defer { held.remove(k) }\n        await work()\n    }",
    "a local of the same name": "func local(_ k: String) {\n        var fronts: [String: Int] = [:]\n"
                                "        fronts[k] = nil\n        print(fronts)\n    }",
    "a parameter of the same name": "func other(_ fronts: inout [String: Int], _ k: String) { fronts[k] = nil }",
    "another object's collection": "func other(_ o: Fronts, _ k: String) { o.fronts[k] = nil }",
    "an array's remove(at:)": "func drop(_ i: Int) { titles.remove(at: i) }",
    "a write in init": "init(k: String) { fronts[k] = nil }",
    "the escape": "func reset(_ k: String) {\n        // quiet-write-allow: reset always follows a set of the same key\n"
                  "        fronts[k] = nil\n    }",
}


class QuietWriteTests(suite.Fixture):
    def refused(self, path, text):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(path, text)
        self.commit("adds a write")
        refusals, _ = self.check()
        return [h for r, hits in refusals if r.id == "quiet-write" for h in hits]

    def test_a_write_that_may_change_nothing_is_refused(self):
        for name, member in QUIET_REFUSED.items():
            with self.subTest(name):
                self.assertTrue(self.refused(f"{KIT}/Fronts.swift", store(f"    {member}")))

    def test_a_guarded_write_ignored_storage_and_each_excluded_shape_pass(self):
        for name, member in QUIET_ALLOWED.items():
            with self.subTest(name):
                self.assertEqual(self.refused(f"{KIT}/Fronts.swift", store(f"    {member}")), [])

    def test_a_class_without_observable_passes(self):
        text = store("    func gone(_ k: String) { fronts[k] = nil }").replace("@MainActor @Observable", "@MainActor")
        self.assertEqual(self.refused(f"{KIT}/Fronts.swift", text), [])

    def test_an_extension_in_another_file_is_judged_by_the_class_file(self):
        self.rebase_on({f"{KIT}/Fronts.swift": store("")})
        hits = self.refused(f"{KIT}/Fronts+Gone.swift",
                            "extension Fronts {\n    func gone(_ k: String) { fronts.removeValue(forKey: k) }\n"
                            "    func ignored(_ k: String) { quiet.removeValue(forKey: k) }\n}\n")
        self.assertEqual([h.number for h in hits], [2])

    def test_existing_debt_never_counts(self):
        old = store("    func gone(_ k: String) { fronts[k] = nil }")
        self.rebase_on({f"{KIT}/Fronts.swift": old})
        self.assertEqual(self.refused(f"{KIT}/Fronts.swift", old + "// edited\n"), [])

    def test_removing_ignored_makes_an_old_write_new_debt(self):
        old = store("    func gone(_ k: String) { quiet[k] = nil }")
        self.rebase_on({f"{KIT}/Fronts.swift": old})
        self.assertTrue(self.refused(f"{KIT}/Fronts.swift", old.replace("@ObservationIgnored var quiet", "var quiet")))


class GenericObservableTests(suite.Fixture):
    def refused_ids(self, text):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(f"{KIT}/Map.swift", "import Observation\n" + text)
        self.commit("adds a class")
        return [r.id for r, _ in self.check()[0]]

    def test_a_generic_observable_class_is_refused(self):
        for name, text in {
            "own parameters": "@MainActor @Observable\nfinal class Map<Key: Hashable> {\n    var n = 0\n"
                              "    nonisolated deinit {}\n}\n",
            "on one line": "@Observable final class Line<Result> { var n = 0 }\n",
            "nested in a generic type": "struct Box<T> {\n    @MainActor @Observable\n    final class Slot {\n"
                                        "        var n = 0\n        nonisolated deinit {}\n    }\n}\n",
        }.items():
            with self.subTest(name):
                self.assertIn("observable-generic", self.refused_ids(text))

    def test_a_plain_observable_class_a_generic_plain_class_and_the_escape_pass(self):
        for name, text in {
            "not generic": "@MainActor @Observable\nfinal class Map {\n    var n = 0\n}\n",
            "not observable": "final class Map<Key> {\n    var n = 0\n}\n",
            "the escape": "// observable-generic-allow: one instance, read once per launch\n"
                          "@Observable final class Line<Result> { var n = 0 }\n",
        }.items():
            with self.subTest(name):
                self.assertNotIn("observable-generic", self.refused_ids(text))


def func(body: str) -> str:
    return f"import Foundation\nenum Format {{\n    static func run(_ date: Date, pattern: String) -> String {{\n        {body}\n    }}\n}}\n"


class FormatterAndFFITests(suite.Fixture):
    def refused_ids(self, text, path=None):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(path or f"{KIT}/Format.swift", text)
        self.commit("adds code")
        return [r.id for r, _ in self.check()[0]]

    def test_a_formatter_or_a_fixed_regex_per_call_is_refused(self):
        for name, text in {
            "a date formatter": func("let f = DateFormatter()\n        return f.string(from: date)"),
            "an inline ISO formatter": func("return ISO8601DateFormatter().string(from: date)"),
            "a regex from a literal": func("let r = try? NSRegularExpression(pattern: \"a+\")\n        return \"\\(r)\""),
            "a regex from a local literal": func("let p = \"a+\"\n        let r = try? Regex(p)\n        return \"\\(r)\""),
            "a computed property": "import Foundation\nstruct Row {\n    let at: Date\n    var text: String {\n"
                                   "        RelativeDateTimeFormatter().localizedString(for: at, relativeTo: Date())\n    }\n}\n",
        }.items():
            with self.subTest(name):
                self.assertIn("per-call-formatter", self.refused_ids(text))

    def test_one_instance_a_dynamic_pattern_and_the_escape_pass(self):
        for name, text in {
            "a static let": "import Foundation\nenum Format {\n    static let f: DateFormatter = {\n"
                            "        let f = DateFormatter()\n        return f\n    }()\n}\n",
            "a stored property": "import Foundation\nfinal class Clock {\n    let f = ISO8601DateFormatter()\n}\n",
            "an init": "import Foundation\nfinal class Clock {\n    let f: DateFormatter\n"
                       "    init() { f = DateFormatter() }\n}\n",
            "file scope": "import Foundation\nlet shared = NumberFormatter()\n",
            "a pattern from an argument": func("let r = try? Regex(pattern)\n        return \"\\(r)\""),
            "the escape": func("// per-call-formatter-allow: the export menu item, once per click\n"
                               "        return ISO8601DateFormatter().string(from: date)"),
        }.items():
            with self.subTest(name):
                self.assertNotIn("per-call-formatter", self.refused_ids(text))

    def test_a_json_coder_or_ffi_call_in_hot_code_is_refused(self):
        hot = ("import Foundation\nenum Rules {\n    // perf-hot: 1us sidebar-row\n"
               "    static func isNew(_ s: String) -> Bool {\n        {body}\n    }\n}\n")
        row = ("import SwiftUI\nstruct TabRow: View {\n    let s: String\n    var body: some View {\n"
               "        Text(LinkRulesFFI.call(\"is_new\", [\"text\": s]) == nil ? \"a\" : \"b\")\n    }\n}\n")
        for name, text in {
            "an encoder in a perf-hot function": hot.replace("{body}", "(try? JSONEncoder().encode(s)) != nil"),
            "an FFI call in a perf-hot function": hot.replace("{body}", "LinkRulesFFI.call(\"is_new\", [\"text\": s]) != nil"),
            "an FFI call in a row view": row,
        }.items():
            with self.subTest(name):
                self.assertIn("hot-path-ffi", self.refused_ids(text))

    def test_the_same_calls_off_hot_code_and_the_escape_pass(self):
        cold = func("return String(data: (try? JSONEncoder().encode(pattern)) ?? Data(), encoding: .utf8) ?? \"\"")
        escaped = ("import Foundation\nenum Rules {\n    // perf-hot: 1us sidebar-row\n    static func isNew(_ s: String) -> Bool {\n"
                   "        // hot-path-ffi-allow: runs once per window open, not per row\n"
                   "        return LinkRulesFFI.call(\"x\", [:]) != nil\n    }\n}\n")
        for name, text in {"a one-shot path": cold, "the escape": escaped}.items():
            with self.subTest(name):
                self.assertNotIn("hot-path-ffi", self.refused_ids(text))


def lookup(body: str) -> str:
    return f"@MainActor func find(_ store: DaemonStore, _ machines: MachineRegistry, _ id: String) {{\n    {body}\n}}\n"


class StoreScanTests(suite.Fixture):
    def refused_ids(self, text):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(f"{KIT}/Find.swift", text)
        self.commit("adds a find")
        return [r.id for r, _ in self.check()[0]]

    def test_a_find_by_id_the_store_indexes_is_refused(self):
        for name, body in {
            "a workspace by id": "_ = store.workspaces.first { $0.id == id }",
            "by resource id": "_ = store.workspaces.first(where: { $0.resourceID?.rawValue == id })",
            "every machine's workspaces": "_ = machines.allWorkspaces.first { $0.0.id == id }",
            "a tab by id through every pane": "_ = store.workspaces.lazy.flatMap(\\.screens).flatMap(\\.panes)"
                                              ".flatMap(\\.tabs).first(where: { $0.id == id })",
            "the workspace holding a screen": "_ = store.workspaces.first { $0.screens.contains { $0 === screen } }",
        }.items():
            with self.subTest(name):
                self.assertIn("store-scan", self.refused_ids(lookup(body)))
        in_store = "extension DaemonStore {\n    func find(_ id: String) -> WorkspaceModel? { workspaces.first { $0.key == id } }\n}\n"
        self.assertIn("store-scan", self.refused_ids(in_store))

    def test_lists_without_an_index_a_position_an_unkeyed_field_and_the_escape_pass(self):
        for name, body in {
            "a sidebar group's own list": "_ = group.workspaces.first { $0.id == id }",
            "a wire reply's list": "_ = listed.workspaces.first(where: { $0.key == id })",
            "a position": "_ = store.workspaces.firstIndex(where: { $0.id == id })",
            "a group the index does not key": "_ = store.workspaces.first { $0.screenGroups.contains { $0.id == id } }",
            "a field no index keys": "_ = machines.allWorkspaces.contains { w, _ in w.screens.contains { $0.panes.contains "
                                     "{ $0.tabs.contains { $0.browserEngine == id } } } }",
            "the escape": "// store-scan-allow: the index lags the list during a reopen\n"
                          "    _ = store.workspaces.first { $0.id == id }",
        }.items():
            with self.subTest(name):
                self.assertNotIn("store-scan", self.refused_ids(lookup(body)))


def items(closure: str) -> str:
    return ("@MainActor func watch(_ store: DaemonStore, _ settings: SettingsStore, _ windows: Windows, _ registry: Reg) {\n"
            "    let feed = ObservedItemsFeed<WorkspaceModel, Int>(\n        list: { store.workspaces },\n"
            f"        item: {{ workspace in\n            {closure}\n        }})\n    feed.start()\n}}\n")


class ItemSharedReadTests(suite.Fixture):
    def refused_ids(self, text):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(f"{KIT}/Feed.swift", text)
        self.commit("adds a feed")
        return [r.id for r, _ in self.check()[0]]

    def test_a_shared_read_in_an_item_closure_is_refused(self):
        for name, closure in {
            "the settings snapshot": "settings.snapshot.sessions.keepAwake ? 1 : 0",
            "the active window": "windows.active?.id == workspace.id ? 1 : 0",
            "a whole registry": "registry.value.owner(of: workspace.id) == nil ? 0 : 1",
            "the session's workspaces": "store.workspaces.count",
        }.items():
            with self.subTest(name):
                self.assertIn("item-shared-read", self.refused_ids(items(closure)))

    def test_the_items_own_reads_other_closures_and_the_escape_pass(self):
        for name, closure in {
            "the item's own snapshot": "workspace.snapshot.count",
            "a per-key read": "registry.owner(ofWorkspace: workspace.id) == nil ? 0 : 1",
            "a local": "let snapshot = workspace.tabs\n            return snapshot.count",
            "the escape": "// item-shared-read-allow: the theme changes every row's colours\n"
                          "            settings.snapshot.theme.hashValue",
        }.items():
            with self.subTest(name):
                self.assertNotIn("item-shared-read", self.refused_ids(items(closure)))
        outside = "@MainActor func f(_ settings: SettingsStore) { let x = Mapper(item: { settings.snapshot.root }) }\n"
        self.assertNotIn("item-shared-read", self.refused_ids(outside))


def observing(body: str) -> str:
    return f"@MainActor final class Publisher {{\n    func publish() {{\n        {body}\n    }}\n" \
           "    func titles() -> [String] {\n        ObservationStream.current({ store.titles }).0\n    }\n}\n"


class NestedTrackingTests(suite.Fixture):
    def refused_ids(self, text, path=None):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(path or f"{KIT}/Publisher.swift", text)
        self.commit("adds a tracking")
        return [r.id for r, _ in self.check()[0]]

    def test_a_tracking_inside_a_tracked_closure_is_refused(self):
        for name, body in {
            "an inner stream": "_ = tracking.track(shape: []) { ObservationStream.current({ store.tabs.count }).0 } "
                               "onChange: { markDirty() }",
            "an inner raw tracking": "_ = ObservationStream.current({ withObservationTracking { store.count } onChange: { } })",
            "a call to a function of this file that arms one": "_ = ObservationStream.current({ self.titles() })",
        }.items():
            with self.subTest(name):
                self.assertIn("nested-tracking", self.refused_ids(observing(body)))

    def test_titles_built_before_another_receiver_the_wrapper_and_the_escape_pass(self):
        for name, body in {
            "built before the tracking": "let built = titles()\n        _ = ObservationStream.current({ (built, store.count) })",
            "the stream's for-await body": "Task { for await _ in ObservationStream({ store.count }) { _ = titles() } }",
            "another object's method of that name": "_ = ObservationStream.current({ source.titles() })",
            "the escape": "// nested-tracking-allow: the inner one reads only this cache's own cell\n"
                          "        _ = ObservationStream.current({ self.titles() })",
        }.items():
            with self.subTest(name):
                self.assertNotIn("nested-tracking", self.refused_ids(observing(body)))
        self.assertNotIn("nested-tracking", self.refused_ids(observing("_ = ObservationStream.current({ self.titles() })"),
                                                             WRAPPER))


class MainHopPerItemTests(suite.Fixture):
    def found(self, body):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(f"{KIT}/Hops.swift", f"func close(_ items: [Item], _ events: AsyncStream<Int>) async {{\n    {body}\n}}\n")
        self.commit("adds hops")
        refusals, warnings = self.check()
        return [r.id for r, _ in refusals], [kind for kind, _ in warnings]

    def test_a_hop_per_item_warns_and_never_refuses(self):
        for name, body in {
            "a for loop": "for item in items { Task { @MainActor in item.run() } }",
            "a loop with a condition": "for item in items {\n        if item.stale {\n"
                                       "            Task { @MainActor [weak item] in item?.run() }\n        }\n    }",
            "forEach": "items.forEach { item in Task { @MainActor in item.run() } }",
            "MainActor.run": "for item in items { await MainActor.run { item.run() } }",
        }.items():
            with self.subTest(name):
                refused, warned = self.found(body)
                self.assertNotIn("main-hop-per-item", refused)
                self.assertIn("main-hop-per-item", warned)

    def test_an_event_loop_a_registered_callback_one_hop_and_the_escape_pass(self):
        for name, body in {
            "a for-await loop": "for await event in events { await MainActor.run { apply(event) } }",
            "a callback the loop registers": "for item in items { item.onDone = { Task { @MainActor in refresh() } } }",
            "one hop for the batch": "Task { @MainActor in for item in items { item.run() } }",
            "the escape": "for item in items {\n        // main-hop-per-item-allow: at most the 3 fixed panels\n"
                          "        Task { @MainActor in item.run() }\n    }",
        }.items():
            with self.subTest(name):
                self.assertNotIn("main-hop-per-item", self.found(body)[1])


class PerfClassesSpeedTests(suite.Fixture):
    def test_the_rules_are_fast(self):
        import time
        members = "\n".join(f"    {m}" for m in list(QUIET_REFUSED.values()) + list(QUIET_ALLOWED.values()))
        text = store(members) + "".join(lookup(f"_ = store.workspaces.first {{ $0.id == id{n} }}") for n in range(300))
        self.write(f"{KIT}/Many.swift", text * 3)
        self.commit("many lines")
        started = time.monotonic()
        self.check()
        self.assertLess(time.monotonic() - started, 5.0)


if __name__ == "__main__":
    unittest.main()
