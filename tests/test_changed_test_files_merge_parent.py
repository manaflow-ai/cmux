#!/usr/bin/env python3
"""changed_test_files --run --base: a changed test file red the same way at the merge parent is the base's.

cmux#78613 (2026-12-09) changed scripts/cmux-next/loop.py and tests/test_loop_shim.py; three ShimRefreshedOnPush tests
failed on the PR and on feat-cmux-next alike, and the land queue refused the PR for want of a base verdict."""
from __future__ import annotations

import io
import contextlib
import subprocess
import sys
import tempfile
import unittest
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
        code, out = self.run_it(self.repo(crash, crash + "# changed\n"))
        self.assertEqual(code, 1, out)
        self.assertIn("names no failing test", out)

    def test_without_a_base_every_red_fails_as_before(self):
        code, out = self.run_it(self.repo(unit("a"), unit("a") + "# changed\n"), base=None)
        self.assertEqual(code, 1, out)
        self.assertNotIn("merge parent", out)


if __name__ == "__main__":
    unittest.main()
