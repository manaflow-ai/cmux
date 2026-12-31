#!/usr/bin/env python3
"""scripts/ci/new_red_only.sh: a red base excuses only the failures it already has.

Each case builds a two-commit repo (HEAD^1 the base, HEAD the change) whose checker prints what the file `out`
holds and exits red when it holds a line, and runs the wrapper in it.
"""
import atexit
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
import concurrent.futures
import math
import multiprocessing
import threading
import time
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
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

WRAPPER = ROOT / "scripts/ci/new_red_only.sh"


def without_gate_env(env):
    """env less every variable scripts/ci/new_red_only.sh reads or hands its command, and CI_STEP_DEADLINE, which
    ci_steps.py hands the gate. A test run inside the gate's base pass or its run-it-again-alone pass inherits them,
    and the gate fixtures it spawns then take that pass's branch: cmux#85529 (job 153349555317) recorded
    ['base', 'base'] for ['head', 'base', 'recheck']. The names are read from the gate, so a new one is dropped too.
    CI_TOOLS is where the gate keeps the head's results for a retry: two fixtures that commit in one second have one
    commit id, and the second resumed the first one's (cmux#89134 recorded ['base'] for ['head', 'base'])."""
    gate = (Path(__file__).resolve().parents[1] / "scripts/ci/new_red_only.sh").read_text()
    names = {"CI_STEP_DEADLINE", "CI_TOOLS", *re.findall(r"\b(?:CI_|CMUX_)?NEW_RED_ONLY_[A-Z0-9_]+", gate),
             *re.findall(r'\b([A-Z][A-Z0-9_]*)="\$', gate)}
    return {key: value for key, value in env.items()
            if key not in names and not re.match(r"(?:CI_|CMUX_)?NEW_RED_ONLY_", key)}


ENV = git_fixture_env.fixture_env({
    **without_gate_env(os.environ),
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@x",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@x",
    "ROUTER_ONLY": "",
    "CMUX_CI_SHARED_CACHE_DIR": "",
    "PRISM_DAEMON_SOCKET": "",
})
# Keep ENV free of gate-owned variables (checked by GateEnvTest), while disabling
# base-cache lookup subprocesses in wrapper tests that do not exercise base caching.
WRAPPER_ENV = {**ENV, "CMUX_NEW_RED_ONLY_BASE_CACHE": "0"}

_TEMPLATE_GIT_DIR = None
_TEMPLATE_OWNER_PID = None


def _template_git_dir() -> Path:
    global _TEMPLATE_GIT_DIR, _TEMPLATE_OWNER_PID
    if _TEMPLATE_GIT_DIR is None or not (_TEMPLATE_GIT_DIR / ".git").is_dir():
        tmp = Path(tempfile.mkdtemp(prefix="nro-git-tpl."))
        owner_pid = os.getpid()
        _TEMPLATE_GIT_DIR = tmp
        _TEMPLATE_OWNER_PID = owner_pid

        def _cleanup(path: Path = tmp, pid: int = owner_pid) -> None:
            if os.getpid() == pid:
                shutil.rmtree(path, True)

        atexit.register(_cleanup)
        subprocess.run(["git", "init", "-q"], cwd=tmp, check=True, capture_output=True, env=ENV)
        cfg = tmp / ".git" / "config"
        cfg.write_text(cfg.read_text(encoding="utf-8") + "\n" + git_fixture_env.CONFIG_FILE_OPT_OUT, encoding="utf-8")
    return _TEMPLATE_GIT_DIR / ".git"


def init_repo(cwd: Path) -> None:
    """Populate a fresh temp git repo from the pre-initialized template (avoids ~40 git-init forks)."""
    shutil.copytree(_template_git_dir(), cwd / ".git")


def git(cwd, *args):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, env=ENV)


class GateEnvTest(unittest.TestCase):
    def test_every_variable_the_gate_passes_is_dropped(self):
        passed = {"CI_TOOLS": "/t", "CMUX_NEW_RED_ONLY_HEAD_OUT": "h", "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "r", "CMUX_GUARDS_HEAD_SHA": "s",
                  "CMUX_NEW_RED_ONLY_RESUME": "0", "CMUX_NEW_RED_ONLY_BASE_CACHE": "0", "NEW_RED_ONLY_RECHECK": "0",
                  "NEW_RED_ONLY_MARGIN_S": "0", "NEW_RED_ONLY_EXIT_ONLY": "x", "NEW_RED_ONLY_BASE_TIER": "1",
                  "CI_STEP_DEADLINE": "1", "CI_NEW_RED_ONLY_EXCUSED_FILE": "/tmp/excused"}
        self.assertEqual(without_gate_env({**passed, "PATH": "/bin"}), {"PATH": "/bin"})
        self.assertFalse(set(passed) & set(ENV))


class WrapperTest(unittest.TestCase):
    def run_pair(self, base_out, head_out, env=None, overlay=None, where=None):
        """base_out/head_out: the checker's output at each commit ('' is green). overlay: files laid over the head's
        checkout after its commit, as ci.yml lays cmux-infra's; the checker also prints scripts/ci/finding.
        where: the head checkout's directory (default a new temp dir). The checker prints @ROOT@ as its own checkout's
        path, as a guard that reads the whole tree prints each file it finds. Returns (rc, output)."""
        d = Path(where) if where else Path(tempfile.mkdtemp(prefix="nro-test."))
        d.mkdir(parents=True, exist_ok=True)
        self.addCleanup(shutil.rmtree, d, True)
        init_repo(d)
        (d / "check.sh").write_text(
            '#!/usr/bin/env bash\nf="$(dirname "$0")/out"\ng="$(dirname "$0")/scripts/ci/finding"\n'
            '[ -s "$f" ] || [ -s "$g" ] || exit 0\nsed "s#@ROOT@#$(pwd)#g" "$f"\n[ ! -f "$g" ] || cat "$g"\nexit 1\n')
        for text in (base_out, head_out):
            (d / "out").write_text(text)
            git(d, "add", "-A")
            git(d, "commit", "-q", "--allow-empty", "-m", "c")
        for path, text in (overlay or {}).items():
            (d / path).parent.mkdir(parents=True, exist_ok=True)
            (d / path).write_text(text)
        p = subprocess.run(["bash", str(WRAPPER), "chk", "--", "bash", "check.sh"], cwd=d, capture_output=True,
                           text=True, env={**WRAPPER_ENV, **(env or {})}, stdin=subprocess.DEVNULL)
        return p.returncode, p.stdout + p.stderr

    def test_runner_lines_judge_a_shell_guard_run_not_its_setup_chatter(self):
        # shell_guards_reading_changes.py prints FAILED <guard> (exit N) per red guard and no test ids. cmux#70150's
        # head run printed submodule-init and simulator lines its base run did not (a UDID keeps its hex letters
        # after the digit mask) while both failed the same guard, and the step failed twice on those lines alone.
        base = "2 changed path(s) select 3 shell guard(s)\nFAILED tests/test_a.sh (exit 1)\n"
        head = ("2 changed path(s) select 3 shell guard(s)\n"
                "Submodule 'ghostty-next' (https://example.invalid/g.git) registered for path 'ghostty-next'\n"
                "ios-live: made cmux-ios-live-1 (4AF3C2E1-9B7D-4E2A-AF10-C3D2B1E0F9AB): iPhone 17 Pro\n"
                "FAILED tests/test_a.sh (exit 1)\n")
        rc, out = self.run_pair(base, head)
        self.assertEqual(rc, 0, out)

    def test_python_lane_colon_form_is_an_id_too(self):
        # run_python_test_lane.py prints "FAILED: path (exit N)"; cmux#78334 (2026-12-09) found that form compared
        # line by line, so a base run's setup lines and a head run's differed and read as a new red.
        base = "Submodule 'g' registered for path 'g'\nFAILED: tests/test_a.py (exit 1)\n"
        head = "ios-live: made sim-ABCD-1F2E\nFAILED tests/test_a.py (exit 1)\n"
        self.assertEqual(self.run_pair(base, head)[0], 0)
        rc, out = self.run_pair(base, head + "FAILED: tests/test_b.py (exit 1)\n")
        self.assertNotEqual(rc, 0, out)
        self.assertIn("tests/test_b.py", out)

    def test_a_guard_the_base_passes_is_still_the_changes_red(self):
        rc, out = self.run_pair("FAILED tests/test_a.sh (exit 1)\n",
                                "FAILED tests/test_a.sh (exit 1)\nFAILED tests/test_b.sh (exit 1)\n")
        self.assertNotEqual(rc, 0, out)
        self.assertIn("FAILED tests/test_b.sh (exit 1)", out)

    def test_green_base_red_head_fails(self):
        self.assertNotEqual(self.run_pair("", "FAIL: test_a (m.C)\n")[0], 0)

    def test_same_red_passes(self):
        self.assertEqual(self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\n")[0], 0)

    def test_red_base_without_failure_lines_cannot_excuse_a_named_head_red(self):
        # Both checkers exit red, but the base's warning-only output normalizes
        # to an empty file. NR==FNR incorrectly treats the head as the first file.
        rc, out = self.run_pair("::warning::no comparable failure\n",
                                "FAIL: test_new (m.C)\n")
        self.assertNotEqual(rc, 0, out)
        self.assertIn("adds failures the base lacks", out)
        self.assertIn("test_new", out.split("adds failures the base lacks", 1)[1])

    def test_the_base_tier_fails_a_red_the_parent_shares(self):
        # On a feat-cmux-next tip HEAD^1 is the previous tip: excusing its red hid base reds after their first run.
        rc, out = self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\n", {"NEW_RED_ONLY_BASE_TIER": "1"})
        self.assertNotEqual(rc, 0, out)
        self.assertIn("red on this feat-cmux-next tip", out)

    def test_new_test_id_fails(self):
        rc, out = self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\nFAIL: test_b (m.C)\n")
        self.assertNotEqual(rc, 0)
        self.assertIn("test_b", out)

    def test_a_whole_tree_unittest_red_on_the_base_still_fails_on_a_new_finding(self):
        """cmux#78248 (2026-12-11): test_ci_workflow_file_size.py was red on the base for cmux-next.yml; the change
        pushed nightly.yml over 480,000 bytes too. One test id on both sides, so the land gate read "red on the base
        too" and passed. A guard that reads every workflow fails in one test whatever file it finds: the finding lines
        in its message (a repo path, then a colon) are the identity, the id alone is not."""
        block = ("======================================================================\n"
                 "FAIL: test_every_workflow_is_under_the_limit_with_room (__main__.WorkflowFileSize.test_every_workflow_is_under_the_limit_with_room)\n"
                 "----------------------------------------------------------------------\n"
                 "Traceback (most recent call last):\n"
                 '  File "/tmp/cbw-1/merge/tests/test_ci_workflow_file_size.py", line 89, in test_every_workflow_is_under_the_limit_with_room\n'
                 '    self.assertEqual(findings, [], "\\n" + "\\n".join(findings))\n'
                 "AssertionError: Lists differ: [\".github/workflows/cmux-next.yml: 483,086[%d chars]tes\"] != []\n\n"
                 "Diff is %d characters long. Set self.maxDiff to None to see it. : \n%s\n"
                 "----------------------------------------------------------------------\n"
                 "Ran 3 tests in 0.040s\n\nFAILED (failures=1)\n")
        cmux_next = ".github/workflows/cmux-next.yml: 483,086 bytes, within 32,000 bytes of the limit (512,000 bytes).\n"
        nightly = ".github/workflows/nightly.yml: 480,969 bytes, within 32,000 bytes of the limit (512,000 bytes).\n"
        base = block % (543, 646, cmux_next)
        rc, out = self.run_pair(base, block % (1120, 1274, cmux_next + nightly))
        self.assertNotEqual(rc, 0, out)
        self.assertIn("nightly.yml", out.split("adds failures the base lacks", 1)[-1])
        # The same findings with new sizes, timings and temp paths are the base's red.
        self.assertEqual(self.run_pair(base, block.replace("0.040s", "0.029s") % (540, 640, cmux_next.replace("483,086", "483,500")))[0], 0)

    def test_a_finding_under_the_base_trees_own_path_is_the_bases_red_84176(self):
        """cmux#84176 (2026-12-15, jobs 152638743775 and 152638675371): tests/test_ci_self_hosted_guard.sh printed the
        same nightly-classic-handoff.yml finding on the head and on the base, each under its own checkout's path. The
        base replay's tree is mktemp's new-red-only.XXXXXX, here new-red-only.BZ5zie: the finding lines' digits were
        masked before the checkout path was, so the base's path no longer matched and read <tmp>, the head's read
        <root>, and the land gate refused a change that touched neither the workflow nor the finding."""
        letters = "".join(chr(ord("a") + b % 26) for b in os.urandom(10))
        head = Path("/tmp") / f"nro-root-{letters}"  # no digit in the head's path, as /home/runner/work/cmux/cmux
        self.addCleanup(shutil.rmtree, head, True)
        temp = Path(tempfile.mkdtemp(prefix="nro-rt9-"))  # a digit in the base tree's path, as BZ5zie
        self.addCleanup(shutil.rmtree, temp, True)
        out = ("FAIL: workflow references a self-hosted runner.\n"
               "@ROOT@/.github/workflows/nightly-classic-handoff.yml:20:    runs-on: cmux-linux-nightly\n")
        rc, text = self.run_pair(out, out, env={"RUNNER_TEMP": str(temp)}, where=head)
        self.assertEqual(rc, 0, text)
        # A finding the base lacks is still the change's red.
        added = out + "@ROOT@/.github/workflows/other.yml:7:    runs-on: cmux-linux-nightly\n"
        rc, text = self.run_pair(out, added, env={"RUNNER_TEMP": str(temp)}, where=head.with_name(head.name + "-b"))
        self.addCleanup(shutil.rmtree, head.with_name(head.name + "-b"), True)
        self.assertNotEqual(rc, 0, text)
        self.assertIn("other.yml", text.split("adds failures the base lacks", 1)[-1])

    def test_a_subtest_count_moved_by_the_change_is_not_new_84421(self):
        """cmux#84421 (2026-12-15, job 152608869829): the change added a workflow, so a base red's subTest over every
        workflow printed count=354 where the base printed count=353, read as a new failure. A subTest's numeric value
        is no identity, as line=N is not (cmux#76955); a second failure of the same test still is."""
        name = "FAIL: test_x (m.C.test_x) (files=['a.yml', 'b.yml'], count=%d)\n"
        self.assertEqual(self.run_pair(name % 353, name % 354)[0], 0)
        self.assertNotEqual(self.run_pair(name % 353, name % 354 + name % 2)[0], 0)

    def test_a_python_warning_inside_a_fail_block_is_not_a_finding_81947(self):
        """cmux#81947 (2026-12-13): another test's ResourceWarning, printed alongside, landed inside a FAIL block the
        base shared and read as three new findings."""
        block = "FAIL: test_x (m.C)\nTraceback (most recent call last):\nAssertionError: boom\n%s"
        warn = ("......scripts/ci/base_red_excuse.py:1167: ResourceWarning: unclosed file <_io.BufferedReader name=6>\n"
                "/usr/lib/python3.12/traceback.py:241: ResourceWarning: unclosed file <_io.BufferedReader name=6>\n")
        self.assertEqual(self.run_pair(block % "", block % warn)[0], 0)
        # A real finding beside the warning is still new.
        rc, out = self.run_pair(block % "", block % (warn + ".github/workflows/a.yml: too big\n"))
        self.assertNotEqual(rc, 0, out)
        self.assertIn("a.yml", out)

    def test_another_tests_stream_inside_a_fail_block_is_not_a_finding_81535(self):
        """cmux#81535 (2026-12-13, job 151025203742): test_ci_ios_fast_verdict.py passed beside a base-red
        test_ci_change_areas.py; its status chatter, glued to unittest progress dots, landed inside the FAIL block
        and read as two new findings. A finding starts at its path, and the block ends at the next file's report."""
        block = "FAIL: test_x (m.C)\nTraceback (most recent call last):\nAssertionError: boom\n%s"
        dots = ("..............................................cmux/ios-fast: post refused (OSError: spent)\n"
                ".................cmux/ios-fast: earlier statuses not read (OSError: down); building\n")
        self.assertEqual(self.run_pair(block % "", block % dots)[0], 0)
        after = ("21 of 261 tests failed\n==> tests/test_y.py ok in 30.8s\n"
                 "scripts/ci/y.py: a line another file printed\n")
        self.assertEqual(self.run_pair(block % "", block % after)[0], 0)
        # A real finding in the block, or a dot-directory path, is still new.
        rc, out = self.run_pair(block % "", block % (dots + ".github/workflows/a.yml: too big\n"))
        self.assertNotEqual(rc, 0, out)
        self.assertIn("a.yml", out)

    def test_pytest_ids_ignore_the_message(self):
        base = "FAILED tests/t.py::test_a - assert 1 == 2\n"
        self.assertEqual(self.run_pair(base, "FAILED tests/t.py::test_a - assert 3 == 4\n")[0], 0)
        self.assertNotEqual(self.run_pair(base, base + "FAILED tests/t.py::test_b - x\n")[0], 0)

    def test_moved_line_and_timing_are_not_new(self):
        base = "a/b.swift:10: forbidden call (took 1.2s)\n"
        head = "a/b.swift:42: forbidden call (took 3.4s)\n"
        self.assertEqual(self.run_pair(base, head)[0], 0)

    def test_a_subtest_line_moved_by_the_change_is_not_new(self):
        """cmux#76955: the change added two lines above a base red, so its subTest printed line=5847, not 5845."""
        name = "FAIL: test_x (m.C.test_x) (workflow='cmux-next.yml', line=%d)\n"
        self.assertEqual(self.run_pair(name % 5845, name % 5847)[0], 0)
        self.assertNotEqual(self.run_pair(name % 5845, name % 5845 + name % 5900)[0], 0)  # a second one still is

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

    def test_a_count_summary_line_whose_count_moved_is_not_new_76370(self):
        # tests/test_ci_self_hosted_guard.sh prints "FAIL: N runner guard check(s) failed:" and the check names.
        # cmux#76370 fixed one of the base's two reds and was refused on the summary line's count alone.
        base = ("FAIL: GitHub-hosted runner label: a.yml:91: runs-on: ubuntu-24.04\n"
                "FAIL: b.yml runs macOS jobs on pull requests but a new push does not cancel the previous run\n"
                "FAIL: 2 runner guard check(s) failed:\n  check_no_github_hosted_runners\n"
                "  check_pr_macos_workflows_cancel_superseded_runs\nFAILED tests/test_guard.sh (exit 1)\n")
        head = ("FAIL: GitHub-hosted runner label: a.yml:91: runs-on: ubuntu-24.04\n"
                "FAIL: 1 runner guard check(s) failed:\n  check_no_github_hosted_runners\n"
                "FAILED tests/test_guard.sh (exit 1)\n")
        rc, out = self.run_pair(base, head)
        self.assertEqual(rc, 0, out)
        # A failure the base lacks still fails, though the summary's count is masked.
        rc, out = self.run_pair(base, base.replace("FAIL: 2 ", "FAIL: 3 ") + "FAIL: c.yml hosts a runner\n")
        self.assertNotEqual(rc, 0, out)
        added = out.split("adds failures the base lacks", 1)[1]
        self.assertIn("c.yml hosts a runner", added)
        self.assertNotIn("runner guard check(s) failed", added)
        # So does a second summary line (a second guard file's), the multiset still counts it.
        rc, out = self.run_pair("FAIL: 2 checks failed:\n", "FAIL: 1 checks failed:\nFAIL: 1 checks failed:\n")
        self.assertNotEqual(rc, 0, out)

    def test_a_second_copy_of_a_line_is_new(self):
        self.assertNotEqual(self.run_pair("a: bad\n", "a: bad\na: bad\n")[0], 0)

    def test_structured_lines_are_the_identity(self):
        base = "noise 1\nred: src/a.swift: forbidden\n"
        self.assertEqual(self.run_pair(base, "noise 2\nred: src/a.swift: forbidden\n")[0], 0)
        self.assertNotEqual(self.run_pair(base, base + "red: src/b.swift: forbidden\n")[0], 0)

    def test_a_head_timeout_on_a_file_the_base_fails_is_the_bases_red_81253(self):
        base = "FAIL: test_a (m.C)\nFAILED: tests/test_a.py (exit 1)\n"
        for cut in (124, 137):
            with self.subTest(exit=cut):
                rc, out = self.run_pair(base, f"FAILED: tests/test_a.py (exit {cut})\n")
                self.assertEqual(rc, 0, out)

    def test_a_head_failure_on_a_file_the_base_timed_out_is_the_bases_red(self):
        rc, out = self.run_pair("FAILED: tests/test_a.py (exit 124)\n", "FAILED: tests/test_a.py (exit 1)\n")
        self.assertEqual(rc, 0, out)

    def test_a_head_timeout_the_base_took_as_long_on_is_the_bases_pace_81535(self):
        """cmux#81535 (job 151061814772, 2026-12-13): tests/test_cmux_next_route.py was cut at 134.4 s at the head and
        passed on the base in 145.0 s. The base needed more time than the head's bound gave it; no new red."""
        base = "==> tests/test_a.py ok in 145.0s\n==> tests/test_b.py FAILED (exit 1) in 3.0s\nFAILED: tests/test_b.py (exit 1)\n"
        head = ("==> tests/test_a.py FAILED (exit 124) in 134.4s\n==> tests/test_b.py FAILED (exit 1) in 3.1s\n"
                "FAILED: tests/test_a.py (exit 124)\nFAILED: tests/test_b.py (exit 1)\n")
        rc, out = self.run_pair(base, head)
        self.assertEqual(rc, 0, out)
        # A base that ran the file faster than the head's bound still leaves the cut the change's red.
        rc, out = self.run_pair(base.replace("145.0s", "20.0s"), head)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("test_a.py", out.split("adds failures the base lacks", 1)[-1])

    def test_a_timeout_still_fails_a_file_the_base_passes_or_a_new_id(self):
        rc, out = self.run_pair("FAILED: tests/test_a.py (exit 1)\n",
                                "FAILED: tests/test_a.py (exit 1)\nFAILED: tests/test_b.py (exit 124)\n")
        self.assertNotEqual(rc, 0, out)
        self.assertIn("FAILED tests/test_b.py (exit 124)", out)
        rc, out = self.run_pair("FAILED: tests/test_a.py (exit 124)\n",
                                "FAIL: test_new (m.C)\nFAILED: tests/test_a.py (exit 1)\n")
        self.assertNotEqual(rc, 0, out)
        self.assertIn("test_new", out.split("adds failures the base lacks", 1)[-1])
        # Two exits that are not a timeout stay distinct lines, as before.
        self.assertNotEqual(self.run_pair("FAILED: tests/test_a.py (exit 1)\n", "FAILED: tests/test_a.py (exit 2)\n")[0], 0)

    def test_the_base_runs_the_heads_cmux_infra_overlay_81253(self):
        overlay = {"scripts/ci/finding": "FAIL: test_overlay (m.C)\n", "tests/test_new_infra.py": "x\n"}
        rc, out = self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\n", {"GITHUB_ACTIONS": "true"}, overlay)
        self.assertEqual(rc, 0, out)
        self.assertIn("laid the head's cmux-infra overlay (2 file(s)", out)
        # Outside a GitHub job nothing is laid: a local edit is the change's own.
        rc, out = self.run_pair("FAIL: test_a (m.C)\n", "FAIL: test_a (m.C)\n", {"GITHUB_ACTIONS": ""}, overlay)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("test_overlay", out.split("adds failures the base lacks", 1)[-1])

    def test_shared_base_cache_reuses_one_worktree_across_runs(self):
        cache = Path(tempfile.mkdtemp(prefix="nro-cache."))
        self.addCleanup(shutil.rmtree, cache, True)
        overlay = {"scripts/ci/finding": "FAIL: test_overlay (m.C)\n"}
        env = {"GITHUB_ACTIONS": "true", "NEW_RED_ONLY_BASE_CACHE": str(cache)}
        d = Path(tempfile.mkdtemp(prefix="nro-shared."))
        self.addCleanup(shutil.rmtree, d, True)
        init_repo(d)
        (d / "out.txt").write_text("FAIL: test_a (m.C)\n")
        (d / "run.sh").write_text("#!/usr/bin/env bash\ncat out.txt; [ -f scripts/ci/finding ] && cat scripts/ci/finding; exit 1\n")
        git(d, "add", "-A")
        git(d, "commit", "-q", "-m", "base")
        git(d, "commit", "-q", "--allow-empty", "-m", "head")
        for rel, body in overlay.items():
            f = d / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(body)
        base_sha = subprocess.check_output(["git", "rev-parse", "HEAD^1"], cwd=d, text=True).strip()
        try:
            for step in ("step-one", "step-two"):
                p = subprocess.run(["bash", str(WRAPPER), step, "--", "bash", "run.sh"], cwd=d,
                                   capture_output=True, text=True, env={**WRAPPER_ENV, **env}, stdin=subprocess.DEVNULL)
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                self.assertIn("laid the head's cmux-infra overlay (1 file(s)", p.stdout + p.stderr)
            self.assertTrue((cache / f"{base_sha}.tree").is_dir())
            self.assertTrue((cache / f"{base_sha}.ready").is_file())
        finally:
            subprocess.run(["git", "-C", str(d), "worktree", "remove", "--force", str(cache / f"{base_sha}.tree")],
                           capture_output=True, check=False)

    def test_fixing_one_of_two_reds_passes(self):
        self.assertEqual(self.run_pair("FAIL: test_a (m.C)\nFAIL: test_b (m.C)\n", "FAIL: test_a (m.C)\n")[0], 0)

    def test_exit_only_opt_out_needs_no_new_line(self):
        rc, out = self.run_pair("a: bad\n", "a: bad\nb: bad\n", {"NEW_RED_ONLY_EXIT_ONLY": "output has random order"})
        self.assertEqual(rc, 0)
        self.assertIn("output has random order", out)

    def test_base_run_receives_head_output_path_and_head_run_clears_inherited_value(self):
        d = Path(tempfile.mkdtemp(prefix="nro-head-out."))
        self.addCleanup(shutil.rmtree, d, True)
        init_repo(d)
        head_marker = d / "head-saw-env.txt"
        base_marker = d / "seen-head-out.txt"
        script = (
            "#!/usr/bin/env bash\n"
            "if [[ -n \"${CMUX_NEW_RED_ONLY_HEAD_OUT:-}\" ]]; then\n"
            f"  cat \"$CMUX_NEW_RED_ONLY_HEAD_OUT\" > {shlex.quote(str(base_marker))}\n"
            # The base re-runs the head's failing file (run_python_test_lane.py) and prints the same per-file
            # result line; since cmux#78334 the wrapper compares that line too, so the base prints it as a real
            # base run does. The red is the base's: the wrapper must pass.
            "  echo 'FAIL: test_a (m.C)'\n"
            "  echo 'FAILED: tests/test_a.py (exit 1)'\n"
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
            env={**WRAPPER_ENV, "CMUX_NEW_RED_ONLY_HEAD_OUT": "/stale/outer/head.out"}, stdin=subprocess.DEVNULL
        )
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertTrue(head_marker.is_file(), "head pass must unset inherited CMUX_NEW_RED_ONLY_HEAD_OUT")
        self.assertTrue(base_marker.is_file(), "expected CMUX_NEW_RED_ONLY_HEAD_OUT to be passed to the base run")
        self.assertIn("FAILED: tests/test_a.py (exit 1)", base_marker.read_text())


class PythonComparisonRetry(unittest.TestCase):
    def run_retry(self, *, added_failure=False, incomplete=False, moved_head=False, changed_args=False,
                  changed_paths=False, resume=None):
        with tempfile.TemporaryDirectory(prefix="nro-retry.") as temp:
            root = Path(temp)
            repo = root / "repo"
            repo.mkdir()
            tools = root / "tools"
            tools.mkdir()
            (root / "kill-base").touch()
            init_repo(repo)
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
            env = {**WRAPPER_ENV, "CI_TOOLS": str(tools), "RUNNER_TEMP": str(root), "FIXTURE": str(root),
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
            # Resume is on by default: the retry sets nothing unless the test passes the kill switch.
            retry_env = dict(env) if resume is None else {**env, "CMUX_NEW_RED_ONLY_RESUME": resume}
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

    def test_resume_kill_switch_reruns_the_head(self):
        result, calls = self.run_retry(resume="0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["head", "base", "head", "base"])
        self.assertNotIn("Resuming", result.stdout)

    def test_retry_rechecks_an_incomplete_or_stale_head(self):
        for kwargs in ({"incomplete": True}, {"moved_head": True}, {"changed_args": True}, {"changed_paths": True}):
            with self.subTest(**kwargs):
                result, calls = self.run_retry(**kwargs)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["head", "base", "head", "base"])


class HeadRecheckAloneTest(unittest.TestCase):
    """A failure the base lacks reruns once alone at the head: contention in the head run is not the change's red
    (cmux#81157, land-gates job dfda6729: test_ci_signing_owned_mac.py hit a 30 s in-test timeout beside others)."""

    def run_wrapper(self, alone: str, extra_env=None, *, step="python-tests-reading-changes"):
        with tempfile.TemporaryDirectory(prefix="nro-recheck.") as temp:
            root = Path(temp)
            repo = root / "repo"
            repo.mkdir()
            init_repo(repo)
            (repo / "check.sh").write_text(
                'if [[ -n "${CMUX_NEW_RED_ONLY_RECHECK_PATHS:-}" ]]; then\n'
                '  echo recheck >> "$FIXTURE/calls"\n'
                '  if [[ "$ALONE" == pass ]]; then echo "==> tests/a.py ok in 2.0s"; exit 0; fi\n'
                '  echo "==> tests/a.py FAILED (exit 1) in 2.0s"; echo "ERROR: boom (x.Case)"\n'
                '  echo "==> 1 tests in 2.0s (jobs=1, serial=0); 1 failed"; echo "FAILED: tests/a.py (exit 1)"; exit 1\n'
                'fi\n'
                'if [[ -n "${CMUX_GUARDS_HEAD_SHA:-}" ]]; then echo base >> "$FIXTURE/calls"; else echo head >> "$FIXTURE/calls"; fi\n'
                'echo "==> tests/s.py FAILED (exit 1) in 1.0s"; echo "FAIL: shared (x.Case)"\n'
                'if [[ -z "${CMUX_GUARDS_HEAD_SHA:-}" ]]; then\n'
                '  echo "==> tests/a.py FAILED (exit 1) in 9.0s"; echo "ERROR: boom (x.Case)"\n'
                '  echo "==> 2 tests in 9.0s (jobs=2, serial=0); 2 failed"\n'
                '  echo "FAILED: tests/s.py (exit 1)"; echo "FAILED: tests/a.py (exit 1)"\n'
                'else\n'
                '  echo "==> 1 tests in 1.0s (jobs=1, serial=0); 1 failed"; echo "FAILED: tests/s.py (exit 1)"\n'
                'fi\n'
                'exit 1\n')
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "base")
            git(repo, "commit", "-q", "--allow-empty", "-m", "head")
            env = {**WRAPPER_ENV, "RUNNER_TEMP": str(root), "FIXTURE": str(root), "ALONE": alone, **(extra_env or {})}
            result = subprocess.run(["bash", str(WRAPPER), step, "--", "bash", "check.sh"],
                                    cwd=repo, env=env, capture_output=True, text=True, timeout=30)
            calls = (root / "calls").read_text().split() if (root / "calls").exists() else []
        return result, calls

    def test_a_failure_that_passes_alone_at_the_head_is_not_new(self):
        for step in ("python-tests-reading-changes", "python-tests-reading-changes-1"):
            with self.subTest(step=step):
                result, calls = self.run_wrapper("pass", step=step)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["head", "base", "recheck"])
                self.assertIn("passed when the files ran alone at the head", result.stdout)

    def test_a_failure_that_repeats_alone_stays_the_changes_red(self):
        result, calls = self.run_wrapper("fail")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(calls, ["head", "base", "recheck"])
        self.assertIn("adds failures the base lacks", result.stdout)
        self.assertIn("FAILED tests/a.py", result.stdout)

    def test_the_recheck_opt_out_keeps_the_first_verdict(self):
        result, calls = self.run_wrapper("pass", {"NEW_RED_ONLY_RECHECK": "0"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(calls, ["head", "base"])


class BaseRerunBoundTest(unittest.TestCase):
    """CI_STEP_DEADLINE bounds the base re-run: past it the step has no verdict (exit 75), not a red past its timeout
    (cmux#78558, run 48386417719: python-tests-reading-changes's base re-run of ~40 shared reds ran past 900 s)."""

    def repo(self, base_script: str, head_script: str) -> Path:
        d = Path(tempfile.mkdtemp(prefix="nro-bound."))
        self.addCleanup(shutil.rmtree, d, True)
        init_repo(d)
        for text in (base_script, head_script):
            (d / "check.sh").write_text(text)
            git(d, "add", "-A")
            git(d, "commit", "-q", "--allow-empty", "-m", "c")
        return d

    def run_wrapper(self, d: Path, left_s: int, extra_env=None, *, step="chk"):
        import time
        # short knob: left_s is the seconds left the test hands the wrapper to test its own margin check; the wrapper bounds a stub (check.sh), no real call.
        env = {**WRAPPER_ENV, "CI_STEP_DEADLINE": str(int(time.time()) + left_s), "NEW_RED_ONLY_MARGIN_S": "0", **(extra_env or {})}
        return subprocess.run(["bash", str(WRAPPER), step, "--", "bash", "check.sh"], cwd=d, capture_output=True,
                              text=True, env=env, timeout=60)

    HEAD = "#!/usr/bin/env bash\necho '==> tests/test_a.py FAILED (exit 1) in 1.0s'\necho 'FAIL: test_a (m.C)'\nexit 1\n"

    def test_a_base_rerun_past_the_step_time_has_no_verdict(self):
        d = self.repo("#!/usr/bin/env bash\nsleep 30\nexit 1\n", self.HEAD)
        p = self.run_wrapper(d, 12)
        out = p.stdout + p.stderr
        self.assertEqual(p.returncode, 75, out)
        self.assertIn("base unknown (not blocking)", out)
        self.assertIn("ci-step: no verdict: chk: base unknown", out)

    def test_a_file_the_cut_base_run_passed_is_still_the_changes_red(self):
        # The preceding test retains a real deadline canary. Here exercise both
        # watchdog terminal statuses with partial output, without another wait.
        for status in (124, 137):
            with self.subTest(status=status):
                base = f"#!/usr/bin/env bash\necho '==> tests/test_a.py ok in 0.1s'\nexit {status}\n"
                d = self.repo(base, self.HEAD)
                p = self.run_wrapper(d, 120)
                out = p.stdout + p.stderr
                self.assertEqual(p.returncode, 1, out)
                self.assertIn("this change turns these red", out)
                self.assertIn("tests/test_a.py", out)
                self.assertNotIn("ci-step: no verdict", out)

    def test_a_completed_base_run_that_skipped_a_head_failure_has_no_verdict(self):
        for status in (0, 1):
            with self.subTest(status=status):
                base = f"echo 'not run (past the budget): tests/test_a.py'\nexit {status}\n"
                d = self.repo(base, self.HEAD)
                p = self.run_wrapper(d, 120, step="python-tests-reading-changes-1")
                self.assertEqual(p.returncode, 75, p.stdout + p.stderr)
                self.assertIn("base unknown", p.stdout)

    def test_a_base_run_that_crashed_before_its_runner_reported_has_no_verdict_81951(self):
        # cmux#81951 (2026-12-14, cmuxterm-hq run 49228227946): the base replay crashed (`git diff HEAD^1...HEAD`
        # exit 128), its traceback was its whole output, and the head's failure, which the base shares, read as new.
        base = ("echo 'Traceback (most recent call last):'\n"
                "echo \"subprocess.CalledProcessError: Command '['git', 'diff', 'HEAD^1...HEAD']' returned non-zero exit status 128.\"\n"
                "exit 1\n")
        p = self.run_wrapper(self.repo(base, self.HEAD), 120, step="python-tests-reading-changes-1")
        out = p.stdout + p.stderr
        self.assertEqual(p.returncode, 75, out)
        self.assertIn("before its test runner reported", out)
        self.assertNotIn("adds failures the base lacks", out)

    def test_a_budget_skip_keeps_another_file_the_base_passed_red(self):
        base = (
            "echo '==> tests/test_a.py ok in 0.1s'\n"
            "echo 'not run (past the budget): tests/test_b.py'\n"
            "exit 0\n"
        )
        head = (
            "echo '==> tests/test_b.py FAILED (exit 1) in 1.0s'\n"
            + self.HEAD
        )
        p = self.run_wrapper(self.repo(base, head), 120, step="python-tests-reading-changes-1")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("this change turns these red", p.stdout)
        self.assertIn("  tests/test_a.py\n", p.stdout)
        self.assertNotIn("ci-step: no verdict", p.stdout)

    def test_base_worktree_add_sets_parallel_checkout_workers_and_preserves_git_config(self):
        d = self.repo("#!/usr/bin/env bash\necho 'FAIL: test_a (m.C)'\nexit 1\n",
                      "#!/usr/bin/env bash\necho 'FAIL: test_a (m.C)'\nexit 1\n")
        with tempfile.TemporaryDirectory(prefix="nro-workers.") as temp:
            tools = Path(temp)
            log = tools / "git-env.txt"
            real_git = shutil.which("git")
            self.assertIsNotNone(real_git)
            spy = tools / "git"
            spy.write_text(
                "#!/usr/bin/env bash\n"
                "if [[ \"$1\" == worktree && \"$2\" == add ]]; then\n"
                "  printf 'args=%s %s\ncount=%s\nk0=%s\nv0=%s\nk1=%s\nv1=%s\nk2=%s\nv2=%s\nk3=%s\nv3=%s\nk4=%s\nv4=%s\n' "
                "\"$1\" \"$2\" \"${GIT_CONFIG_COUNT:-}\" \"${GIT_CONFIG_KEY_0:-}\" \"${GIT_CONFIG_VALUE_0:-}\" "
                "\"${GIT_CONFIG_KEY_1:-}\" \"${GIT_CONFIG_VALUE_1:-}\" "
                "\"${GIT_CONFIG_KEY_2:-}\" \"${GIT_CONFIG_VALUE_2:-}\" "
                "\"${GIT_CONFIG_KEY_3:-}\" \"${GIT_CONFIG_VALUE_3:-}\" "
                "\"${GIT_CONFIG_KEY_4:-}\" \"${GIT_CONFIG_VALUE_4:-}\" > \"$WORKTREE_ENV_LOG\"\n"
                "fi\n"
                "exec \"$REAL_GIT\" \"$@\"\n",
                encoding="utf-8",
            )
            spy.chmod(0o755)
            p = self.run_wrapper(
                d,
                120,
                {
                    "PATH": str(tools) + os.pathsep + ENV["PATH"],
                    "WORKTREE_ENV_LOG": str(log),
                    "REAL_GIT": real_git,
                    "GIT_CONFIG_COUNT": "1",
                    "GIT_CONFIG_KEY_0": "gc.auto",
                    "GIT_CONFIG_VALUE_0": "0",
                    "CMUX_NEW_RED_ONLY_BASE_CACHE": "0",
                },
            )
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            recorded = log.read_text(encoding="utf-8")
            self.assertIn("args=worktree add\n", recorded)
            self.assertIn("count=5\n", recorded)
            self.assertIn("k0=gc.auto\n", recorded)
            self.assertIn("v0=0\n", recorded)
            self.assertIn("k1=checkout.workers\n", recorded)
            self.assertIn("v1=0\n", recorded)
            self.assertIn("k2=gc.auto\n", recorded)
            self.assertIn("v2=0\n", recorded)
            self.assertIn("k3=maintenance.auto\n", recorded)
            self.assertIn("v3=false\n", recorded)
            self.assertIn("k4=core.fsync\n", recorded)
            self.assertIn("v4=none\n", recorded)

    def test_no_time_left_skips_the_base_rerun(self):
        d = self.repo("#!/usr/bin/env bash\necho ran > ran-on-base\nexit 1\n", self.HEAD)
        with tempfile.TemporaryDirectory(prefix="nro-git-spy.") as temp:
            tools = Path(temp)
            log = tools / "worktree-add"
            real_git = shutil.which("git")
            self.assertIsNotNone(real_git)
            spy = tools / "git"
            spy.write_text('#!/usr/bin/env bash\n'
                           'if [[ "$1" == worktree && "$2" == add ]]; then touch "$WORKTREE_LOG"; fi\n'
                           'exec "$REAL_GIT" "$@"\n')
            spy.chmod(0o755)
            p = self.run_wrapper(d, 0, {"PATH": str(tools) + os.pathsep + ENV["PATH"],
                                        "WORKTREE_LOG": str(log), "REAL_GIT": real_git})
            self.assertEqual(p.returncode, 75, p.stdout + p.stderr)
            self.assertIn("had no time left", p.stdout)
            self.assertFalse(log.exists(), "an exhausted replay budget must avoid even creating the worktree")

    def test_a_base_rerun_inside_the_time_judges_as_before(self):
        d = self.repo(self.HEAD, self.HEAD)
        p = self.run_wrapper(d, 120)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("red on the base too", p.stdout)

    def test_the_step_table_reads_no_verdict_as_a_skipped_step(self):
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import ci_steps  # noqa: PLC0415
        # The real timeout is covered above; this tests how the step runner
        # interprets the wrapper's timeout verdict and required marker.
        d = self.repo("#!/usr/bin/env bash\nexit 124\n", self.HEAD)
        # The margin leaves the wrapper time to say "no verdict" before the step's own kill at 30 s.
        step = ci_steps.Step(name="chk", job="linux", timeout=30,
                             run=f"cd {shlex.quote(str(d))} && NEW_RED_ONLY_MARGIN_S=12 bash {shlex.quote(str(WRAPPER))} "
                                 "chk -- bash check.sh")
        result = ci_steps.run_step(step, {**WRAPPER_ENV})
        self.assertTrue(result.skipped, result.output)
        self.assertTrue(result.ok)
        self.assertLess(result.seconds, 30, "the base re-run ended inside the step's time")
        # 75 without the marker line is a red, not a skipped step.
        plain = ci_steps.run_step(ci_steps.Step(name="x", job="linux", run="exit 75", timeout=10), {**WRAPPER_ENV})
        self.assertFalse(plain.ok)


class ExcusedMarkerTest(unittest.TestCase):
    def run_case(self, base_out, head_out, *, check_script=None):
        d = Path(tempfile.mkdtemp(prefix="nro-excused."))
        self.addCleanup(shutil.rmtree, d, True)
        init_repo(d)
        script = check_script or (
            '#!/usr/bin/env bash\n'
            'f="$(dirname "$0")/out"\n'
            '[ -s "$f" ] || exit 0\n'
            'cat "$f"\n'
            'exit 1\n'
        )
        (d / "check.sh").write_text(script)
        for text in (base_out, head_out):
            (d / "out").write_text(text)
            git(d, "add", "-A")
            git(d, "commit", "-q", "--allow-empty", "-m", "c")
        excused_file = d / "excused.txt"
        p = subprocess.run(
            ["bash", str(WRAPPER), "chk", "--", "bash", "check.sh"],
            cwd=d, capture_output=True, text=True,
            env={**WRAPPER_ENV, "CI_NEW_RED_ONLY_EXCUSED_FILE": str(excused_file)},
            stdin=subprocess.DEVNULL,
        )
        return p.returncode, p.stdout + p.stderr, excused_file

    def test_clean_head_pass_does_not_write_excused_file(self):
        rc, out, excused = self.run_case("red: a: base-only\n", "")
        self.assertEqual(rc, 0, out)
        self.assertFalse(excused.exists(), "clean head pass must not touch CI_NEW_RED_ONLY_EXCUSED_FILE")

    def test_base_excused_pass_writes_step_name_to_excused_file(self):
        rc, out, excused = self.run_case("red: a: pre-existing\n", "red: a: pre-existing\n")
        self.assertEqual(rc, 0, out)
        self.assertTrue(excused.is_file(), out)
        self.assertEqual(excused.read_text().splitlines(), ["chk"])

    def test_new_red_failure_does_not_write_excused_file(self):
        rc, out, excused = self.run_case("", "red: a: own-red\n")
        self.assertNotEqual(rc, 0, out)
        self.assertFalse(excused.exists(), "a failing step must not be marked excused")

    def test_wrapped_command_does_not_inherit_excused_file(self):
        check = (
            '#!/usr/bin/env bash\n'
            'if [ -n "${CI_NEW_RED_ONLY_EXCUSED_FILE:-}" ]; then\n'
            '  echo "LEAKED=$CI_NEW_RED_ONLY_EXCUSED_FILE"\n'
            '  exit 1\n'
            'fi\n'
            'exit 0\n'
        )
        rc, out, excused = self.run_case("", "", check_script=check)
        self.assertEqual(rc, 0, out)
        self.assertNotIn("LEAKED=", out)
        self.assertFalse(excused.exists())

    def test_nul_bytes_in_base_or_head_log_still_compare_failed_lines(self):
        # GNU grep without -a treats any log containing a NUL byte as binary and drops every FAILED line.
        base_out = "setup chatter \x00 binary\nFAILED: tests/test_shared.py (exit 1)\n"
        head_out = "FAILED: tests/test_shared.py (exit 1)\n"
        rc, out, excused = self.run_case(base_out, head_out)
        self.assertEqual(rc, 0, out)
        self.assertTrue(excused.is_file(), out)
        # A genuine new failure on head is still caught even when both logs carry NUL bytes.
        head_extra = "chatter \x00\nFAILED: tests/test_shared.py (exit 1)\nFAILED: tests/test_new_own.py (exit 1)\n"
        rc2, out2, excused2 = self.run_case(base_out, head_extra)
        self.assertNotEqual(rc2, 0, out2)
        self.assertFalse(excused2.exists())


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
        users = [step for step in ci_steps.load().steps.values() if "new_red_only.sh" in step.run]
        self.assertGreaterEqual(len(users), 14)
        for step in users:
            self.assertTrue(
                any(fnmatch.fnmatchcase("scripts/ci/new_red_only.sh", glob) for glob in step.inputs), step.name,
            )

    def test_a_land_gate_that_runs_one_test_file_compares_with_the_base(self):
        # The land gates check runs at every landing head. A lone test file run bare there goes red on a red the base
        # already has: next-acpmux-test-shards failed every acpmux pull request on five ungated modules none of them
        # added. Through new_red_only.sh it fails only on a line the base lacks.
        exempt = {
            "ci-step-table-land": "the step table itself: a base red there is the pipeline's own break, fixed first",
            # These stay strict: from 2026-12-20 to 12-25 none of them stopped a pull request. The counts are their runs
            # in the base tier over those days. One that starts to stop changes for a base red moves to new_red_only.sh.
            "bundled-helper-rpath-guard": "a host library path left in a shipped helper once stopped nightly signing, so "
                                          "a red on the base is fixed first; 267 base runs, none red",
            "cas-replay-tests": "it builds cmux-cas, and its 300 s have no room for a second build on the base; 5 of "
                                "277 base runs were red, 4 on that limit and one on a disk-usage test",
            "ci-source-guards-unit": "two guards on small repositories the tests write, not on this tree; 222 base "
                                     "runs, none red",
            "cloud-ops-readers-unit": "one script's readers on files the test writes; the comparison with the real "
                                      "platform is another job; 273 base runs, none red",
            "cmux-next-notices-unit": "the third-party notices that ship with a release: a wrong one is fixed before it "
                                      "ships; 274 base runs, none red",
            "cmux-next-tab-switch-unit": "the tab-switch gate on reports the tests write, with no app and no display; "
                                         "266 base runs, none red",
            "ext-prompt-unit": "the extension prompts against the checker people run on them; prompt and checker change "
                               "together; 266 base runs, none red",
            "ios-app-store-rules": "each finding is a reason for App Store rejection, so the base may not keep one "
                                   "either; 3 of 280 base runs were red, all on the 180 s limit",
            "shell-integration": "one test of the first prompt after an agent ends, in zsh, bash and fish; 355 base "
                                 "runs, none red",
            "swift-build-diagnostics-unit": "the readers of Swift build output, on output the tests write; 221 base "
                                            "runs, none red",
            "zsh-head-watch": "a macOS test of the zsh HEAD watcher; the base tier is Linux and never runs it, so no "
                              "base red of it is on record",
            "zsh-shell-integration-unit": "two regressions of the shipped zsh files; 222 base runs, none red",
        }
        # Each line counts, not only a run that is one line: shell-guards-reading-changes ran its map drift test bare
        # as its first line, and a drift the base had (fixed forward by #76265) failed cmux#75457's land gates.
        # `|| status=1` too: workflow-runner-guards ran three files that way, bare, and a base red in them failed the
        # land gates of every workflow change (cmux#81354, cmux#81601, 12-12).
        lone = re.compile(r"\s*python3( -I)? tests/test_\w+\.py\s*(\|\|\s*status=1\s*)?")
        bare = [k for k, v in all_steps().items()
                if v.get("land_gate") and k not in exempt and any(lone.fullmatch(line) for line in v["run"].splitlines())]
        self.assertEqual(bare, [], "run these land gates through scripts/ci/new_red_only.sh NAME -- CMD")


def all_steps() -> dict:
    """ci/steps.toml with each ci/steps.d/NAME.toml beside it (ci_steps.ENTRIES)."""
    steps = dict(tomllib.loads((ROOT / "ci/steps.toml").read_text())["step"])
    for p in sorted((ROOT / "ci/steps.d").glob("*.toml")):
        steps.update(tomllib.loads(p.read_text()).get("step", {}))
    return steps


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_NEW_RED_ONLY_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    # Pre-warm the shared template .git directory before fork so all workers copy it without running git init.
    _template_git_dir()
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
