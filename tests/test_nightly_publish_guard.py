#!/usr/bin/env python3
"""The NEXT nightly publishes no tree with red webview checks, and none holding a known-bad commit without its fix.

2026-11-02: #32056 (fca2e5f4) landed a temporal-dead-zone read in SessionInfo.tsx (TS2448 in webviews'
`bun run check`), every agent pane showed "could not be drawn", and the nightly published 50298238a with it
before the fix #32160 (c8b7f59e) landed. Two runs already building that tree could not be stopped: the
legacy-identity requirement is a dispatch-time variable.

- check-nightly-webviews runs the gating webview checks on the exact build commit beside the app build, and
  publish-nightly's Final publication gate refuses a build without them green (scripts/ci/nightly_publish_guard.py
  webview-verdict) when NIGHTLY_COMPONENT_GATES is block; otherwise it publishes with a "Nightly stale part" warning.
- .github/nightly-known-bad.json, read live from feat-cmux-next, holds a build whose commit contains a listed bad
  commit without its fix, in publish-nightly, before anything is uploaded.
  Held is not failed; an unreadable list publishes with a warning.
"""
from __future__ import annotations

import functools
import json
import os
import subprocess
import sys
import tempfile
import unittest
import multiprocessing
import threading
import time
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import nightly_publish_guard as guard  # noqa: E402
from nightly_workflow_text import nightly_text  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

GUARD = ROOT / "scripts/ci/nightly_publish_guard.py"
LIST = ROOT / ".github/nightly-known-bad.json"
BAD, FIX, BUILD = "b" * 40, "f" * 40, "c" * 40


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _clone_yaml(value):
    t = type(value)
    if t is dict:
        return {k: _clone_yaml(v) for k, v in value.items()}
    if t is list:
        return [_clone_yaml(v) for v in value]
    return value


@functools.lru_cache(maxsize=4)
def _parse_yaml_text(text: str):
    return yaml.load(text, Loader=_YAML_LOADER)


def jobs() -> dict:
    return _clone_yaml(_parse_yaml_text(nightly_text())["jobs"])


def step_index(job: dict, name: str) -> int:
    return next(i for i, s in enumerate(job["steps"]) if s.get("name") == name)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()


class DecideTests(unittest.TestCase):
    pairs = [{"bad": BAD, "fix": FIX, "note": "#32056"}]

    def decide(self, history: dict):
        return guard.decide(self.pairs, lambda commit: history.get(commit), BUILD)

    def test_bad_without_its_fix_is_held(self):
        skip, reason, warnings = self.decide({BAD: True, FIX: False})
        self.assertTrue(skip)
        self.assertIn("known-bad bbbbbbbbbbbb without its fix ffffffffffff (#32056)", reason)
        self.assertEqual(warnings, [])

    def test_bad_with_its_fix_publishes(self):
        self.assertFalse(self.decide({BAD: True, FIX: True})[0])

    def test_neither_publishes(self):
        self.assertFalse(self.decide({BAD: False, FIX: False})[0])

    def test_unknown_ancestry_publishes_with_a_warning(self):
        for history in ({BAD: None}, {BAD: True, FIX: None}):
            with self.subTest(history=history):
                skip, _, warnings = self.decide(history)
                self.assertFalse(skip)
                self.assertEqual(len(warnings), 1)

    def test_the_list_needs_full_shas(self):
        with self.assertRaises(ValueError):
            guard.parse_pairs('{"pairs": [{"bad": "fca2e5f4", "fix": "c8b7f59e"}]}')
        with self.assertRaises(ValueError):
            guard.parse_pairs('{"bad": []}')

    def test_the_seeded_list_holds_the_incident(self):
        pairs = guard.parse_pairs(LIST.read_text())
        self.assertIn({"bad": "fca2e5f462f66949c1fb41a37da80c47daff7971",
                       "fix": "c8b7f59ea4d4271274acbe8d795846de3e2805a0"},
                      [{"bad": p["bad"], "fix": p["fix"]} for p in pairs])

    def test_decide_checks_multiple_bad_commits_in_parallel_preserving_order(self):
        b1, f1 = "1" * 40, "2" * 40
        b2, f2 = "3" * 40, "4" * 40
        b3, f3 = "5" * 40, "6" * 40
        pairs = [
            {"bad": b1, "fix": f1, "note": "first"},
            {"bad": b2, "fix": f2, "note": "second"},
            {"bad": b3, "fix": f3, "note": "third"},
        ]
        barrier = threading.Barrier(3, timeout=5.0)

        def contains(commit: str):
            if commit in (b1, b2, b3):
                barrier.wait()
                return commit in (b2, b3)
            return commit == f3

        skip, reason, warnings = guard.decide(pairs, contains, BUILD)
        self.assertTrue(skip)
        self.assertIn("second", reason)
        self.assertEqual(warnings, [])


class KnownBadCommandTests(unittest.TestCase):
    """The command end to end: a real (local) repository's history through the treeless fetch."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.work = Path(self.temp.name)
        repo = self.repo = self.work / "repo"
        repo.mkdir()
        git(repo, "init", "-q", "-b", "main")
        git(repo, "config", "user.email", "t@example.invalid")
        git(repo, "config", "user.name", "t")
        git(repo, "config", "uploadpack.allowAnySHA1InWant", "true")
        git(repo, "config", "uploadpack.allowFilter", "true")
        self.commits = {}
        for name in ("base", "bad", "between", "fix", "after"):
            (repo / "f").write_text(name)
            git(repo, "add", "f")
            git(repo, "commit", "-q", "-m", name)
            self.commits[name] = git(repo, "rev-parse", "HEAD")
        (self.work / "list.json").write_text(json.dumps(
            {"pairs": [{"bad": self.commits["bad"], "fix": self.commits["fix"], "note": "test"}]}))

    extra_env: dict = {}

    def tearDown(self):
        self.temp.cleanup()

    def run_guard(self, sha: str, list_file: str | None = None) -> tuple[subprocess.CompletedProcess, dict]:
        output = self.work / "output"
        output.write_text("")
        env = dict(os.environ, NIGHTLY_KNOWN_BAD_GIT_URL=f"file://{self.repo}", GITHUB_STEP_SUMMARY=str(self.work / "summary"),
                   PATH=f"{self.work / 'nogh'}:{os.environ['PATH']}", NIGHTLY_KNOWN_BAD_GIT_DIRS="")
        env.update(self.extra_env)
        (self.work / "nogh").mkdir(exist_ok=True)
        fake = self.work / "nogh" / "gh"
        fake.write_text("#!/bin/sh\necho 'HTTP 503' >&2\nexit 1\n")
        fake.chmod(0o755)
        result = subprocess.run([sys.executable, str(GUARD), "known-bad", "--repo", "o/r", "--sha", sha,
                                 "--list-file", list_file or str(self.work / "list.json"), "--github-output", str(output)],
                                env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        return result, dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)

    def test_a_tree_between_bad_and_fix_is_held(self):
        result, out = self.run_guard(self.commits["between"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out["skip"], "true", result.stdout)
        self.assertIn("held, not published", (self.work / "summary").read_text())

    def test_a_tree_with_the_fix_or_before_the_bad_publishes(self):
        for name in ("fix", "after", "base"):
            with self.subTest(name=name):
                result, out = self.run_guard(self.commits[name])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(out["skip"], "false", result.stdout)

    def test_a_local_history_answers_without_a_fetch(self):
        # No reachable URL: only the local repository can answer, as the host's mirror does.
        self.extra_env = {"NIGHTLY_KNOWN_BAD_GIT_URL": "file:///nonexistent", "NIGHTLY_KNOWN_BAD_GIT_DIRS": f"/nonexistent:{self.repo}"}
        for name, skip in (("between", "true"), ("fix", "false"), ("base", "false")):
            with self.subTest(name=name):
                result, out = self.run_guard(self.commits[name])
                self.assertEqual(out["skip"], skip, result.stdout)
                self.assertNotIn("::warning", result.stdout)
        self.assertTrue((self.repo / ".git").is_dir())

    def test_a_local_history_missing_a_commit_or_shallow_is_skipped(self):
        shallow = self.work / "shallow"
        subprocess.run(["git", "clone", "-q", "--depth", "1", f"file://{self.repo}", str(shallow)], check=True)
        other = self.work / "other"
        subprocess.run(["git", "init", "-q", str(other)], check=True)
        self.extra_env = {"NIGHTLY_KNOWN_BAD_GIT_DIRS": f"{shallow}:{other}"}
        result, out = self.run_guard(self.commits["between"])
        self.assertEqual(out["skip"], "true", result.stdout)

    def test_an_unreadable_list_publishes_with_a_warning(self):
        result, out = self.run_guard(self.commits["between"], list_file=str(self.work / "missing.json"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out["skip"], "false")
        self.assertIn("::warning", result.stdout)

    def test_an_unreadable_live_list_publishes_with_a_warning(self):
        # No --list-file: the list is read from GitHub, and the fake gh fails.
        output = self.work / "output"
        env = dict(os.environ, PATH=f"{self.work / 'nogh'}:{os.environ['PATH']}", NIGHTLY_KNOWN_BAD_LIST_FILE="")
        self.run_guard(self.commits["between"])  # makes the fake gh
        result = subprocess.run([sys.executable, str(GUARD), "known-bad", "--repo", "o/r", "--sha", self.commits["between"],
                                 "--github-output", str(output)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("skip=false", output.read_text())
        self.assertIn("known-bad list unreadable", result.stdout)


class WebviewVerdictTests(unittest.TestCase):
    def test_own_build_needs_this_runs_job_green_on_the_build_commit(self):
        self.assertTrue(guard.webview_verdict("own", "success", BUILD, BUILD)[0])
        for result, checked in (("failure", ""), ("skipped", ""), ("", ""), ("success", "d" * 40), ("success", "")):
            with self.subTest(result=result, checked=checked):
                self.assertFalse(guard.webview_verdict("own", result, checked, BUILD)[0])

    def test_recovered_build_needs_its_runs_job_green(self):
        green = [{"name": guard.WEBVIEW_JOB, "conclusion": "success"}]
        self.assertTrue(guard.webview_verdict("recovered", "", "", BUILD, lambda: green)[0])
        for listed in ([], [{"name": guard.WEBVIEW_JOB, "conclusion": "failure"}], [{"name": "other", "conclusion": "success"}]):
            with self.subTest(listed=listed):
                self.assertFalse(guard.webview_verdict("recovered", "", "", BUILD, lambda: listed)[0])

    def test_an_unreadable_recovered_run_refuses(self):
        def broken():
            raise RuntimeError("HTTP 502")
        ok, line = guard.webview_verdict("recovered", "", "", BUILD, broken)
        self.assertFalse(ok)
        self.assertIn("HTTP 502", line)


class ShelfVerdictTests(unittest.TestCase):
    def test_own_build_needs_this_runs_shelf_job_green_on_the_build_commit(self):
        self.assertTrue(guard.shelf_verdict("own", "success", BUILD, BUILD)[0])
        for result, checked in (("failure", BUILD), ("cancelled", ""), ("", ""), ("success", "d" * 40)):
            with self.subTest(result=result, checked=checked):
                ok, line = guard.shelf_verdict("own", result, checked, BUILD)
                self.assertFalse(ok)
                self.assertIn("App Store shelf", line)

    def test_recovered_build_needs_its_runs_shelf_job_green(self):
        green = [{"name": guard.SHELF_JOB, "status": "completed", "conclusion": "success"}]
        self.assertTrue(guard.shelf_verdict("recovered", "", "", BUILD, lambda: green)[0])
        for listed in ([], [{"name": guard.SHELF_JOB, "status": "completed", "conclusion": "failure"}],
                       [{"name": guard.WEBVIEW_JOB, "status": "completed", "conclusion": "success"}]):
            with self.subTest(listed=listed):
                self.assertFalse(guard.shelf_verdict("recovered", "", "", BUILD, lambda: listed)[0])

    def test_one_job_mode_waits_for_this_runs_shelf_job(self):
        reads = iter([[{"name": guard.SHELF_JOB, "status": "in_progress", "conclusion": None}]] * 2
                     + [[{"name": guard.SHELF_JOB, "status": "completed", "conclusion": "success"}]])
        now = [0.0]
        sleeps = []
        def sleep(seconds):
            sleeps.append(seconds)
            now[0] += seconds
        ok, line = guard.shelf_verdict("run", "", "", BUILD, lambda: next(reads), 1800, sleep, lambda: now[0])
        self.assertTrue(ok, line)
        self.assertEqual(sleeps, [30, 30])

    def test_one_job_mode_refuses_a_red_or_unfinished_shelf(self):
        red = [{"name": guard.SHELF_JOB, "status": "completed", "conclusion": "failure"}]
        ok, line = guard.shelf_verdict("run", "", "", BUILD, lambda: red, 1800, lambda s: None, lambda: 0.0)
        self.assertFalse(ok)
        self.assertIn("failure", line)
        running = [{"name": guard.SHELF_JOB, "status": "in_progress", "conclusion": None}]
        now = [0.0]
        def sleep(seconds):
            now[0] += seconds
        ok, line = guard.shelf_verdict("run", "", "", BUILD, lambda: running, 90, sleep, lambda: now[0])
        self.assertFalse(ok)
        self.assertIn("still running", line)

    def test_an_unreadable_run_refuses(self):
        def broken():
            raise RuntimeError("HTTP 502")
        ok, line = guard.shelf_verdict("run", "", "", BUILD, broken, 60, lambda s: None, lambda: 0.0)
        self.assertFalse(ok)
        self.assertIn("HTTP 502", line)


class GateTests(unittest.TestCase):
    """publish-nightly's real Final publication gate, with NIGHTLY_NEXT_WRITER=mac read from a fake gh."""

    def run_gate(self, *, check: str = "success", checked: str = BUILD, pairs: list | None = None,
                 shelf: str = "success", shelf_sha: str = BUILD, gates: str = ""):
        gate = next(s for s in jobs()["publish-nightly"]["steps"] if s.get("name") == "Final publication gate")
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            (work / "bin").mkdir()
            gh = work / "bin" / "gh"
            # NIGHTLY_NEXT_WRITER reads mac; the compare API says the fix is not in the build.
            gh.write_text('#!/bin/sh\ncase "$*" in *compare*) echo diverged ;; *variables*) echo mac ;; *) exit 1 ;; esac\n')
            gh.chmod(0o755)
            (work / "list.json").write_text(json.dumps({"pairs": pairs or []}))
            output = work / "output"
            output.touch()
            # The signed app carries the Computer Use helper (publish-require-computer-use-helper.sh refuses one
            # that does not, or one it cannot read).
            app = work / "signed/cmux NIGHTLY.app"
            helper = app / "Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing"
            helper.parent.mkdir(parents=True)
            helper.write_bytes(b"\0")
            helper.chmod(0o755)
            env = dict(os.environ, PATH=f"{work / 'bin'}:{os.environ['PATH']}", TRACK="nightly-next", SOURCE="own",
                       CHANNEL_APP_PATH=str(app),
                       NIGHTLY_BUILD="4900101", BUILD_SHA=BUILD, WRITER_TOKEN="t", GITHUB_REPOSITORY="o/r",
                       CHANNEL_RELEASE_TAG="nightly-next", GITHUB_OUTPUT=str(output),
                       GITHUB_STEP_SUMMARY=str(work / "summary"), RUNNER_TEMP=str(work),
                       PUBLISH_TOOLING=str(ROOT / "scripts"), WEBVIEW_CHECK=check, WEBVIEW_CHECK_SHA=checked,
                       SHELF_CHECK=shelf, SHELF_CHECK_SHA=shelf_sha,
                       NIGHTLY_COMPONENT_GATES=gates,
                       NIGHTLY_KNOWN_BAD_LIST_FILE=str(work / "list.json"), NIGHTLY_KNOWN_BAD_GIT_URL="")
            result = subprocess.run(["bash", "-c", gate["run"]], cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            result.output = dict(l.split("=", 1) for l in output.read_text().splitlines() if "=" in l)  # type: ignore[attr-defined]
            return result

    def test_green_checks_and_no_listed_commit_publish(self):
        result = self.run_gate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("refused", result.output, result.stdout)

    def test_red_webview_checks_warn_and_publish(self):
        # Leo, 2026-11-25: "we need to make sure we can just have stuff be ok". A red webview check is a stale part.
        for check, checked in (("failure", ""), ("skipped", ""), ("success", "d" * 40)):
            with self.subTest(check=check):
                result = self.run_gate(check=check, checked=checked)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("refused", result.output, result.stdout)
                self.assertIn("Nightly stale part::webview-checks", result.stdout)

    def test_red_webview_checks_refuse_under_block(self):
        for check, checked in (("failure", ""), ("skipped", ""), ("success", "d" * 40)):
            with self.subTest(check=check):
                result = self.run_gate(check=check, checked=checked, gates="block")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.output.get("refused"), "true")
                self.assertIn("webview checks", result.output.get("refusal_reason", ""))

    def test_a_broken_app_store_shelf_does_not_hold_the_publish(self):
        # Leo, 2026-11-25: the shelf is advisory; report-nightly-shelf-red files its red after the fact.
        for shelf, sha in (("failure", ""), ("skipped", ""), ("", ""), ("success", "d" * 40)):
            with self.subTest(shelf=shelf, sha=sha):
                result = self.run_gate(shelf=shelf, shelf_sha=sha)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("refused", result.output, result.stdout)

    def test_a_listed_commit_is_held_without_a_failure(self):
        # The build commit itself is listed as bad; the fix's ancestry comes from the (fake) compare API.
        result = self.run_gate(pairs=[{"bad": BUILD, "fix": FIX}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("refused"), "true", result.stdout)
        self.assertNotIn("refusal_reason", result.output)
        self.assertIn("Publication stood down", result.stdout)


class WorkflowTests(unittest.TestCase):
    def test_the_check_job_checks_the_build_commit_beside_the_build(self):
        job = jobs()["check-nightly-webviews"]
        self.assertEqual(job["name"], guard.WEBVIEW_JOB)
        self.assertEqual(job["needs"], ["decide", "resolve-nightly-cmux-tui-client"],
                         "beside build-nightly-app, never after it")
        checkout = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["ref"], "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        checks = job["steps"][step_index(job, "Webview checks on the build commit")]
        self.assertIn("fast_gate_webviews_checks.py", checks["run"])
        self.assertNotIn("--base", checks["run"], "every red counts on the build commit")
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.build_sha", job["outputs"]["sha"])

    def test_publish_nightly_reads_it_only_under_block_before_any_upload(self):
        job = jobs()["publish-nightly"]
        self.assertNotIn("check-nightly-webviews", job["needs"], "publish blocks on four things (Leo, 2026-11-25)")
        gate_at = step_index(job, "Final publication gate")
        env = job["steps"][gate_at]["env"]
        self.assertNotIn("WEBVIEW_CHECK", env)
        self.assertEqual(env["WEBVIEW_RUN_ID"], "${{ github.run_id }}")
        self.assertEqual(env["NIGHTLY_COMPONENT_GATES"], "${{ vars.NIGHTLY_COMPONENT_GATES }}")
        self.assertIn("nightly_publish_guard.py\" webview-verdict", job["steps"][gate_at]["run"])
        self.assertIn("nightly_publish_guard.py\" known-bad", job["steps"][gate_at]["run"])
        for i, step in enumerate(job["steps"]):
            name = step.get("name", "")
            if name.startswith(("Publish", "Upload nightly", "Prune old", "Move channel")) and "Upload branch" not in name:
                with self.subTest(step=name):
                    self.assertGreater(i, gate_at)
                    self.assertIn("steps.gate.outputs.refused != 'true'", step["if"])
        # A failed check never skips the job (its gate refuses with a reason instead).
        self.assertNotIn("check-nightly-webviews.result", job["if"])

    def test_the_shelf_job_checks_the_build_commit_beside_the_build(self):
        job = jobs()["check-nightly-app-store-shelf"]
        self.assertEqual(job["name"], guard.SHELF_JOB)
        self.assertEqual(job["needs"], ["decide", "resolve-nightly-cmux-tui-client"],
                         "beside the build, never after it")
        self.assertNotIn("one_job", job["if"], "it runs in both publishing modes")
        checkout = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["ref"], "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        shelf = job["steps"][step_index(job, "Every Discover listing installs and shows something, on the build commit")]
        self.assertIn("scripts/ci/app-store-shelf-check.sh", shelf["run"])
        self.assertTrue(shelf["continue-on-error"], "a shelf red is advisory and must not fail the nightly")
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.build_sha", job["outputs"]["sha"])
        self.assertEqual(job["outputs"]["red"], "${{ steps.shelf.outcome == 'failure' || steps.shelf.outcome == 'cancelled' }}")
        # The App Store shelf workflow runs the same script, so the PR check and the nightly gate never drift.
        shelf_workflow = (ROOT / ".github/workflows/app-store-shelf.yml").read_text()
        self.assertIn("bash scripts/ci/app-store-shelf-check.sh", shelf_workflow)
        script = (ROOT / "scripts/ci/app-store-shelf-check.sh").read_text()
        for test in ("every_shipped_store_listing_has_an_open_target_or_working_setting_switch",
                     "a_command_only_store_listing_has_nothing_to_open_after_install"):
            self.assertIn(test, script)

    def test_neither_publisher_waits_on_the_shelf(self):
        publish = jobs()["publish-nightly"]
        self.assertNotIn("check-nightly-app-store-shelf", publish["needs"])
        for name in ("publish-nightly", "nightly-next-one"):
            env = jobs()[name]["steps"][step_index(jobs()[name], "Final publication gate")]["env"]
            with self.subTest(job=name):
                self.assertFalse({"SHELF_CHECK", "SHELF_CHECK_SHA", "SHELF_SOURCE", "SHELF_RUN_ID"} & set(env))
        gate = (ROOT / "scripts/ci/nightly-steps/publish-final-gate.sh").read_text()
        self.assertNotIn("shelf-verdict", gate)
        report = jobs()["report-nightly-shelf-red"]
        self.assertIn("check-nightly-app-store-shelf", report["needs"])
        self.assertIn("needs.check-nightly-app-store-shelf.outputs.red == 'true'", report["if"])
        self.assertNotIn("needs.check-nightly-app-store-shelf.result", report["if"])

    def test_the_legacy_order_step_skips_a_held_build(self):
        script = ROOT / "scripts/ci/nightly-steps/legacy-identity-publish-skip-published.sh"
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "output"
            env = dict(os.environ, KNOWN_BAD="true", NIGHTLY_BUILD="4900101", GITHUB_OUTPUT=str(output),
                       GITHUB_STEP_SUMMARY=str(Path(temp) / "summary"), NIGHTLY_NEXT_LEGACY_FEED_BASE="http://127.0.0.1:9")
            result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_text(), "skip=true\n")

    def test_the_writer_read_retries_a_transient_error_but_not_a_refusal(self):
        script = ROOT / "scripts/ci/nightly-steps/publish-final-gate.sh"

        def run(fake_gh: str):
            with tempfile.TemporaryDirectory() as temp:
                bin_dir = Path(temp) / "bin"
                bin_dir.mkdir()
                gh = bin_dir / "gh"
                gh.write_text("#!/usr/bin/env bash\n" + fake_gh.replace("@T", temp))
                gh.chmod(0o755)
                env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", TRACK="nightly-next", WRITER_TOKEN="t",
                           RUNNER_TEMP=temp, GITHUB_REPOSITORY="o/r", GITHUB_OUTPUT=str(Path(temp) / "out"),
                           GITHUB_STEP_SUMMARY=str(Path(temp) / "sum"), SOURCE="own", NIGHTLY_BUILD="1",
                           BUILD_SHA="abc", WRITER_READ_BACKOFF_SECONDS="0 0")
                result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
                out = Path(temp) / "out"
                calls = Path(temp) / "calls"
                return result, out.read_text() if out.exists() else "", len(calls.read_text().split()) if calls.exists() else 0

        # Two TLS timeouts, then the value "linux": the read recovers and the gate stands down for the writer.
        result, out, calls = run('echo x >> @T/calls\nif [ "$(wc -w < @T/calls)" -le 2 ]; then echo "net/http: TLS handshake timeout" >&2; exit 1; fi\necho linux\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, 3)
        self.assertNotIn("unreadable", out)
        # Always timing out: refused as unreadable once the bound (three reads) is spent.
        result, out, calls = run('echo x >> @T/calls; echo "net/http: TLS handshake timeout" >&2; exit 1\n')
        self.assertIn("unreadable", out)
        self.assertEqual(calls, 3)
        # A 403 is an answer, not a flake: refused at once, with no second read.
        result, out, calls = run('echo x >> @T/calls; echo "HTTP 403" >&2; exit 1\n')
        self.assertIn("unreadable", out)
        self.assertEqual(calls, 1)


    def test_writer_switch_reader_hook_short_circuits_and_falls_back_on_exit_3(self):
        script = ROOT / "scripts/ci/nightly-steps/publish-final-gate.sh"

        with tempfile.TemporaryDirectory() as temp:
            hook = Path(temp) / "switch-reader"
            hook.write_text("#!/usr/bin/env bash\nif [ \"$1\" = read ] && [ \"$2\" = writer ]; then echo linux; exit 0; fi\nexit 1\n")
            hook.chmod(0o755)
            bin_dir = Path(temp) / "bin"
            bin_dir.mkdir()
            calls = Path(temp) / "gh-calls"
            gh = bin_dir / "gh"
            gh.write_text(f"#!/usr/bin/env bash\necho x >> {calls}\nexit 1\n")
            gh.chmod(0o755)
            out_file = Path(temp) / "out"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", TRACK="nightly-next",
                       NIGHTLY_NEXT_SWITCH_READER=str(hook), RUNNER_TEMP=temp, GITHUB_REPOSITORY="o/r",
                       GITHUB_OUTPUT=str(out_file), GITHUB_STEP_SUMMARY=str(Path(temp) / "sum"),
                       SOURCE="own", NIGHTLY_BUILD="1", BUILD_SHA="abc", WRITER_READ_BACKOFF_SECONDS="0")
            env.pop("WRITER_TOKEN", None)
            result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(out_file.read_text(), "refused=true\n")
            self.assertIn("Publication stood down", result.stdout)
            self.assertFalse(calls.exists())

            # Exit 3 from hook falls back cleanly to WRITER_TOKEN + gh api.
            hook.write_text("#!/usr/bin/env bash\nexit 3\n")
            gh.write_text(f"#!/usr/bin/env bash\necho x >> {calls}\necho linux\n")
            out_file.unlink()
            env["WRITER_TOKEN"] = "t"
            result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(out_file.read_text(), "refused=true\n")
            self.assertIn("Publication stood down", result.stdout)
            self.assertTrue(calls.exists())

    def test_read_list_prefers_local_git_mirror(self):
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp) / "mirror"
            subprocess.run(["git", "init", "-b", "feat-cmux-next", str(repo)],
                           check=True, capture_output=True, timeout=30)
            subprocess.run(["git", "-C", str(repo), "config", "maintenance.auto", "false"],
                           check=True, capture_output=True, timeout=30)
            (repo / ".github").mkdir()
            payload = '{"bad": []}\n'
            (repo / ".github/nightly-known-bad.json").write_text(payload)
            subprocess.run(["git", "-C", str(repo), "add", ".github/nightly-known-bad.json"],
                           check=True, capture_output=True, timeout=30)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@e",
                            "commit", "-m", "init"], check=True, capture_output=True, timeout=30)
            old = os.environ.get("NIGHTLY_KNOWN_BAD_GIT_DIRS")
            os.environ["NIGHTLY_KNOWN_BAD_GIT_DIRS"] = str(repo)
            try:
                self.assertEqual(guard.read_list("o/r", "feat-cmux-next", ".github/nightly-known-bad.json"), payload)
            finally:
                if old is None:
                    os.environ.pop("NIGHTLY_KNOWN_BAD_GIT_DIRS", None)
                else:
                    os.environ["NIGHTLY_KNOWN_BAD_GIT_DIRS"] = old

def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=(), priority_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio_m = set(priority_methods)
    prio_c = set(priority_classes)
    work.sort(key=lambda item: (0 if item in prio_m else (1 if item[0] in prio_c else 2), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_NIGHTLY_PUBLISH_GUARD_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('KnownBadCommandTests', 'GateTests')))
    unittest.main()
