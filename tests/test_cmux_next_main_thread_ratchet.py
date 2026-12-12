#!/usr/bin/env python3
"""scripts/cmux-next/main-thread-ratchet.py: the CI ratchet over guardrails.py's session-scale rules.

Main-thread work for a change is proportional to what changed, never to the size of the session
(plans/cmux-next/main-thread-scheduling.md 1.4). For each rule the ratchet holds there is one snippet the check must
refuse and one it must pass, judged the way CI judges a pull request: the whole tree against
scripts/cmux-next/main-thread-ratchet.tsv. The ratchet's own mechanics (a listed hit passes, a moved file keeps its
rows, a row the base lacks fails, a stale row only notes) have their cases too.

python3 -I tests/test_cmux_next_main_thread_ratchet.py   (git only, no build)
"""
from __future__ import annotations

import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1]
SCRIPT = SOURCE / "scripts/cmux-next/main-thread-ratchet.py"
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
ratchet = _script_module.load(SCRIPT, "cmux_next_main_thread_ratchet")

KIT = "Packages/macOS/CmuxNext/Sources/CmuxNextKit"


def store(member: str) -> str:
    return ("import Observation\n@MainActor @Observable\nfinal class Fronts {\n"
            "    var fronts: [String: Int] = [:]\n" f"    {member}\n}}\n")


def lookup(body: str) -> str:
    return f"@MainActor func find(_ store: DaemonStore, _ id: String) {{\n    {body}\n}}\n"


def watch(body: str) -> str:
    return f"@MainActor func watch() {{\n    {body}\n}}\n"


def feed(closure: str) -> str:
    return ("@MainActor func watch(_ store: DaemonStore, _ settings: SettingsStore) {\n"
            "    let feed = ObservedItemsFeed<WorkspaceModel, Int>(\n        list: { store.workspaces },\n"
            f"        item: {{ workspace in\n            {closure}\n        }})\n    feed.start()\n}}\n")


def publisher(body: str) -> str:
    return ("@MainActor final class Publisher {\n    func publish() {\n        " + body + "\n    }\n"
            "    func titles() -> [String] {\n        ObservationStream.current({ store.titles }).0\n    }\n}\n")


def hot(body: str) -> str:
    return ("import Foundation\nenum Rules {\n    // perf-hot: 1us sidebar-row\n"
            f"    static func isNew(_ s: String) -> Bool {{\n        {body}\n    }}\n}}\n")


def hops(body: str) -> str:
    return f"func close(_ items: [Item]) async {{\n    {body}\n}}\n"


# rule -> (a snippet the check refuses, the right pattern the rule's message names, which it passes)
CASES = {
    "quiet-write": (
        store("func rekey(_ old: String) { fronts.removeValue(forKey: old) }"),
        store("func rekey(_ old: String) { guard fronts[old] != nil else { return }; fronts[old] = nil }"),
    ),
    "observable-generic": (
        "import Observation\n@Observable\npublic final class Map<Key: Hashable> {\n    var values: [Key: Int] = [:]\n}\n",
        "import Observation\n@Observable\npublic final class Map {\n    var values: [String: Int] = [:]\n}\n",
    ),
    "per-call-formatter": (
        "import Foundation\nenum Format {\n    static func run(_ d: Date) -> String {\n"
        "        ISO8601DateFormatter().string(from: d)\n    }\n}\n",
        "import Foundation\nenum Format {\n    static func run(_ d: Date) -> String {\n"
        "        d.formatted(.iso8601)\n    }\n}\n",
    ),
    "hot-path-ffi": (
        hot("LinkRulesFFI.call(\"is_new\", [\"text\": s]) != nil"),
        hot("answers[s] ?? false"),
    ),
    "store-scan": (
        lookup("_ = store.workspaces.first { $0.id == id }"),
        lookup("_ = store.workspace(id: id)"),
    ),
    "item-shared-read": (
        feed("settings.snapshot.sessions.keepAwake ? 1 : 0"),
        feed("workspace.snapshot.count"),
    ),
    "nested-tracking": (
        publisher("_ = ObservationStream.current({ self.titles() })"),
        publisher("let built = titles()\n        _ = ObservationStream.current({ (built, store.count) })"),
    ),
    "main-hop-per-item": (
        hops("for item in items { Task { @MainActor in item.run() } }"),
        hops("Task { @MainActor in for item in items { item.run() } }"),
    ),
    "observation-scope": (
        watch("_ = ObservationStream({ ObservationTrigger(store.workspaces.map(\\.title)) })"),
        watch("_ = ObservationStream({ ObservationTrigger(store.workspaces.map(\\.id)) })"),
    ),
}


class Repo(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-main-thread-ratchet-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repository"
        config = self.root / "gitconfig"
        config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n[maintenance]\n\tauto = false\n"
                          "[gc]\n\tauto = 0\n")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(config), HOME=str(self.root))
        self.repo.mkdir()
        self.git("init", "--quiet", "--initial-branch=feat-cmux-next")
        self.write(f"{KIT}/Base.swift", "struct Base {}\n")
        self.commit("base")
        self.update()
        self.commit("ratchet")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, text=True, capture_output=True,
                                  check=True, timeout=120).stdout
        finally:
            os.environ.update(saved)

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "--allow-empty", "-m", message)

    def update(self):
        with _quiet():
            ratchet.update(self.repo, "HEAD")

    def check(self, base_rev=None):
        out = io.StringIO()
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            code = ratchet.check(self.repo, "HEAD", base_rev, out=out)
        finally:
            os.environ.update(saved)
        return code, out.getvalue()

    def reds(self, text):
        return [line for line in text.splitlines() if line.startswith("red: ")]


class _quiet:
    def __enter__(self):
        self.saved, sys.stdout = sys.stdout, io.StringIO()

    def __exit__(self, *exc):
        sys.stdout = self.saved


class EachRuleTests(Repo):
    def test_every_rule_the_ratchet_holds_has_a_case(self):
        self.assertEqual(sorted(CASES), sorted(ratchet.RULES))

    def test_a_new_hit_of_each_rule_fails_with_the_fix(self):
        for rule, (bad, _good) in CASES.items():
            with self.subTest(rule):
                self.git("reset", "--quiet", "--hard", self.base)
                self.write(f"{KIT}/Added.swift", bad)
                self.commit(f"adds a {rule} hit")
                code, text = self.check()
                self.assertEqual(code, 1, text)
                self.assertIn(f"red: {rule}: {KIT}/Added.swift: ", text)
                self.assertIn("do instead: ", text)
                self.assertIn(f"::error file={KIT}/Added.swift,line=", text)

    def test_the_right_pattern_of_each_rule_passes(self):
        for rule, (_bad, good) in CASES.items():
            with self.subTest(rule):
                self.git("reset", "--quiet", "--hard", self.base)
                self.write(f"{KIT}/Added.swift", good)
                self.commit(f"adds the {rule} pattern")
                code, text = self.check()
                self.assertEqual(self.reds(text), [], text)
                self.assertEqual(code, 0, text)


class RatchetTests(Repo):
    def add_debt(self):
        self.write(f"{KIT}/Fronts.swift", CASES["quiet-write"][0])
        self.write(f"{KIT}/Find.swift", CASES["store-scan"][0])
        self.commit("debt")
        self.update()
        self.commit("ratchet the debt")
        self.base = self.git("rev-parse", "HEAD").strip()

    def test_a_listed_hit_passes_and_the_row_names_rule_path_and_line(self):
        self.add_debt()
        rows = ratchet.parse((self.repo / ratchet.RATCHET_PATH).read_text())
        self.assertIn(("quiet-write", f"{KIT}/Fronts.swift", 5), [(r.rule, r.path, r.line) for r in rows])
        self.assertEqual(self.check(self.base)[0], 0)

    def test_lines_shifting_above_a_listed_hit_pass(self):
        self.add_debt()
        self.write(f"{KIT}/Fronts.swift", "// a new comment\n\n" + CASES["quiet-write"][0])
        self.commit("shift")
        self.assertEqual(self.check(self.base)[0], 0)

    def test_a_moved_file_keeps_its_rows(self):
        self.add_debt()
        (self.repo / KIT / "Moved").mkdir()
        self.git("mv", f"{KIT}/Fronts.swift", f"{KIT}/Moved/Fronts.swift")
        self.commit("move")
        code, text = self.check(self.base)
        self.assertEqual(code, 0, text)

    def test_a_second_copy_of_a_listed_line_is_new(self):
        self.add_debt()
        self.write(f"{KIT}/Fronts.swift", CASES["quiet-write"][0].replace(
            "    func rekey", "    func drop(_ old: String) { fronts.removeValue(forKey: old) }\n    func rekey"))
        self.commit("second copy")
        code, text = self.check(self.base)
        self.assertEqual(code, 1, text)
        self.assertEqual(len(self.reds(text)), 1, text)

    def test_listing_a_new_hit_in_the_ratchet_fails_against_the_base(self):
        self.add_debt()
        self.write(f"{KIT}/More.swift", CASES["store-scan"][0].replace("func find", "func more"))
        self.commit("more debt")
        self.update()
        self.commit("lists it")
        code, text = self.check(self.base)
        self.assertEqual(code, 1, text)
        self.assertIn("store-scan grew from 1 to 2 rows over the base", text)

    def test_a_fixed_hit_leaves_a_stale_row_that_only_notes_and_update_drops_it(self):
        self.add_debt()
        self.write(f"{KIT}/Fronts.swift", CASES["quiet-write"][1])
        self.commit("fix")
        code, text = self.check(self.base)
        self.assertEqual(code, 0, text)
        self.assertIn("stale row::quiet-write", text)
        self.update()
        self.commit("drop the row")
        code, text = self.check(self.base)
        self.assertEqual(code, 0, text)
        self.assertNotIn("stale row", text)

    def test_a_missing_ratchet_fails(self):
        self.git("rm", "--quiet", ratchet.RATCHET_PATH)
        self.commit("drop the ratchet")
        self.assertEqual(self.check()[0], 1)


class TreeRatchetTests(unittest.TestCase):
    def test_the_checked_in_ratchet_parses_and_lists_only_its_rules(self):
        rows = ratchet.parse((SOURCE / ratchet.RATCHET_PATH).read_text())
        self.assertTrue(rows)
        self.assertLessEqual({row.rule for row in rows}, set(ratchet.RULES))
        for row in rows:
            self.assertTrue(row.path.startswith("Packages/macOS/CmuxNext/Sources/"), row.tsv())


if __name__ == "__main__":
    unittest.main()
