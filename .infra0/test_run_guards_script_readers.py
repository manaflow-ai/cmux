#!/usr/bin/env python3
"""run_guards.py runs cmux's own tests of a script this change alters, and charges their red to the change.

2026-12-14: cmux-infra#8243 changed scripts/ci/nightly_speed.py; cmux's tests/test_nightly_speed.py (no copy here)
asserted the old stages, and only feat-cmux-next found out, after ci-infra/stable moved (fixed by cmux#83888).
"""
from __future__ import annotations

import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_guards  # noqa: E402

READER = '''import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts", "ci"))
import stages
assert stages.STAGES == ["build"], stages.STAGES
'''
BY_PATH = 'import runpy\nruntest = runpy.run_path("scripts/ci/other.py")\n'
UNITTEST_READER = '''import os, sys, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts", "ci"))
import stages


class T(unittest.TestCase):
    def test_red_on_this_host_already(self):
        self.fail("cmux's own red")

    def test_stages(self):
        self.assertEqual(stages.STAGES, ["build"])


unittest.main()
'''
GIT_ENV = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
IDENT = ["-c", "user.name=t", "-c", "user.email=t@t"]


def tree(root: Path, files: dict[str, str]) -> Path:
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    return root


def cmux_checkout(root: Path, files: dict[str, str]) -> Path:
    tree(root, {".github/workflows/ci.yml": "on: push\n", **files})
    for args in (["init", "-q"], ["add", "-A"], [*IDENT, "commit", "-q", "-m", "c"]):
        subprocess.run(["git", "-C", str(root), *args], check=True, env=GIT_ENV)
    return root


def copy_overlay(src: Path, cmux: Path) -> None:
    for sub in ("scripts/ci", "tests"):
        if (src / sub).is_dir():
            shutil.copytree(src / sub, cmux / sub, dirs_exist_ok=True)


class ScriptReaders(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.base = tree(self.tmp / "base", {"guards.txt": "", "scripts/ci/stages.py": 'STAGES = ["build"]\n',
                                             "scripts/ci/other.py": "X = 1\n"})
        self.src = tree(self.tmp / "src", {"guards.txt": "", "scripts/ci/stages.py": 'STAGES = ["build", "queue:a"]\n',
                                           "scripts/ci/other.py": "X = 1\n"})
        self.cmux = cmux_checkout(self.tmp / "cmux", {
            "scripts/ci/stages.py": 'STAGES = ["build"]\n', "scripts/ci/other.py": "X = 1\n",
            "tests/test_stages.py": READER, "tests/test_other.py": BY_PATH,
            "tests/test_unrelated.py": "import stages\n", "tests/helper_stages.py": READER})

    def test_a_cmux_test_of_an_altered_script_is_selected_and_no_other(self) -> None:
        self.assertEqual(run_guards.changed_scripts(self.src, self.base), {"stages"})
        # test_unrelated imports a name but never names scripts/ci; helper_* is no test file.
        self.assertEqual(run_guards.script_readers(self.cmux, self.src, self.base), ["tests/test_stages.py"])

    def test_a_path_read_counts_and_a_copy_here_takes_the_test_over(self) -> None:
        (self.src / "scripts/ci/other.py").write_text("X = 2\n")
        self.assertEqual(run_guards.script_readers(self.cmux, self.src, self.base),
                         ["tests/test_other.py", "tests/test_stages.py"])
        tree(self.src, {"tests/test_stages.py": READER})
        self.assertEqual(run_guards.script_readers(self.cmux, self.src, self.base), ["tests/test_other.py"])

    def test_no_base_or_no_change_selects_nothing(self) -> None:
        self.assertEqual(run_guards.script_readers(self.cmux, self.src, None), [])
        self.assertEqual(run_guards.script_readers(self.cmux, self.base, self.base), [])

    def run_main(self, src: Path) -> tuple[int, str]:
        out = io.StringIO()
        with mock.patch.object(run_guards, "HERE", src), mock.patch.object(run_guards, "ensure_requirements"), \
                mock.patch.object(run_guards, "overlay", copy_overlay), contextlib.redirect_stdout(out), \
                mock.patch.dict("os.environ", {"GITHUB_EVENT_NAME": "push"}):
            code = run_guards.main(["--cmux", str(self.cmux), "--base-infra", str(self.base), "--jobs", "2",
                                    "--timeout", "60"])
        return code, out.getvalue()

    def test_the_change_that_breaks_a_cmux_test_is_red_here(self) -> None:
        code, out = self.run_main(self.src)
        self.assertEqual(code, 1, out)
        self.assertIn("new red (1): ['tests/test_stages.py']", out)

    def test_a_copy_here_that_matches_the_script_is_green(self) -> None:
        fixed = READER.replace('["build"]', '["build", "queue:a"]')
        tree(self.src, {"tests/test_stages.py": fixed})
        code, out = self.run_main(self.src)
        self.assertEqual(code, 0, out)

    def commit(self, rel: str, text: str) -> None:
        (self.cmux / rel).write_text(text)
        subprocess.run(["git", "-C", str(self.cmux), *IDENT, "commit", "-qam", "red"], check=True, env=GIT_ENV)

    def test_a_cmux_test_red_on_the_base_the_same_way_is_not_charged(self) -> None:
        self.commit("tests/test_stages.py", 'raise SystemExit("cmux\'s own red")\n' + READER)
        code, out = self.run_main(self.src)
        self.assertEqual(code, 0, out)
        self.assertIn("is red on the base the same way", out)

    def test_a_cmux_test_red_on_the_base_that_this_change_fails_more_is_charged(self) -> None:
        # The cmux-infra#8243 shape: one case red on the base already (Mac-only there), one more red by the change.
        self.commit("tests/test_stages.py", UNITTEST_READER)
        code, out = self.run_main(self.src)
        self.assertEqual(code, 1, out)
        self.assertIn("new red (1): ['tests/test_stages.py']", out)
        self.assertIn("makes more of it fail", out)
        self.assertIn("test_stages", out)

    def test_failing_names_compare_cases_or_else_the_last_line_without_paths(self) -> None:
        out = "FAIL: test_a (m.T.test_a)\n...\nERROR: test_b (m.T.test_b)\n"
        self.assertEqual(run_guards.failing_names(out), {"m.T.test_a:test_a", "m.T.test_b:test_b"})
        self.assertEqual(run_guards.failing_names("x\nFileNotFoundError: /tmp/a/b.json\n"),
                         run_guards.failing_names("FileNotFoundError: /var/c/b.json"))
        self.assertEqual(run_guards.failing_names(""), set())


class BaseIsRequired(unittest.TestCase):
    """2026-12-14 router-review of cmux-infra#8568: with no --base-infra, no cmux test of an altered script ran and
    nothing said so. CI always passes it, and run_guards refuses a CI run without it."""

    def test_ci_without_a_base_or_with_a_wrong_one_is_refused(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        cmux = cmux_checkout(tmp / "cmux", {})
        for env, extra in (({"GITHUB_ACTIONS": "true"}, []), ({}, ["--base-infra", str(tmp)])):
            err = io.StringIO()
            with mock.patch.object(run_guards, "ensure_requirements"), mock.patch.dict("os.environ", env), \
                    contextlib.redirect_stderr(err):
                self.assertEqual(run_guards.main(["--cmux", str(cmux), *extra]), 2, err.getvalue())
            self.assertIn("::error::", err.getvalue())

    def test_the_guards_step_always_passes_the_base(self) -> None:
        wf = (Path(__file__).resolve().parent.parent / ".github/workflows/cmux-guards.yml").read_text()
        step = wf[wf.index("- name: cmux guard tests (cmux/run_guards.py)"):]
        step = step[:step.index("\n  guards:")]
        self.assertIn("python3 infra/cmux/run_guards.py --cmux cmux --base-infra base/cmux ", step)
        self.assertIn("exit 1", step)


if __name__ == "__main__":
    unittest.main()
