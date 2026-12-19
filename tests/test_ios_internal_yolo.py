#!/usr/bin/env python3
"""iPhone YOLO builds: scripts/ci/ios_internal_yolo.py stacks PRs onto feat-cmux-next for cmux INTERNAL."""
from __future__ import annotations

import datetime as dt
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
yolo = _script_module.load(ROOT / "scripts/ci/ios_internal_yolo.py", "ios_internal_yolo")
notes = _script_module.load(ROOT / "scripts/ci/ios_internal_notes.py", "ios_internal_notes")

UTC = dt.timezone.utc
NOW = dt.datetime(2026, 11, 23, 10, 30, tzinfo=UTC)


def pr(number, **kw):
    return yolo.PullRequest(number=number, title=f"PR {number}", sha=kw.pop("sha", "0" * 40), **kw)


class ChooseTests(unittest.TestCase):
    def test_parses_a_typed_list(self):
        self.assertEqual(yolo.parse_numbers("#12, 34 56 12"), [12, 34, 56])
        with self.assertRaises(ValueError):
            yolo.parse_numbers("12 main")

    def test_stacks_open_same_repo_prs_in_number_order(self):
        take, refused = yolo.choose([pr(9), pr(3), pr(5, cross_repo=True), pr(7, state="MERGED")])
        self.assertEqual([p.number for p in take], [3, 9])
        self.assertEqual({p.number: why for p, why in refused},
                         {5: "is from a fork; a YOLO build signs only this repository's branches", 7: "is merged"})

    def test_caps_the_stack(self):
        take, refused = yolo.choose([pr(n) for n in range(1, yolo.MAX_PRS + 3)])
        self.assertEqual(len(take), yolo.MAX_PRS)
        self.assertEqual([p.number for p, _ in refused], [yolo.MAX_PRS + 1, yolo.MAX_PRS + 2])


class BranchTests(unittest.TestCase):
    def test_branch_is_a_utc_stamp_the_nightly_plan_reads(self):
        name = yolo.branch_name(NOW)
        self.assertEqual(name, "ios-yolo/20261123T103000Z")
        builder = importlib.util.spec_from_file_location("ib", ROOT / "scripts/ci/ios_internal_builder.py")
        self.assertTrue(name.startswith(Path(builder.origin).read_text().split('YOLO_PREFIX = "')[1].split('"')[0]))

    def test_prunes_only_its_own_old_branches(self):
        self.assertTrue(yolo.expired("refs/heads/ios-yolo/20261101T000000Z", NOW))
        self.assertFalse(yolo.expired("refs/heads/ios-yolo/20261120T000000Z", NOW))
        self.assertFalse(yolo.expired("refs/heads/ios-yolo/keep-me", NOW))
        self.assertFalse(yolo.expired("refs/heads/feat-cmux-next", NOW))


class StackTests(unittest.TestCase):
    """A real clone: two PRs stack, a conflicting one is left out, and the note names what went in."""

    def git(self, *args, cwd=None):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd or self.repo,
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, files, message):
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "feat-cmux-next")
        self.base = self.commit({"cmux-next-ios/a.swift": "a\n", "cmux-next-ios/b.swift": "b\n"}, "base")
        self.git("checkout", "-q", "-b", "one", self.base)
        self.one = self.commit({"cmux-next-ios/a.swift": "a1\n"}, "one")
        self.git("checkout", "-q", "-b", "two", self.base)
        self.two = self.commit({"cmux-next-ios/b.swift": "b2\n"}, "two")
        self.git("checkout", "-q", "-b", "three", self.base)
        self.three = self.commit({"cmux-next-ios/a.swift": "a3\n"}, "three")
        self.git("checkout", "-q", "feat-cmux-next")
        self.cwd = os.getcwd()
        os.chdir(self.repo)
        os.environ["GIT_AUTHOR_NAME"] = os.environ["GIT_COMMITTER_NAME"] = "t"
        os.environ["GIT_AUTHOR_EMAIL"] = os.environ["GIT_COMMITTER_EMAIL"] = "t@t"

    def tearDown(self):
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def test_stacks_in_order_and_leaves_out_a_conflict(self):
        stack = yolo.build_stack(self.base, [pr(1, sha=self.one), pr(2, sha=self.two), pr(3, sha=self.three)])
        self.assertEqual([p.number for p in stack.included], [1, 2])
        self.assertEqual([p.number for p, _ in stack.dropped], [3])
        self.assertIn("cmux-next-ios/a.swift", stack.dropped[0][1])
        self.assertEqual(self.git("show", f"{stack.head}:cmux-next-ios/a.swift"), "a1")
        self.assertEqual(self.git("show", f"{stack.head}:cmux-next-ios/b.swift"), "b2")
        self.assertEqual(self.git("status", "--porcelain"), "")
        subjects = self.git("log", "--first-parent", "--merges", "--reverse", "--format=%s",
                            f"{self.base}..{stack.head}").splitlines()
        # The INTERNAL builder's note reads these subjects for its first line.
        self.assertEqual(notes.yolo_prs(subjects), [1, 2])

    def test_summary_names_the_stack_and_what_was_left_out(self):
        stack = yolo.build_stack(self.base, [pr(1, sha=self.one), pr(3, sha=self.three), pr(2, sha=self.two)])
        text = yolo.summary(stack, "ios-yolo/x", True, [(pr(5), "is from a fork")])
        self.assertIn(f"`feat-cmux-next` {self.base[:12]} + #1 #2", text)
        self.assertIn("- left out #3: conflicts", text)
        self.assertIn("- left out #5: is from a fork", text)
        self.assertIn("Dispatched to cmux INTERNAL", text)


    def test_nothing_stacked_is_a_warning_not_a_red_on_feat_cmux_next(self):
        # Run 46581173792 (2026-12-01): the only PR conflicted, the job exited 1, and since push runs skip the yolo
        # job no later run cleared that red on feat-cmux-next. The left-out PR is told; the run stays green.
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", self.base)
        self.git("update-ref", "refs/ios-yolo/pr/3", self.three)
        conflicting = self.commit({"cmux-next-ios/a.swift": "base moved\n"}, "base moves a.swift")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", conflicting)
        real_git, told, dispatched = yolo.git, [], []

        def git(*args, **kw):
            return real_git("--version") if args[:1] == ("fetch",) else real_git(*args, **kw)
        with unittest.mock.patch.object(yolo, "git", git), \
                unittest.mock.patch.object(yolo, "read_prs", lambda _n: [pr(3, sha=self.three)]), \
                unittest.mock.patch.object(yolo, "dispatch_builder", lambda *a: dispatched.append(a)), \
                unittest.mock.patch.object(yolo, "push_branch", lambda *a: dispatched.append(a)), \
                unittest.mock.patch.object(yolo, "tell_dropped", lambda d, _u: told.extend(p.number for p, _ in d)), \
                unittest.mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}):
            self.assertEqual(yolo.cmd_run("3", dry_run=False), 0)
        self.assertEqual(dispatched, [])
        self.assertEqual(told, [3])


class DispatchTests(unittest.TestCase):
    """Run 46103940180 (2026-11-28): the stack was pushed, then one rate-limited `gh workflow run` failed the job."""

    RATE_LIMITED = (1, "", "HTTP 403: API rate limit exceeded for installation. (HTTP 403)")

    def gh(self, *answers, reset_in=120):
        calls, script, clock = [], list(answers), {"t": 1_000_000.0}

        def run(argv, **_kw):
            calls.append(argv)
            if argv[:3] == ["gh", "api", "rate_limit"]:
                body = {"resources": {"core": {"remaining": 0, "reset": clock["t"] + reset_in}}}
                return subprocess.CompletedProcess(argv, 0, __import__("json").dumps(body), "")
            code, out, err = script.pop(0) if script else (0, "", "")
            return subprocess.CompletedProcess(argv, code, out, err)

        def sleep(s):
            clock["t"] += s
        return run, sleep, (lambda: clock["t"]), calls

    def test_a_spent_limit_waits_and_dispatches_instead_of_failing(self):
        run, sleep, clock, calls = self.gh(self.RATE_LIMITED, self.RATE_LIMITED)
        with unittest.mock.patch.dict(os.environ, {"GH_FALLBACK_TOKEN": ""}):
            yolo.dispatch_builder("a" * 40, "b" * 40, runner=run, sleep=sleep, clock=clock)
        posts = [c for c in calls if "POST" in c]
        self.assertEqual(len(posts), 3)
        self.assertIn("repos/manaflow-ai/cmux/actions/workflows/ios-internal-nightly.yml/dispatches", posts[-1])
        self.assertIn("ref=rc/cnx-ios-builder", posts[-1])
        self.assertIn(f"inputs[sha]={'a' * 40}", posts[-1])

    def test_a_dispatch_that_never_gets_through_stays_red(self):
        run, sleep, clock, _ = self.gh(*[self.RATE_LIMITED] * 10_000)
        with unittest.mock.patch.dict(os.environ, {"GH_FALLBACK_TOKEN": ""}):
            with self.assertRaises(RuntimeError):
                yolo.dispatch_builder("a" * 40, "", runner=run, sleep=sleep, clock=clock)

    def test_the_yolo_job_passes_a_fallback_token_and_outlasts_the_wait(self):
        text = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        job = text[text.index("\n  yolo:\n"):]
        self.assertIn("GH_FALLBACK_TOKEN: ${{ steps.app-token.outputs.token }}", job)
        minutes = int(__import__("re").search(r"timeout-minutes: (\d+)", job).group(1))
        self.assertGreater(minutes, 20)


class WorkflowTests(unittest.TestCase):
    def test_the_yolo_job_can_read_the_release_app_secrets(self):
        import yaml
        wf = yaml.safe_load((ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text())
        job = wf["jobs"]["yolo"]
        mints = [s for s in job["steps"] if "CMUX_FFI_RELEASE_APP_ID" in str(s.get("with", {}))]
        self.assertTrue(mints, "the yolo job mints the release App token")
        env = job.get("environment")
        name = env.get("name") if isinstance(env, dict) else env
        # The secrets are scoped to ffi-release; outside it the mint gets an empty app id (run 46085910676).
        self.assertEqual(name, "ffi-release")


if __name__ == "__main__":
    unittest.main()
