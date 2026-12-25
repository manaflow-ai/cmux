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
import multiprocessing
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1]
SCRIPT = SOURCE / "scripts/cmux-next/main-thread-ratchet.py"
_spec = importlib.util.spec_from_file_location("cmux_next_main_thread_ratchet", SCRIPT)
ratchet = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = ratchet
_spec.loader.exec_module(ratchet)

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


class _quiet:
    def __enter__(self):
        self.saved, sys.stdout = sys.stdout, io.StringIO()

    def __exit__(self, *exc):
        sys.stdout = self.saved


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _make_git_env(root: Path) -> dict[str, str]:
    config = root / "gitconfig"
    config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n[maintenance]\n\tauto = false\n"
                      "[gc]\n\tauto = 0\n")
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(config), HOME=str(root))
    return env


def _git_in(repo: Path, env: dict[str, str], *args: str) -> str:
    saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
    try:
        return subprocess.run(["git", "-C", str(repo), *args], env=env, text=True, capture_output=True,
                              check=True, timeout=120).stdout
    finally:
        os.environ.update(saved)


def _write_in(repo: Path, relative: str, text: str) -> None:
    path = repo / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def _commit_in(repo: Path, env: dict[str, str], message: str) -> None:
    _git_in(repo, env, "add", "-A")
    _git_in(repo, env, "commit", "--quiet", "--no-verify", "--allow-empty", "-m", message)


def _update_in(repo: Path) -> None:
    with _quiet():
        ratchet.update(repo, "HEAD")


def _check_in(repo: Path, base_rev: str | None = None) -> tuple[int, str]:
    out = io.StringIO()
    saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
    try:
        code = ratchet.check(repo, "HEAD", base_rev, out=out)
    finally:
        os.environ.update(saved)
    return code, out.getvalue()


_TMPL_BASE_REPO: Path | None = None
_TMPL_DEBT_REPO: Path | None = None
_TMPL_DEBT_BASE: str | None = None


def _run_rule_case(spec: tuple[str, str]) -> tuple[tuple[str, str], tuple[int, str]]:
    assert _TMPL_BASE_REPO is not None
    kind, rule = spec
    bad, good = CASES[rule]
    snippet = bad if kind == "bad" else good
    msg = f"adds a {rule} hit" if kind == "bad" else f"adds the {rule} pattern"
    with tempfile.TemporaryDirectory(prefix=f"mtr-rule-{kind}-") as tmp_name:
        root = Path(tmp_name)
        env = _make_git_env(root)
        repo = root / "repository"
        shutil.copytree(_TMPL_BASE_REPO, repo, symlinks=True)
        _write_in(repo, f"{KIT}/Added.swift", snippet)
        _commit_in(repo, env, msg)
        return spec, _check_in(repo)


def _run_ratchet_case(name: str) -> tuple[str, dict]:
    assert _TMPL_BASE_REPO is not None and _TMPL_DEBT_REPO is not None and _TMPL_DEBT_BASE is not None
    with tempfile.TemporaryDirectory(prefix=f"mtr-case-{name}-") as tmp_name:
        root = Path(tmp_name)
        env = _make_git_env(root)
        repo = root / "repository"
        if name == "missing_ratchet":
            shutil.copytree(_TMPL_BASE_REPO, repo, symlinks=True)
            _git_in(repo, env, "rm", "--quiet", ratchet.RATCHET_PATH)
            _commit_in(repo, env, "drop the ratchet")
            code, text = _check_in(repo)
            return name, {"code": code, "text": text}

        shutil.copytree(_TMPL_DEBT_REPO, repo, symlinks=True)
        base = _TMPL_DEBT_BASE
        if name == "listed_hit":
            rows = [(r.rule, r.path, r.line) for r in ratchet.parse((repo / ratchet.RATCHET_PATH).read_text())]
            code, text = _check_in(repo, base)
            return name, {"rows": rows, "code": code, "text": text}
        if name == "lines_shifting":
            _write_in(repo, f"{KIT}/Fronts.swift", "// a new comment\n\n" + CASES["quiet-write"][0])
            _commit_in(repo, env, "shift")
            code, text = _check_in(repo, base)
            return name, {"code": code, "text": text}
        if name == "moved_file":
            (repo / KIT / "Moved").mkdir()
            _git_in(repo, env, "mv", f"{KIT}/Fronts.swift", f"{KIT}/Moved/Fronts.swift")
            _commit_in(repo, env, "move")
            code, text = _check_in(repo, base)
            return name, {"code": code, "text": text}
        if name == "second_copy":
            _write_in(repo, f"{KIT}/Fronts.swift", CASES["quiet-write"][0].replace(
                "    func rekey", "    func drop(_ old: String) { fronts.removeValue(forKey: old) }\n    func rekey"))
            _commit_in(repo, env, "second copy")
            code, text = _check_in(repo, base)
            return name, {"code": code, "text": text}
        if name == "listing_new_hit":
            _write_in(repo, f"{KIT}/More.swift", CASES["store-scan"][0].replace("func find", "func more"))
            _commit_in(repo, env, "more debt")
            _update_in(repo)
            _commit_in(repo, env, "lists it")
            code, text = _check_in(repo, base)
            return name, {"code": code, "text": text}
        if name == "fixed_hit_stale":
            _write_in(repo, f"{KIT}/Fronts.swift", CASES["quiet-write"][1])
            _commit_in(repo, env, "fix")
            code1, text1 = _check_in(repo, base)
            _update_in(repo)
            _commit_in(repo, env, "drop the row")
            code2, text2 = _check_in(repo, base)
            return name, {"code1": code1, "text1": text1, "code2": code2, "text2": text2}
    raise AssertionError(f"unknown case: {name}")


def _map_fork(fn, items):
    workers = min(_usable_cpus(), len(items), 8)
    if (
        workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), fn.__name__, None) is fn
    ):
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
            try:
                out = pool.map(fn, items)
                pool.close()
                pool.join()
            except BaseException:
                pool.terminate()
                pool.join()
                raise
            return dict(out)
        except (OSError, ValueError):
            pass
    return dict(fn(item) for item in items)


class Repo(unittest.TestCase):
    @classmethod
    def _build_base_template(cls) -> tuple[Path, Path]:
        base_tmp = Path(tempfile.mkdtemp(prefix="cmux-main-thread-ratchet-base-"))
        cls.addClassCleanup(shutil.rmtree, base_tmp, True)
        env = _make_git_env(base_tmp)
        repo = base_tmp / "repository"
        repo.mkdir()
        _git_in(repo, env, "init", "--quiet", "--initial-branch=feat-cmux-next")
        _write_in(repo, f"{KIT}/Base.swift", "struct Base {}\n")
        _commit_in(repo, env, "base")
        _update_in(repo)
        _commit_in(repo, env, "ratchet")
        shutil.rmtree(repo / ".git" / "hooks", ignore_errors=True)
        return base_tmp, repo

    @staticmethod
    def reds(text):
        return [line for line in text.splitlines() if line.startswith("red: ")]


class EachRuleTests(Repo):
    @classmethod
    def setUpClass(cls):
        _, base_repo = cls._build_base_template()
        global _TMPL_BASE_REPO
        prev = _TMPL_BASE_REPO
        _TMPL_BASE_REPO = base_repo
        try:
            specs = [(kind, rule) for kind in ("bad", "good") for rule in CASES]
            cls._results = _map_fork(_run_rule_case, specs)
        finally:
            _TMPL_BASE_REPO = prev

    def test_every_rule_the_ratchet_holds_has_a_case(self):
        self.assertEqual(sorted(CASES), sorted(ratchet.RULES))

    def test_a_new_hit_of_each_rule_fails_with_the_fix(self):
        for rule in CASES:
            with self.subTest(rule):
                code, text = self._results[("bad", rule)]
                self.assertEqual(code, 1, text)
                self.assertIn(f"red: {rule}: {KIT}/Added.swift: ", text)
                self.assertIn("do instead: ", text)
                self.assertIn(f"::error file={KIT}/Added.swift,line=", text)

    def test_the_right_pattern_of_each_rule_passes(self):
        for rule in CASES:
            with self.subTest(rule):
                code, text = self._results[("good", rule)]
                self.assertEqual(self.reds(text), [], text)
                self.assertEqual(code, 0, text)


class RatchetTests(Repo):
    @classmethod
    def setUpClass(cls):
        base_tmp, base_repo = cls._build_base_template()
        debt_repo = base_tmp / "debt_repository"
        shutil.copytree(base_repo, debt_repo, symlinks=True)
        env = _make_git_env(base_tmp)
        _write_in(debt_repo, f"{KIT}/Fronts.swift", CASES["quiet-write"][0])
        _write_in(debt_repo, f"{KIT}/Find.swift", CASES["store-scan"][0])
        _commit_in(debt_repo, env, "debt")
        _update_in(debt_repo)
        _commit_in(debt_repo, env, "ratchet the debt")
        debt_base = _git_in(debt_repo, env, "rev-parse", "HEAD").strip()

        global _TMPL_BASE_REPO, _TMPL_DEBT_REPO, _TMPL_DEBT_BASE
        prev = (_TMPL_BASE_REPO, _TMPL_DEBT_REPO, _TMPL_DEBT_BASE)
        _TMPL_BASE_REPO, _TMPL_DEBT_REPO, _TMPL_DEBT_BASE = base_repo, debt_repo, debt_base
        try:
            cases = (
                "listed_hit",
                "lines_shifting",
                "moved_file",
                "second_copy",
                "listing_new_hit",
                "fixed_hit_stale",
                "missing_ratchet",
            )
            cls._results = _map_fork(_run_ratchet_case, cases)
        finally:
            _TMPL_BASE_REPO, _TMPL_DEBT_REPO, _TMPL_DEBT_BASE = prev

    def test_a_listed_hit_passes_and_the_row_names_rule_path_and_line(self):
        d = self._results["listed_hit"]
        self.assertIn(("quiet-write", f"{KIT}/Fronts.swift", 5), d["rows"])
        self.assertEqual(d["code"], 0)

    def test_lines_shifting_above_a_listed_hit_pass(self):
        self.assertEqual(self._results["lines_shifting"]["code"], 0)

    def test_a_moved_file_keeps_its_rows(self):
        d = self._results["moved_file"]
        self.assertEqual(d["code"], 0, d["text"])

    def test_a_second_copy_of_a_listed_line_is_new(self):
        d = self._results["second_copy"]
        self.assertEqual(d["code"], 1, d["text"])
        self.assertEqual(len(self.reds(d["text"])), 1, d["text"])

    def test_listing_a_new_hit_in_the_ratchet_fails_against_the_base(self):
        d = self._results["listing_new_hit"]
        self.assertEqual(d["code"], 1, d["text"])
        self.assertIn("store-scan grew from 1 to 2 rows over the base", d["text"])

    def test_a_fixed_hit_leaves_a_stale_row_that_only_notes_and_update_drops_it(self):
        d = self._results["fixed_hit_stale"]
        self.assertEqual(d["code1"], 0, d["text1"])
        self.assertIn("stale row::quiet-write", d["text1"])
        self.assertEqual(d["code2"], 0, d["text2"])
        self.assertNotIn("stale row", d["text2"])

    def test_a_missing_ratchet_fails(self):
        self.assertEqual(self._results["missing_ratchet"]["code"], 1)


class TreeRatchetTests(unittest.TestCase):
    def test_the_checked_in_ratchet_parses_and_lists_only_its_rules(self):
        rows = ratchet.parse((SOURCE / ratchet.RATCHET_PATH).read_text())
        self.assertTrue(rows)
        self.assertLessEqual({row.rule for row in rows}, set(ratchet.RULES))
        for row in rows:
            self.assertTrue(row.path.startswith("Packages/macOS/CmuxNext/Sources/"), row.tsv())


class FastScannerEquivalenceTests(unittest.TestCase):
    def test_code_of_matches_char_scanner_on_tricky_swift_lines(self):
        gr = ratchet.load_guardrails()
        scope = gr.swift_scope

        def ref_code_of(line: str) -> str:
            if '"' not in line and "/" not in line:
                return line
            if scope.COMMENT_LINE.match(line):
                return ""
            out, in_string, i = [], False, 0
            while i < len(line):
                c = line[i]
                if in_string:
                    if c == "\\":
                        i += 2
                        continue
                    if c == '"':
                        in_string = False
                        out.append(c)
                    i += 1
                    continue
                if c == '"':
                    in_string = True
                    out.append(c)
                elif line.startswith("//", i):
                    break
                else:
                    out.append(c)
                i += 1
            return "".join(out)

        samples = [
            "",
            "let x = 1 + 2",
            "    // pure comment",
            "    /* block comment",
            "    * doc line",
            "let ratio = a / b",
            "let ratio = a / b // comment",
            'let url = "https://example.com/a//b" // trailing',
            'let escaped = "a\\"b\\\\" + "c" // end',
            'let unclosed = "abc',
            'let unclosed_bs = "abc\\',
            'let tricky = "\\"',
            'let closed_esc = "\\""',
            'let closed_bs = "\\\\"',
            'let multi = """hello // not comment""" // real comment',
        ]
        for line in samples:
            with self.subTest(line=line):
                self.assertEqual(scope.code_of(line), ref_code_of(line))

    def test_full_tree_fast_path_matches_incremental_file_debt(self):
        import re

        gr = ratchet.load_guardrails()
        src = (
            "import Observation\n"
            "@MainActor @Observable\n"
            "final class S {\n"
            "    var items: [String: Int] = [:]\n"
            "    func drop(_ k: String) {\n"
            "        items.removeValue(forKey: k)\n"
            "        items.removeValue(forKey: k) // quiet-write-allow: intentional\n"
            "    }\n"
            "    func fmt() -> DateFormatter {\n"
            "        DateFormatter()\n"
            "    }\n"
            "    func hop(_ xs: [Int]) {\n"
            "        for _ in xs { Task { @MainActor in _ = 1 } }\n"
            "    }\n"
            "}\n"
        )
        lines = src.split("\n")
        observed = gr.ObservedTypes(None, None, [src], complete=True)
        types = gr.GenericTypes(None, None, [src])
        fast_change = gr.FileChange("S.swift", lines, added=[], is_new=True,
                                    head_types=types, base_types=types,
                                    head_observed=observed, base_observed=observed)
        fast_change.memo["_full_tree_file"] = True
        fast_change.memo["_raw_text"] = src
        slow_change = gr.FileChange("S.swift", lines,
                                    added=[gr.Added("S.swift", i + 1, line) for i, line in enumerate(lines)],
                                    is_new=True, head_types=types, base_types=types,
                                    head_observed=observed, base_observed=observed)
        rules = {r.id: r for r in gr.RULES}
        for rule_id in ratchet.RULES:
            rule = rules[rule_id]
            fast_hits = [(h.path, h.number, h.text) for h in rule.find([fast_change], gr.collections.Counter())]
            slow_hits = [(h.path, h.number, h.text) for h in rule.find([slow_change], gr.collections.Counter())]
            self.assertEqual(fast_hits, slow_hits, rule_id)
        # Also verify a pattern with \s+ (which could match across newlines in multiline mode) matches line-by-line.
        pat = re.compile(r"\bfunc\s+\w+")
        m = gr.Matcher(pat, None)
        fast_ml = [(h.path, h.number, h.text) for h in gr.file_debt(fast_change, m)[0]]
        slow_ml = [(h.path, h.number, h.text) for h in gr.file_debt(slow_change, m)[0]]
        self.assertEqual(fast_ml, slow_ml)

    def test_multiline_lookaround_newline_crossing_falls_back(self):
        gr = ratchet.load_guardrails()
        rule = {r.id: r for r in gr.RULES}["default-closure-await"]
        src = (
            "struct S {\n"
            "    let\n"
            "    dial: () async -> Int = { await g() }\n"
            "}\n"
        )
        lines = src.split("\n")
        fast_change = gr.FileChange("S.swift", lines, added=[], is_new=True)
        fast_change.memo["_full_tree_file"] = True
        fast_change.memo["_raw_text"] = src
        slow_change = gr.FileChange(
            "S.swift", lines,
            added=[gr.Added("S.swift", i + 1, line) for i, line in enumerate(lines)],
            is_new=True,
        )
        fast_hits = [(h.path, h.number, h.text) for h in rule.find([fast_change], gr.collections.Counter())]
        slow_hits = [(h.path, h.number, h.text) for h in rule.find([slow_change], gr.collections.Counter())]
        self.assertEqual(fast_hits, slow_hits)
        self.assertTrue(fast_hits, "expected default-closure-await hit on split let/dial line")

    def test_quiet_write_hits_with_comment_before_nil_assignment(self):
        gr = ratchet.load_guardrails()
        src = (
            "import Observation\n"
            "@MainActor @Observable\n"
            "final class S {\n"
            "    var d: [String: Int] = [:]\n"
            "    func clear(_ k: String) {\n"
            "    d[k] // c\n"
            "  = nil\n"
            "    }\n"
            "}\n"
        )
        lines = src.split("\n")
        observed = gr.ObservedTypes(None, None, [src], complete=True)
        v = gr.Version("S.swift", lines, set(), set(), observed=observed, all_changed=True, raw_text=src)
        hits = gr.quiet_write_hits(v)
        self.assertTrue(hits, "expected quiet_write_hits to catch subscript assignment split by // comment")

    def test_file_change_head_cache_respects_full_tree_flag(self):
        gr = ratchet.load_guardrails()
        change = gr.FileChange("S.swift", ["let x = 1"], added=[], is_new=True)
        v1 = change.head
        self.assertFalse(v1.all_changed)
        change.memo["_full_tree_file"] = True
        v2 = change.head
        self.assertTrue(v2.all_changed)
        self.assertIsNot(v1, v2)


if __name__ == "__main__":
    unittest.main()
