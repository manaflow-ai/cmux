#!/usr/bin/env python3
"""scripts/ci/new_red_only.sh: a red base excuses only the failures it already has.

Each case builds a two-commit repo (HEAD^1 the base, HEAD the change) whose checker prints what the file `out`
holds and exits red when it holds a line, and runs the wrapper in it.
"""
import fnmatch
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parent.parent
WRAPPER = ROOT / "scripts/ci/new_red_only.sh"
ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@x", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@x", "ROUTER_ONLY": ""}


def git(cwd, *args):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, env=ENV)


class WrapperTest(unittest.TestCase):
    def run_pair(self, base_out, head_out, env=None):
        """base_out/head_out: the checker's output at each commit ('' is green). Returns (rc, output)."""
        d = Path(tempfile.mkdtemp(prefix="nro-test."))
        self.addCleanup(shutil.rmtree, d, True)
        git(d, "init", "-q")
        (d / "check.sh").write_text('#!/usr/bin/env bash\nf="$(dirname "$0")/out"\n[ -s "$f" ] || exit 0\ncat "$f"\nexit 1\n')
        for text in (base_out, head_out):
            (d / "out").write_text(text)
            git(d, "add", "-A")
            git(d, "commit", "-q", "--allow-empty", "-m", "c")
        p = subprocess.run(["bash", str(WRAPPER), "chk", "--", "bash", "check.sh"], cwd=d, capture_output=True,
                           text=True, env={**ENV, **(env or {})})
        return p.returncode, p.stdout + p.stderr

    def test_green_base_red_head_fails(self):
        self.assertNotEqual(self.run_pair("", "FAIL: test_a (m.C)\n")[0], 0)

    def test_same_red_passes(self):
        self.assertEqual(self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\n")[0], 0)

    def test_new_test_id_fails(self):
        rc, out = self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\nFAIL: test_b (m.C)\n")
        self.assertNotEqual(rc, 0)
        self.assertIn("test_b", out)

    def test_pytest_ids_ignore_the_message(self):
        base = "FAILED tests/t.py::test_a - assert 1 == 2\n"
        self.assertEqual(self.run_pair(base, "FAILED tests/t.py::test_a - assert 3 == 4\n")[0], 0)
        self.assertNotEqual(self.run_pair(base, base + "FAILED tests/t.py::test_b - x\n")[0], 0)

    def test_moved_line_and_timing_are_not_new(self):
        base = "a/b.swift:10: forbidden call (took 1.2s)\n"
        head = "a/b.swift:42: forbidden call (took 3.4s)\n"
        self.assertEqual(self.run_pair(base, head)[0], 0)

    def test_temp_and_checkout_paths_are_not_new(self):
        base = "bad thing at /tmp/tmp.AbC123/x.txt 0x7fff1234\n"
        head = "bad thing at /tmp/tmp.ZzY987/x.txt 0x1111\n"
        self.assertEqual(self.run_pair(base, head)[0], 0)

    def test_new_line_in_a_free_text_checker_fails(self):
        rc, out = self.run_pair("a.swift: over budget\n", "a.swift: over budget\nb.swift: over budget\n")
        self.assertNotEqual(rc, 0)
        self.assertIn("b.swift", out)

    def test_a_count_changing_is_not_new(self):
        self.assertEqual(self.run_pair("3 failure(s)\na: bad\nb: bad\nc: bad\n", "2 failure(s)\na: bad\nb: bad\n")[0], 0)

    def test_a_second_copy_of_a_line_is_new(self):
        self.assertNotEqual(self.run_pair("a: bad\n", "a: bad\na: bad\n")[0], 0)

    def test_structured_lines_are_the_identity(self):
        base = "noise 1\nred: src/a.swift: forbidden\n"
        self.assertEqual(self.run_pair(base, "noise 2\nred: src/a.swift: forbidden\n")[0], 0)
        self.assertNotEqual(self.run_pair(base, base + "red: src/b.swift: forbidden\n")[0], 0)

    def test_fixing_one_of_two_reds_passes(self):
        self.assertEqual(self.run_pair("FAIL: test_a (m.C)\nFAIL: test_b (m.C)\n", "FAIL: test_a (m.C)\n")[0], 0)

    def test_exit_only_opt_out_needs_no_new_line(self):
        rc, out = self.run_pair("a: bad\n", "a: bad\nb: bad\n", {"NEW_RED_ONLY_EXIT_ONLY": "output has random order"})
        self.assertEqual(rc, 0)
        self.assertIn("output has random order", out)

    def test_base_run_receives_head_output_path_and_head_run_clears_inherited_value(self):
        d = Path(tempfile.mkdtemp(prefix="nro-head-out."))
        self.addCleanup(shutil.rmtree, d, True)
        git(d, "init", "-q")
        head_marker = d / "head-saw-env.txt"
        base_marker = d / "seen-head-out.txt"
        script = (
            "#!/usr/bin/env bash\n"
            "if [[ -n \"${CMUX_NEW_RED_ONLY_HEAD_OUT:-}\" ]]; then\n"
            f"  cat \"$CMUX_NEW_RED_ONLY_HEAD_OUT\" > {shlex.quote(str(base_marker))}\n"
            "  echo 'FAIL: test_a (m.C)'\n"
            "  exit 1\n"
            "fi\n"
            f"echo clear > {shlex.quote(str(head_marker))}\n"
            "echo 'FAIL: test_a (m.C)'\n"
            "echo 'FAILED: tests/test_a.py (exit 1)'\n"
            "exit 1\n"
        )
        (d / "check.sh").write_text(script)
        git(d, "add", "-A")
        git(d, "commit", "-q", "-m", "base")
        git(d, "commit", "-q", "--allow-empty", "-m", "head")
        p = subprocess.run(
            ["bash", str(WRAPPER), "chk", "--", "bash", "check.sh"],
            cwd=d,
            capture_output=True,
            text=True,
            env={**ENV, "CMUX_NEW_RED_ONLY_HEAD_OUT": "/stale/outer/head.out"},
        )
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertTrue(head_marker.is_file(), "head pass must unset inherited CMUX_NEW_RED_ONLY_HEAD_OUT")
        self.assertTrue(base_marker.is_file(), "expected CMUX_NEW_RED_ONLY_HEAD_OUT to be passed to the base run")
        self.assertIn("FAILED: tests/test_a.py (exit 1)", base_marker.read_text())


class PythonComparisonRetry(unittest.TestCase):
    def run_retry(self, *, added_failure=False, incomplete=False, moved_head=False, changed_args=False,
                  changed_paths=False):
        with tempfile.TemporaryDirectory(prefix="nro-retry.") as temp:
            root = Path(temp)
            repo = root / "repo"
            repo.mkdir()
            tools = root / "tools"
            tools.mkdir()
            (root / "kill-base").touch()
            git(repo, "init", "-q")
            (repo / "check.sh").write_text(
                'if [[ -n "${CMUX_GUARDS_HEAD_SHA:-}" ]]; then\n'
                '  echo base >> "$FIXTURE/calls"\n'
                '  if [[ -f "$FIXTURE/kill-base" ]]; then\n'
                '    mv "$FIXTURE/kill-base" "$FIXTURE/killed-base"\n'
                '    kill -KILL 0\n'
                '  fi\n'
                'else\n'
                '  echo head >> "$FIXTURE/calls"\n'
                'fi\n'
                'cat failures\n'
                'echo "==> 2 tests in 0.2s (jobs=2, serial=0); 1 failed"\n'
                'exit 1\n'
            )
            shared = "FAIL: shared (example.Case)\n"
            (repo / "failures").write_text(shared)
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "base")
            (repo / "failures").write_text(shared + ("FAIL: added (example.Case)\n" if added_failure else ""))
            git(repo, "add", "-A")
            git(repo, "commit", "-q", "--allow-empty", "-m", "head")
            argv = ["bash", str(WRAPPER), "python-tests-reading-changes", "--", "bash", "check.sh"]
            paths = tools / "changed-paths.txt"
            paths.write_text("a.yml\n")
            env = {**ENV, "CI_TOOLS": str(tools), "RUNNER_TEMP": str(root), "FIXTURE": str(root),
                   "CI_PATHS_FILE": str(paths)}
            first = subprocess.run(argv, cwd=repo, env=env, capture_output=True, text=True,
                                   start_new_session=True, timeout=15)
            self.assertEqual(first.returncode, -signal.SIGKILL, first.stdout + first.stderr)
            checkpoint = tools / "python-tests-reading-changes-head"
            if incomplete and checkpoint.exists():
                checkpoint.write_text(checkpoint.read_text().splitlines()[0] + "\n" + shared)
            if moved_head:
                git(repo, "reset", "--soft", "HEAD^1")
                git(repo, "commit", "-q", "--allow-empty", "-m", "different head")
            if changed_paths:
                paths.write_text("b.yml\n")
            if changed_args:
                argv.append("different")
            retry_env = {**env, "CMUX_NEW_RED_ONLY_RESUME": "1"}
            second = subprocess.run(argv, cwd=repo, env=retry_env, capture_output=True, text=True,
                                    start_new_session=True, timeout=15)
            self.assertFalse(checkpoint.exists())
            return second, (root / "calls").read_text().splitlines()

    def test_retry_runs_only_base_after_a_completed_head(self):
        result, calls = self.run_retry()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["head", "base", "base"])
        self.assertIn("Resuming python-tests-reading-changes base comparison", result.stdout)

    def test_retry_still_rejects_a_new_failure(self):
        result, calls = self.run_retry(added_failure=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(calls, ["head", "base", "base"])
        self.assertIn("FAIL: added", result.stdout)

    def test_retry_rechecks_an_incomplete_or_stale_head(self):
        for kwargs in ({"incomplete": True}, {"moved_head": True}, {"changed_args": True}, {"changed_paths": True}):
            with self.subTest(**kwargs):
                result, calls = self.run_retry(**kwargs)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["head", "base", "head", "base"])


class OptOutsTest(unittest.TestCase):
    def test_every_opt_out_in_the_step_table_and_scripts_names_its_reason(self):
        texts = {"ci/steps.toml": (ROOT / "ci/steps.toml").read_text()}
        for p in (ROOT / "scripts/ci").glob("*.sh"):
            texts[str(p.relative_to(ROOT))] = p.read_text()
        found = []
        for path, text in texts.items():
            if path.endswith("new_red_only.sh"):
                continue
            for m in re.finditer(r"NEW_RED_ONLY_EXIT_ONLY=(\S*)", text):
                found.append((path, m.group(1)))
        for path, value in found:
            self.assertRegex(value, r"""^(['"])[^'"]{12,}\1$""", f"{path}: an exit-only opt-out needs a reason of words")

    def test_the_retired_line_regex_is_gone(self):
        self.assertNotIn("NEW_RED_ONLY_LINES", (ROOT / "ci/steps.toml").read_text())

    def test_every_new_red_only_step_runs_the_wrapper_by_its_table_name(self):
        t = all_steps()
        users = [k for k, v in t.items() if "new_red_only.sh" in v["run"]]
        self.assertGreaterEqual(len(users), 14)
        for k in users:
            # a step's inputs cover the wrapper by its path, a glob, or its generated inputs_from list
            listed = t[k]["inputs"] + ((ROOT / t[k]["inputs_from"]).read_text().split() if t[k].get("inputs_from") else [])
            self.assertTrue(any(fnmatch.fnmatchcase("scripts/ci/new_red_only.sh", g) for g in listed), k)

    def test_a_land_gate_that_runs_one_test_file_compares_with_the_base(self):
        # The land gates check runs at every landing head. A lone test file run bare there goes red on a red the base
        # already has: next-acpmux-test-shards failed every acpmux pull request on five ungated modules none of them
        # added. Through new_red_only.sh it fails only on a line the base lacks.
        exempt = {
            "ci-step-table-land": "the step table itself: a base red there is the pipeline's own break, fixed first",
        }
        lone = re.compile(r"\s*python3( -I)? tests/test_\w+\.py\s*")
        bare = [k for k, v in all_steps().items()
                if v.get("land_gate") and k not in exempt and lone.fullmatch(v["run"])]
        self.assertEqual(bare, [], "run these land gates through scripts/ci/new_red_only.sh NAME -- CMD")


def all_steps() -> dict:
    """ci/steps.toml with each ci/steps.d/NAME.toml beside it (ci_steps.ENTRIES)."""
    steps = dict(tomllib.loads((ROOT / "ci/steps.toml").read_text())["step"])
    for p in sorted((ROOT / "ci/steps.d").glob("*.toml")):
        steps.update(tomllib.loads(p.read_text()).get("step", {}))
    return steps


if __name__ == "__main__":
    unittest.main()
