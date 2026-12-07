#!/usr/bin/env python3
"""scripts/ci/fast_gate_static_checks.py: routing by changed inputs, and only a red or a finding the base lacks fails."""
from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("fgsc", ROOT / "scripts/ci/fast_gate_static_checks.py")
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class Test(unittest.TestCase):
    def test_every_guard_script_exists(self):
        for name, argv, _ in mod.GUARDS:
            script = next(a for a in argv if a.startswith(("scripts/", "tests/")))
            self.assertTrue((ROOT / script).is_file(), (name, script))

    def test_routing(self):
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        self.assertEqual(names(["README.md", "docs/x.md"]), [])
        self.assertEqual(names(["cmux-tui/src/main.rs"]), ["No literal state roots (per-build isolation S7, cx-is1kf.8)"])
        swift = "Packages/macOS/CmuxNext/Sources/A.swift"
        app_guards = [g for g in mod.GUARDS if any(swift.startswith(p) for p in g[2])]
        self.assertEqual(len(names([swift])), len(app_guards))
        self.assertNotIn("Every runtime-added app capability is skipped by the static check", names([swift]))
        self.assertIn("Reduce Motion audit", names(["webviews/src/x.tsx"]))
        self.assertNotIn("Main-thread concurrency", names(["webviews/src/x.tsx"]))

    def test_70486_capability_declarations_route_the_runtime_only_check(self):
        # #70486 changed these and no pull request check ran the runtime-only test; three nightlies failed on it.
        guard = "Every runtime-added app capability is skipped by the static check"
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        for path in ["cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs",
                     "cmux-tui/crates/cmux-tui-core/src/server/agent_session_attach.rs",
                     "plans/cmux-next/daemon-capabilities.json",
                     "scripts/cmux-next/daemon_capability_needs.py"]:
            self.assertIn(guard, names([path]), path)
        self.assertNotIn(guard, names(["webviews/src/x.tsx"]))

    def test_catalog_checks_route_on_any_catalog(self):
        # cmux#55708 (2026-11-27) dropped a catalog's "version" key under webviews/ and no pull request check saw it.
        catalog = "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/turn.timeline.total.xcstrings"
        self.assertIn("XCStrings structure", [g[0] for g in mod.selected([catalog])])
        self.assertIn("Localization parity", [g[0] for g in mod.selected(["Resources/Localizable.xcstrings"])])
        self.assertIn("Workspace Swift package groups",
                      [g[0] for g in mod.selected(["cmux.xcworkspace/contents.xcworkspacedata"])])
        self.assertNotIn("XCStrings structure", [g[0] for g in mod.selected(["webviews/src/x.tsx"])])

    def test_only_a_new_red_fails(self):
        merge = {"a": (1, "", 0.0), "b": (1, "", 0.0), "c": (0, "", 0.0)}
        base = {"a": (0, "", 0.0), "b": (1, "", 0.0)}
        self.assertEqual(mod.judge(merge, base), ["a"])

    def test_a_finding_added_to_a_red_base_fails(self):
        # 2026-12-01: excusing a guard whole while the base was red let pull requests add to it (checks job 0/9).
        base_out = ("concurrency: Sources/A.swift:452: sleep\n"
                    "check-concurrency: 1 violation(s).\n")
        same = ("concurrency: Sources/A.swift:460: sleep\n"  # an edit above moved it: the same finding
                "check-concurrency: 1 violation(s).\n")
        added = base_out.replace("1 violation", "2 violation") + "concurrency: Sources/B.swift:9: sleep\n"
        fixed_one = "check-concurrency: 0 violation(s).\n"
        base = {"g": (1, base_out, 0.0)}
        self.assertEqual(mod.judge({"g": (1, same, 0.0)}, base), [])
        self.assertEqual(mod.judge({"g": (1, added, 0.0)}, base), ["g"])
        self.assertEqual(mod.judge({"g": (1, fixed_one, 0.0)}, base), [])
        self.assertEqual(mod.added_findings(added, base_out),
                         ["check-concurrency: 2 violation(s).", "concurrency: Sources/B.swift:9: sleep"])

    def test_a_raised_count_is_the_changes(self):
        base_out = "x.rs has 12 process-scan line(s), baseline 10\n"
        self.assertEqual(mod.added_findings("x.rs has 13 process-scan line(s), baseline 10\n", base_out),
                         ["x.rs has 13 process-scan line(s), baseline 10"])
        self.assertEqual(mod.added_findings("x.rs has 11 process-scan line(s), baseline 10\n", base_out), [])

    def test_a_tally_is_no_finding(self):
        # 2026-12-01 cmux#70085: a pull request adding one complete string table failed on check-l10n's tally line.
        base_out = ("x.xcstrings: key missing de\n4677 tables, 14660 keys, 21 languages: 160 errors\n"
                    "needs_review (machine translated): ar=8260\n")
        merge_out = ("x.xcstrings: key missing de\n4678 tables, 14672 keys, 21 languages: 160 errors\n"
                     "needs_review (machine translated): ar=8265\n")
        self.assertEqual(mod.added_findings(merge_out, base_out), [])
        self.assertEqual(mod.added_findings("4676 catalogs, 9 locales: 64517 parity errors, over the debt baseline\n",
                                            "4675 catalogs, 9 locales: 64517 parity errors, over the debt baseline\n"), [])
        self.assertEqual(mod.added_findings(merge_out + "y.xcstrings: key missing fr\n", base_out),
                         ["y.xcstrings: key missing fr"])

    def test_strings_awaiting_review_are_no_finding(self):
        # cmux#73193: three new keys with machine translations failed on localization_catalog.py's review note, a
        # count it reports and never fails; raising its baseline instead turns the base's debt ratchet red.
        note = "note: more strings await review than the baseline records: {} needs_review 1169 -> {}\n"
        self.assertEqual(mod.added_findings(note.format("A.xcstrings:", 1242), note.format("A.xcstrings:", 1218)), [])
        self.assertEqual(mod.added_findings("A.xcstrings: identical 25 -> 51\n", "A.xcstrings: identical 25 -> 50\n"),
                         ["A.xcstrings: identical 25 -> 51"])

    def test_info_matches_the_prepush_gates(self):
        spec = importlib.util.spec_from_file_location("prepush", ROOT / "scripts/cmux-next/prepush-gate.py")
        prepush = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(prepush)
        self.assertEqual(mod._INFO.pattern, prepush.INFO.pattern)

    def test_roots_and_durations_are_masked(self):
        merge = "/home/r/work/cmux/Packages/A.swift: bad (took 3.2s)\n"
        base = "/tmp/static-checks-base-abc/Packages/A.swift: bad (took 9s)\n"
        self.assertEqual(mod.added_findings(merge, base, ("/home/r/work/cmux", "/tmp/static-checks-base-abc")), [])

    def test_a_base_with_no_result_leaves_the_red_the_merges(self):
        self.assertEqual(mod.judge({"g": (1, "x\n", 0.0)}, {}), ["g"])

    def test_the_base_export_is_a_git_tree_with_a_parent(self):
        # A guard that ratchets against HEAD^1 could not judge an export with no git: base debt read as added.
        def git(root, *args):
            return subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@invalid", *args],
                                  check=True, capture_output=True, text=True).stdout.strip()
        for commits in (2, 1):  # 1: a clone too shallow to hold the base's parent
            with tempfile.TemporaryDirectory() as src, tempfile.TemporaryDirectory() as out:
                git(src, "init", "-q")
                for n in range(commits):
                    Path(src, "list.tsv").write_text(f"row {n}\n")
                    git(src, "add", "list.tsv")
                    git(src, "commit", "-q", "-m", f"c{n}")
                mod.export(Path(src), "HEAD", Path(out))
                self.assertEqual(Path(out, "list.tsv").read_text(), f"row {commits - 1}\n")
                self.assertEqual(git(out, "rev-parse", "HEAD^{tree}"), git(src, "rev-parse", "HEAD^{tree}"))
                self.assertEqual(git(out, "show", "HEAD^1:list.tsv"), "row 0")
                self.assertEqual(git(out, "ls-files"), "list.tsv")
                self.assertEqual(git(out, "status", "--porcelain"), "")


class BaseBesideMerge(unittest.TestCase):
    """The base pass runs beside the merge pass, not after it, and the verdict is the same as running them in turn."""

    def _repo(self, root):
        def git(*args):
            subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@invalid", *args],
                           check=True, capture_output=True, text=True)
        git("init", "-q")
        for n, rows in enumerate(("a\n", "a\nb\n")):  # the base has finding a; the merge adds finding b
            Path(root, "f.txt").write_text(rows)
            git("add", "f.txt")
            git("commit", "-q", "-m", f"c{n}")

    def test_slow_guards_overlap_and_the_verdict_holds(self):
        sleep = "import sys, time; time.sleep(1.5); "
        guards = [
            ("slow red, a finding added", ["python3", "-c", sleep + "rows = open('{root}/f.txt').read(); print(rows); sys.exit(1)"], ("x/",)),
            ("slow red, base debt only", ["python3", "-c", sleep + "print('a'); sys.exit(1)"], ("x/",)),
            ("slow green", ["python3", "-c", sleep], ("x/",)),
        ]
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as tmp:
            self._repo(root)
            changed = Path(tmp, "changed.txt")
            changed.write_text("x/y\n")
            saved = mod.GUARDS
            mod.GUARDS = guards
            try:
                import contextlib, io, time
                out = io.StringIO()
                start = time.monotonic()
                with contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", root, "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                took = time.monotonic() - start
            finally:
                mod.GUARDS = saved
        text = out.getvalue()
        self.assertEqual(rc, 1, text)
        self.assertIn("slow red, a finding added: this pull request adds 1 finding(s)", text)
        self.assertIn("slow red, base debt only: the base is red too", text)
        self.assertIn("| slow green | pass |  |", text)  # no base column for a guard green on the merge
        # merge and base in turn take two sleeps (3 s and more); beside each other, one and the export
        self.assertLess(took, 2.9, text)

    def test_green_merge_stops_its_running_base_copy(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as tmp:
            self._repo(root)
            started = Path(tmp, "base-started")
            finished = Path(tmp, "base-finished")
            changed = Path(tmp, "changed.txt")
            changed.write_text("x/y\n")
            descendant = f"""
from pathlib import Path
import time

Path({str(started)!r}).touch()
time.sleep(5)
Path({str(finished)!r}).touch()
"""
            guard = f"""
from pathlib import Path
import subprocess
import sys
import time

started = Path({str(started)!r})
if Path("f.txt").read_text().splitlines() == ["a", "b"]:
    deadline = time.monotonic() + 5
    while not started.exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    assert started.exists()
else:
    subprocess.run([sys.executable, "-c", {descendant!r}], check=True)
"""
            with mock.patch.object(mod, "GUARDS", [("green after base starts", ["python3", "-c", guard], ("x/",))]):
                rc = mod.main(["--repo", root, "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
            self.assertEqual(rc, 0)
            self.assertTrue(started.exists())
            self.assertFalse(finished.exists())

    def test_guard_timeout_returns_while_detached_child_holds_output(self):
        with tempfile.TemporaryDirectory() as root:
            descendant = """
from pathlib import Path
import sys
import time

print('stdout captured', flush=True)
print('stderr captured', file=sys.stderr, flush=True)
release = Path('release')
deadline = time.monotonic() + 8
while not release.exists() and time.monotonic() < deadline:
    time.sleep(0.02)
Path('finished').touch()
"""
            guard = f"""
import subprocess
import sys

subprocess.Popen([sys.executable, '-c', {descendant!r}], start_new_session=True).wait()
"""
            release = Path(root, "release")
            finished = Path(root, "finished")
            try:
                with mock.patch.object(mod, "TIMEOUT_S", 2):
                    result, output, _ = mod.run(["python3", "-c", guard], Path(root))
                self.assertEqual(result, 124)
                self.assertIn("stdout captured", output)
                self.assertIn("stderr captured", output)
                self.assertFalse(finished.exists())
            finally:
                release.touch()
                deadline = time.monotonic() + 1
                while not finished.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)


if __name__ == "__main__":
    unittest.main()
