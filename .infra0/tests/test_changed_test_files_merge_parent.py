#!/usr/bin/env python3
"""changed_test_files --run --base: a changed test file red the same way at the merge parent is the base's.

cmux#78613 (2026-12-09) changed scripts/cmux-next/loop.py and tests/test_loop_shim.py; three ShimRefreshedOnPush tests
failed on the PR and on feat-cmux-next alike, and the land queue refused the PR for want of a base verdict."""
from __future__ import annotations

import io
import json
import re
import contextlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import changed_test_files as ctf  # noqa: E402

TEST = "tests/test_shim.py"


def unit(*fails: str) -> str:
    body = ["import unittest", "", "class Shim(unittest.TestCase):"]
    for name in ("a", "b", "c"):
        body += [f"    def test_{name}(self):", f"        self.assertTrue({name not in fails})"]
    body += ["", "if __name__ == '__main__':", "    unittest.main()", ""]
    return "\n".join(body)


def script(*fails: str) -> str:
    """A test file with its own runner, as tests/test_ci_change_areas.py has: bare `FAIL: name` headers (no
    `(module.Class)`), a long traceback each, so the log's last SHOWN_CHARS characters hold no header, and an
    `N of M tests failed` summary. cmux#76071 (2026-12-13, job 151257660581): that file failed 6 of 263 on the PR
    and 9 of 263 on feat-cmux-next, and the check called it the PR's own red ("its head run names no failing test")."""
    body = ["import sys", "names = ['test_a', 'test_b', 'test_c']", f"fails = {sorted(fails)!r}",
            "for name in fails:",
            "    print(f'FAIL: {name}', file=sys.stderr)",
            "    print('Traceback (most recent call last):\\n' + '  detail\\n' * 4000, file=sys.stderr)",
            "if fails:",
            "    print(f'{len(fails)} of {len(names)} tests failed', file=sys.stderr)",
            "    sys.exit(1)", ""]
    return "\n".join(body)


class MergeParent(unittest.TestCase):
    def repo(self, base_text: str | None, head_text: str) -> Path:
        root = Path(tempfile.mkdtemp()) / "repo"
        (root / "tests").mkdir(parents=True)
        git = lambda *a: subprocess.run(["git", "-C", str(root), *a], check=True, capture_output=True)  # noqa: E731
        git("init", "-q")
        git("config", "user.email", "t@example.com")
        git("config", "user.name", "t")
        (root / "README").write_text("base\n")
        if base_text is not None:
            (root / TEST).write_text(base_text)
        git("add", "-A")
        git("commit", "-qm", "base")
        (root / TEST).write_text(head_text)
        git("add", "-A")
        git("commit", "-qm", "head")
        return root

    def run_it(self, root: Path, base: str | None = "HEAD^1") -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = ctf.run([TEST], root, jobs=1, timeout=120, base=base)
        return code, out.getvalue()

    def receipt(self, out):
        lines = [line for line in out.splitlines() if line.startswith("changed-test-file-receipt: ")]
        self.assertEqual(len(lines), 1, out)
        return json.loads(lines[0].split(": ", 1)[1])

    def test_receipt_distinguishes_pass_base_red_and_new_failure(self):
        for before, after, expected in [(unit(), unit(), "file_passed"),
                                        (unit("a"), unit("a"), "base_red"),
                                        (unit(), unit("a"), "failed")]:
            with self.subTest(expected=expected):
                root = self.repo(before, after + "# changed\n")
                _, out = self.run_it(root)
                receipt = self.receipt(out)
                head = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
                parent = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD^1"], text=True).strip()
                self.assertEqual(receipt["schema"], 1)
                self.assertEqual(receipt["path"], TEST)
                self.assertEqual(receipt["checkout_at_start"], head)
                self.assertEqual(receipt["checkout_at_end"], head)
                self.assertEqual(receipt["comparison_base"], parent)
                self.assertEqual(receipt["verdict"], expected)
                self.assertEqual(receipt["reported_tests"], 3)
                self.assertEqual(receipt["reported_skips"], 0)

    def test_receipt_does_not_invent_counts_for_crashes_or_non_unittest_output(self):
        for before, after, expected in [(script(), script(), "file_passed"),
                                        ("raise SystemExit(3)\n", "raise SystemExit(3)\n", "failed")]:
            with self.subTest(expected=expected):
                _, out = self.run_it(self.repo(before, after + "# changed\n"))
                receipt = self.receipt(out)
                self.assertEqual(receipt["verdict"], expected)
                self.assertIsNone(receipt["reported_tests"])
                self.assertIsNone(receipt["reported_skips"])

    def test_reported_counts_include_skips_and_reject_multiple_summaries(self):
        one = "Ran 3 tests in 0.001s\n\nOK (skipped=2)\n"
        self.assertEqual(ctf.reported_counts(one), (3, 2))
        self.assertEqual(ctf.reported_counts(one + one), (None, None))
        self.assertEqual(ctf.reported_counts("Ran 3 tests in 0.001s\n"), (None, None))

    def test_the_same_failing_tests_at_the_merge_parent_are_a_base_red(self):
        code, out = self.run_it(self.repo(unit("a", "b"), unit("a", "b") + "# changed\n"))
        self.assertEqual(code, 0, out)
        self.assertIn("a base red, not this pull request's", out)

    def test_a_test_failing_only_at_the_head_fails(self):
        code, out = self.run_it(self.repo(unit("a"), unit("a", "b")))
        self.assertEqual(code, 1, out)
        self.assertIn("failing only at the head", out)

    def test_a_pass_at_the_merge_parent_fails(self):
        code, out = self.run_it(self.repo(unit(), unit("a")))
        self.assertEqual(code, 1, out)
        self.assertIn("it passes at the merge parent", out)

    def test_a_file_new_in_the_pull_request_fails(self):
        code, out = self.run_it(self.repo(None, unit("a")))
        self.assertEqual(code, 1, out)
        self.assertIn("does not exist at the merge parent", out)

    def test_a_crash_naming_no_test_fails(self):
        crash = "raise SystemExit(3)\n"
        with patch.object(ctf, "base_worktree", wraps=ctf.base_worktree) as checkout:
            code, out = self.run_it(self.repo(crash, crash + "# changed\n"))
            checkout.assert_not_called()
        self.assertEqual(code, 1, out)
        self.assertIn("names no failing test", out)

    def test_a_script_runners_bare_fail_names_survive_the_cut_and_match_the_base(self):
        code, out = self.run_it(self.repo(script("test_a", "test_b"), script("test_a") + "# changed\n"))
        self.assertEqual(code, 0, out)
        self.assertIn("a base red, not this pull request's", out)
        self.assertNotIn("names no failing test", out)
        # The log group prints the names the cut dropped above its tail.
        self.assertIn("failing tests named above the cut", out)
        self.assertIn("FAIL: test_a\n", out)

    def test_a_script_runners_bare_fail_only_at_the_head_fails(self):
        code, out = self.run_it(self.repo(script("test_a"), script("test_a", "test_c")))
        self.assertEqual(code, 1, out)
        self.assertIn("failing only at the head: ['FAIL: test_c']", out)

    def worktrees(self, root: Path) -> str:
        return subprocess.run(["git", "-C", str(root), "worktree", "list", "--porcelain"],
                              check=True, capture_output=True, text=True).stdout

    def test_replay_removes_its_worktree_after_a_verdict(self):
        root = self.repo(unit("a"), unit("a") + "# changed\n")
        before = self.worktrees(root)
        code, out = self.run_it(root)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.worktrees(root), before)

    def test_replay_removes_its_worktree_after_an_exception(self):
        root = self.repo(unit("a"), unit("a") + "# changed\n")
        before = self.worktrees(root)
        with patch.object(ctf, "same_at_base", side_effect=RuntimeError("replay failed")):
            with self.assertRaisesRegex(RuntimeError, "replay failed"):
                self.run_it(root)
        self.assertEqual(self.worktrees(root), before)

    def test_without_a_base_every_red_fails_as_before(self):
        code, out = self.run_it(self.repo(unit("a"), unit("a") + "# changed\n"), base=None)
        self.assertEqual(code, 1, out)
        self.assertNotIn("merge parent", out)


# cmux#82289 (2026-12-14, job 151488307332): tests/test_ci_routers_ratchet.py failed at the head on ci-stable's
# scripts/ci/cmux_next_route.py (laid over the checkout), and the merge-parent rerun ran the base's own copy, passed,
# and charged the red to the pull request. A base rerun runs the bytes the head ran: ci-stable laid over the base.
RATCHET = "tests/test_ratchet.py"
RATCHET_BODY = "\n".join([
    "import unittest", "from pathlib import Path", "",
    "class Ratchet(unittest.TestCase):",
    "    def test_no_router_grows(self):",
    "        lines = (Path(__file__).resolve().parents[1] / 'scripts/ci/route.py').read_text().count('\\n')",
    "        self.assertLessEqual(lines, 3)", "",
    "if __name__ == '__main__':", "    unittest.main()", ""])


class BaseRerunLaysCiStable(unittest.TestCase):
    def setUp(self):
        tmp = Path(tempfile.mkdtemp())
        self.root = tmp / "repo"
        (self.root / "tests").mkdir(parents=True)
        (self.root / "scripts" / "ci").mkdir(parents=True)
        git = lambda *a: subprocess.run(["git", "-C", str(self.root), *a], check=True, capture_output=True)  # noqa: E731
        git("init", "-q")
        git("config", "user.email", "t@example.com")
        git("config", "user.name", "t")
        (self.root / "scripts/ci/route.py").write_text("a\nb\n")
        (self.root / RATCHET).write_text(RATCHET_BODY)
        git("add", "-A")
        git("commit", "-qm", "base")
        (self.root / RATCHET).write_text(RATCHET_BODY + "# changed\n")
        git("add", "-A")
        git("commit", "-qm", "head")
        # ci-stable's route.py grew past the ratchet; the job laid it over the head's checkout.
        self.stable = tmp / "ci-infra-stable"
        (self.stable / "scripts" / "ci").mkdir(parents=True)
        (self.stable / "tests").mkdir()
        (self.stable / "scripts/ci/route.py").write_text("a\nb\nc\nd\n")
        (self.root / "scripts/ci/route.py").write_text("a\nb\nc\nd\n")

    def run_it(self, **kw) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = ctf.run([RATCHET], self.root, jobs=1, timeout=120, base="HEAD^1", **kw)
        return code, out.getvalue()

    def test_a_red_from_ci_stable_is_a_base_red(self):
        code, out = self.run_it(stable=self.stable)
        self.assertEqual(code, 0, out)
        self.assertIn("a base red, not this pull request's", out)

    def test_the_runner_temp_root_is_laid_with_no_argument(self):
        with patch.dict("os.environ", {"RUNNER_TEMP": str(self.stable.parent)}):
            code, out = self.run_it()
        self.assertEqual(code, 0, out)

    def test_without_ci_stable_the_rerun_says_it_runs_its_own_copies(self):
        with patch.dict("os.environ", {"RUNNER_TEMP": str(self.root / "none"), "CI_STABLE_ROOT": ""}):
            code, out = self.run_it()
        self.assertEqual(code, 1, out)
        self.assertIn("it passes at the merge parent", out)
        self.assertIn("no ci-stable root", out)


class EveryBaseRerunLays(unittest.TestCase):
    """A script under scripts/ci that makes a worktree of a base to rerun a red in must lay ci-stable over it
    (staged_tests.lay_base), or a red ci-stable's bytes cause is charged to the pull request."""

    def test_every_base_worktree_lays_ci_stable(self):
        ci = Path(__file__).resolve().parents[1] / "scripts" / "ci"
        unlaid = []
        for path in sorted(ci.glob("*.py")):
            text = path.read_text(errors="replace")
            if re.search(r"def base_worktree\(", text) and "staged_tests.lay_base(" not in text:
                unlaid.append(path.name)
        self.assertEqual(unlaid, [], "a base rerun runs the base's own tests/ and scripts/ci, not the ci-stable "
                                     "the head ran: call staged_tests.lay_base on its worktree")


class CuevalPackageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.package = self.root / "evals/computer-use/cueval"
        self.package.mkdir(parents=True)
        (self.package / "__init__.py").write_text("")
        (self.package / "fixture.py").write_text("VALUE = 42\n")
        self.test = self.package / "selected_test.py"
        self.path = self.test.relative_to(self.root).as_posix()
        # A sibling test must never run merely because this package was selected.
        (self.package / "unrelated_test.py").write_text(
            "raise AssertionError('unrelated test was imported')\n")

    def test_relative_imports_work_in_both_test_modes(self):
        body = ("import unittest\nfrom .fixture import VALUE\n"
                "class T(unittest.TestCase):\n"
                "    def test_value(self): self.assertEqual(VALUE, 42)\n")
        for suffix in ("", "if __name__ == '__main__':\n    unittest.main()\n"):
            with self.subTest(has_main=bool(suffix)):
                self.test.write_text(body + suffix)
                path, ok, output = ctf.run_one(self.path, self.root, 10)
                self.assertEqual(path, self.path)
                self.assertTrue(ok, output)
                self.assertIn("Ran 1 test", output)

    def test_main_and_discovery_still_reject_failed_tests(self):
        body = ("import unittest\nfrom .fixture import VALUE\n"
                "class T(unittest.TestCase):\n"
                "    def test_red(self): self.assertEqual(VALUE, 43)\n")
        for suffix in ("", "if __name__ == '__main__':\n    unittest.main()\n"):
            with self.subTest(has_main=bool(suffix)):
                self.test.write_text(body + suffix)
                _, ok, output = ctf.run_one(self.path, self.root, 10)
                self.assertFalse(ok, output)
                self.assertIn("FAIL: test_red", output)
                self.assertIn("Ran 1 test", output)

    def test_empty_unittest_script_cannot_pass(self):
        self.test.write_text("import unittest\nif __name__ == '__main__':\n    unittest.main()\n")
        _, ok, output = ctf.run_one(self.path, self.root, 10)
        self.assertFalse(ok, output)
        self.assertIn("Ran 0 tests", output)

    def test_nonpackage_test_keeps_original_script_invocation(self):
        path = self.root / "scripts/test_plain.py"
        path.parent.mkdir()
        path.write_text("if __name__ == '__main__':\n    print('PASS')\n")
        cmd, cwd = ctf.command("scripts/test_plain.py", self.root)
        self.assertEqual(cmd, [sys.executable, "scripts/test_plain.py"])
        self.assertEqual(cwd, self.root)


if __name__ == "__main__":
    unittest.main()
