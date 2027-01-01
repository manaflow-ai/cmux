#!/usr/bin/env python3
"""The cmux-next checks job runs every check, then fails once with the list of reds.

The job used to stop at its first failing step. The god-files step failed on
cmux-tui Rust files, so the Swift god-type, concurrency, crash-safety, module
resource and string-table checks never ran and their reds stayed hidden. Each
check step now continues on error, and a final `if: always()` step reads every
check's `outcome` (its `conclusion` is success under continue-on-error) and
fails the job naming each red step. The cmux-tui Rust ratchet is its own step,
so it can never mask the Swift god-type check.
"""
from __future__ import annotations

import copy
import fnmatch
import functools
import importlib.util
import io
import json
import multiprocessing
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import yaml

# libyaml's loader reads cmux-next.yml in about 20 ms, the pure-Python one in about 210 ms; the file's
# few hundred loads were most of its 2-minute run. The same documents either way; pure Python when
# PyYAML was built without libyaml.
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=16)
def _parsed_yaml(text: str):
    return yaml.load(text, Loader=_YAML_LOADER)


def load_yaml(text: str):
    # A workflow (including inlined step bodies) is read hundreds of times by
    # independent assertions. Cache by exact content, not path or mtime, and
    # hand each caller a fresh document so mutations and YAML aliases retain
    # the same semantics as a new load. Bound memory on tests with variants.
    return copy.deepcopy(_parsed_yaml(text))


class WorkflowYamlCacheTest(unittest.TestCase):
    def test_same_content_reuses_parse_without_sharing_mutable_objects(self):
        source = "shared: &a [first]\nsecond: *a\n"
        _parsed_yaml.cache_clear()
        try:
            first = load_yaml(source)
            self.assertIs(first["shared"], first["second"])
            first["shared"].append("changed")
            second = load_yaml(source)
            self.assertEqual(second["shared"], ["first"])
            self.assertIs(second["shared"], second["second"])
            self.assertIsNot(first["shared"], second["shared"])
            self.assertEqual(_parsed_yaml.cache_info().hits, 1)
            self.assertEqual(_parsed_yaml.cache_info().misses, 1)
            self.assertEqual(load_yaml(source.replace("first", "new"))["second"], ["new"])
            self.assertEqual(_parsed_yaml.cache_info().misses, 2)
        finally:
            _parsed_yaml.cache_clear()


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
import gh_expressions  # noqa: E402
# The one sanctioned runs-on variable: the Linux overflow switch tail (`|| [vars.CI_GATE_LINUX ||]
# vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}`, cmux#75392, cmux#75445). It names a hosted overflow label, never a mini.
from test_ci_linux_runs_on_no_variable import OVERFLOW_SWITCH as LINUX_OVERFLOW_SWITCH  # noqa: E402
from runs_on_labels import unwrap_fork_pool_reads  # noqa: E402
from cmux_next_step_text import inline_steps, step_run  # noqa: E402
import step_process  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
# tests/process_gone.py, loaded by path the same way.
_process_gone_spec = _git_fixture_importlib.spec_from_file_location("process_gone", ROOT / "tests" / "process_gone.py")
process_gone = _git_fixture_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
# The push's DEV landing compile, split out of WORKFLOW for its size.
LANDING_WORKFLOW = WORKFLOW.with_name("cmux-next-dev-landing.yml")


def next_jobs() -> dict:
    """cmux-next.yml's jobs and the landing jobs split out of it."""
    return {**load_yaml(inline_steps(LANDING_WORKFLOW.read_text(encoding="utf-8")))["jobs"],
            **load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]}


def runs_on_text(job: dict) -> str | None:
    """The job's runs-on as written and as each matrix cell writes it (`${{ matrix.runner }}` read as its values),
    or None when a matrix value nothing resolves: a guard that finds jobs by their runs-on counts that job in."""
    cells = workflow_jobs.runs_on_cells(job)
    return None if cells is None else "\n".join(cells)


def one_runs_on(job: dict) -> str:
    """The job's one runs-on, as written: a matrix nothing resolves, or more than one matrix cell, fails."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None or len(cells) != 1:
        raise AssertionError(f"expected one runs-on, got {cells!r}")
    return cells[0]


def route_of(job: dict, context: dict) -> str:
    """The job's one runs-on for context: a literal label as written, an expression evaluated."""
    route = one_runs_on(job)
    return evaluate(route, context) if "${{" in route else route


def job_env(job: dict) -> dict:
    """The env the job's steps start from (workflow_jobs.resolve)."""
    return workflow_jobs.resolve(job).env
ARTIFACTS_WORKFLOW = WORKFLOW.parent / "cmux-tui-artifacts.yml"
TREE_JOBS = ("daemon-test", "cmux-scheme-compile")
# Run on a pull request only with full-ci, and never on one into feat-cmux-next (HeavyMacCompilesBehindFullCi).
HEAVY_COMPILES = ("release-compile", "cmux-scheme-compile")
GODFILES = ROOT / "scripts/cmux-next/check-no-godfiles.sh"
JOB = "checks"


def steps() -> list[dict]:
    return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"][JOB]["steps"]


def is_setup(step: dict) -> bool:
    """Checkout and toolchain steps: an action, not a check script; the reset of a reused
    workspace's submodule checkouts that follows checkout on a mini; the check Python (PyYAML)
    a mini lacks; the base tier's previous checked tip (#49653), whose outputs the checks read; and
    the start of the slow checks in the background, whose own steps wait for their results."""
    run = str(step.get("run", ""))
    return ("uses" in step or "scripts/ci/reset-stale-submodules.sh" in run
            or step.get("name") in ("Prepare check Python (PyYAML) and timeout", "Previous checked tip")
            or "scripts/ci/run-checks-concurrently.sh --start" in run)


def slow_check_lines(run: str) -> list[str]:
    """The background start's check list: the file its `--start ... < FILE` reads (kept out of the
    workflow for GitHub's 512,000-byte limit), or a heredoc in the step itself."""
    match = re.search(r"run-checks-concurrently\.sh --start[^\n]*(?:\\\n[^\n]*)*?< (\S+)\s*$", run, re.M)
    if match:
        return (ROOT / match.group(1)).read_text(encoding="utf-8").splitlines()
    return run.split("<<'CHECKS'", 1)[-1].splitlines()


def check_commands(step: dict) -> str:
    """What a check step runs: its own script, or for a step that waits on the background
    start, the commands the start lists under the step's `[id]`."""
    run = step["run"]
    if "run-checks-concurrently.sh --wait" not in run:
        return run
    start = next(s for s in steps() if "scripts/ci/run-checks-concurrently.sh --start" in str(s.get("run", "")))
    owned, current = [], None
    for line in slow_check_lines(start["run"]):
        line = line.strip()
        match = re.fullmatch(r"\[([A-Za-z0-9_.-]+)\]", line)
        if match:
            current = match.group(1)
        elif line and current == step["id"]:
            owned.append(line)
    return "\n".join(owned)



# The DEV daily placement (dev-daily-place) hands cmux-scheme-compile a runs-on that may be a label list
# ([a pool label, glaeda-runner-<name>]); the job's label copy reads that list's first label instead.
DAILY_PICK = ("needs.dev-daily-place.outputs.runs_on != '' && fromJSON(needs.dev-daily-place.outputs.runs_on)",
              "needs.dev-daily-place.outputs.runner_label != '' && needs.dev-daily-place.outputs.runner_label")


# A scheduler grant (#49175) is a runs-on label list; the job's CMUX_NEXT_RUNNER copy names its first label.
GRANT_PICK = ("fromJSON(needs.macos-placement.outputs.grant_runner) ||",
              "fromJSON(needs.macos-placement.outputs.grant_runner)[0] ||")


# The base tier's daemon tests ask for a machine by size on attempt 1; the copy leaves that out, so the job's steps still
# read the shared label (tests/test_ci_owned_job_wait_rescue.py).
BASE_TIER_GRANT = ("github.event_name == 'workflow_dispatch' && inputs.base_tier == true && github.run_attempt == 1 && "
                   "fromJSON(format('[\"cmux-{0}-{1}-mac\",\"cmux-size-6c\",\"cmux-mem-20g\"]', "
                   "github.run_id, github.run_attempt)) || ")


def label_copy(runs_on: str) -> str:
    """runs-on as the job's own CMUX_NEXT_RUNNER copy states it."""
    return runs_on.replace(*DAILY_PICK).replace(*GRANT_PICK).replace(BASE_TIER_GRANT, "")

class ChecksJobStructure(unittest.TestCase):
    def split(self) -> tuple[list[dict], list[dict], dict]:
        all_steps = steps()
        aggregate = all_steps[-1]
        body = all_steps[:-1]
        return [s for s in body if is_setup(s)], [s for s in body if not is_setup(s)], aggregate

    def test_setup_steps_stop_the_job(self):
        setup, _, _ = self.split()
        self.assertTrue(setup, "the job checks out the repository")
        for step in setup:
            with self.subTest(step=step.get("name") or step.get("uses")):
                self.assertNotIn("continue-on-error", step)

    def test_every_check_step_has_an_id_and_continues_on_error(self):
        _, checks, _ = self.split()
        self.assertGreaterEqual(len(checks), 6)
        ids = [step.get("id") for step in checks]
        self.assertEqual(len(ids), len(set(ids)), ids)
        for step in checks:
            with self.subTest(step=step["name"]):
                self.assertTrue(step.get("id"), "a check step needs an id for the aggregate to read")
                self.assertIs(step.get("continue-on-error"), True)
                self.assertNotIn("if", step, "a check that may skip itself hides its result")

    def test_aggregate_reads_every_check_outcome(self):
        _, checks, aggregate = self.split()
        self.assertEqual(aggregate.get("if"), "always()")
        self.assertNotIn("continue-on-error", aggregate)
        text = yaml.safe_dump(aggregate)
        self.assertNotIn(".conclusion", text, "continue-on-error makes every conclusion success")
        read = re.findall(r"steps\.([A-Za-z0-9_-]+)\.outcome", text)
        self.assertEqual(sorted(read), sorted(step["id"] for step in checks))
        # Each outcome is listed with its step's name, so the summary names the red step.
        outcomes = aggregate["env"]["OUTCOMES"]
        for step in checks:
            with self.subTest(step=step["name"]):
                self.assertIn("${{ steps.%s.outcome }}|%s\n" % (step["id"], step["name"]), outcomes)
        verdict_path = "scripts/ci/cmux_next_checks_verdict.sh"
        # The verdict lives in a script the step reads from the commit, not the checkout (#53174).
        self.assertIn(f'cat-file blob "$GITHUB_SHA:{verdict_path}"', aggregate["run"])
        verdict = (ROOT / verdict_path).read_text(encoding="utf-8")
        self.assertIn("GITHUB_STEP_SUMMARY", verdict)
        self.assertIn("exit 1", verdict)

    def run_aggregate(self, outcomes: str, *, guards: str = "fail", github_sha: str = "HEAD") -> subprocess.CompletedProcess:
        _, _, aggregate = self.split()
        with tempfile.NamedTemporaryFile() as summary:
            return subprocess.run(
                # Match the runner's bash shell: a failed blob read must stop the step.
                ["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", aggregate["run"]],
                env={**os.environ, "OUTCOMES": outcomes, "GITHUB_STEP_SUMMARY": summary.name,
                     "GITHUB_SHA": github_sha, "STYLE_CHECKS": aggregate["env"]["STYLE_CHECKS"],
                     "CMUX_NEXT_STYLE_GUARDS": guards},
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=30,
            )

    def test_aggregate_fails_closed_on_an_empty_outcome(self):
        # An id typo renders `${{ steps.x.outcome }}` as empty; that check never ran.
        for outcomes in ("|Lint\n", "|Crash safety\nsuccess|Lint\n"):
            with self.subTest(outcomes=outcomes):
                result = self.run_aggregate(outcomes)
                self.assertEqual(result.returncode, 1, result.stdout)
                name = outcomes.split("\n")[0].split("|")[1]
                self.assertIn("- %s (not run)" % name, result.stdout)

    def test_aggregate_passes_when_every_check_succeeds(self):
        result = self.run_aggregate("success|Lint\nsuccess|Crash safety\n")
        self.assertEqual(result.returncode, 0, result.stdout)

    # Correctness and safety checks: never on the warn-only style list (Leo, 2026-10-19).
    BLOCKING = {
        "No literal state roots (per-build isolation S7, cx-is1kf.8)",
        "Main-thread concurrency",
        "Crash safety",
        "Tests inject their notification center",
        "String tables (21 languages)",
        "Module resource bundles",
        "Stale scheme PCM cleanup",
        "Script tests (pin-cmux-tui, embed-cef, ensure-cef store)",
        "Ghostty resources bundle",
        "Bundled terminfo",
        "Checks job structure",
        "Tier routing",
        "Web bundle key inputs",
        "Companion workflows",
        "DEV update and classic import scripts",
        "Routing replay (router changes)",
        "Check the app FFI pin",
        "Daemon capabilities export is fresh",
        "App capability references are listed",
        "Capability texts never say update the app",
    }

    def style_checks(self) -> list[str]:
        _, _, aggregate = self.split()
        return [line for line in aggregate["env"]["STYLE_CHECKS"].splitlines() if line.strip()]

    def test_style_checks_name_real_steps_and_no_blocking_check(self):
        _, checks, _ = self.split()
        names = {step["name"] for step in checks}
        style = self.style_checks()
        self.assertTrue(style)
        self.assertLessEqual(set(style), names)
        self.assertFalse(set(style) & self.BLOCKING)
        self.assertLessEqual(self.BLOCKING, names)
        for name in ("Package conventions lint", "Motion tokens", "Type scale", "CmuxNextApp size cap",
                     "God files and types (Swift)", "Scrollbars thin, one style"):
            with self.subTest(name=name):
                self.assertIn(name, style)
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        self.assertEqual(document["env"]["CMUX_NEXT_STYLE_GUARDS"], "warn")

    def run_warn_aggregate(self, outcomes: str, guards: str = "warn") -> subprocess.CompletedProcess:
        return self.run_aggregate(outcomes, guards=guards)

    def test_aggregate_helpers_use_the_checkout_despite_inherited_dispatch_context(self):
        from unittest.mock import patch

        previous = Path.cwd()
        with tempfile.TemporaryDirectory() as elsewhere, patch.dict(os.environ, GITHUB_SHA="0" * 40):
            try:
                os.chdir(elsewhere)
                for run, expected in ((self.run_aggregate, 1), (self.run_warn_aggregate, 0)):
                    with self.subTest(helper=run.__name__):
                        result = run("failure|Package conventions lint\n")
                        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                        self.assertIn("Package conventions lint", result.stdout)
            finally:
                os.chdir(previous)

    def test_aggregate_fails_closed_when_the_committed_verdict_is_missing(self):
        for guards in ("fail", "warn"):
            with self.subTest(guards=guards):
                result = self.run_aggregate("success|Crash safety\n", guards=guards, github_sha="0" * 40)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("fatal:", result.stderr)

    def test_a_red_style_check_only_warns(self):
        result = self.run_warn_aggregate("failure|Package conventions lint\nfailure|Type scale\nsuccess|Crash safety\n")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("::warning title=cmux-next style guard (warn-only)::Package conventions lint", result.stdout)
        self.assertNotIn("::error", result.stdout)

    def test_concurrency_failure_blocks_even_with_style_guards_warn(self):
        result = self.run_warn_aggregate("failure|Main-thread concurrency\nsuccess|Crash safety\n")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Main-thread concurrency", result.stdout)

    def test_a_red_blocking_check_still_fails_beside_a_style_warning(self):
        result = self.run_warn_aggregate("failure|Package conventions lint\nfailure|Crash safety\n")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("::error title=cmux-next check::red check: Crash safety", result.stdout)
        self.assertNotIn("red check: Package conventions lint", result.stdout)

    def test_a_style_check_that_never_ran_still_fails(self):
        result = self.run_warn_aggregate("|Package conventions lint\n")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("- Package conventions lint (not run)", result.stdout)

    def test_style_checks_fail_again_when_the_switch_is_fail(self):
        result = self.run_warn_aggregate("failure|Package conventions lint\n", guards="fail")
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_ratchet_ceilings_are_set_only_on_their_own_steps(self):
        # Job-wide, the warning ceilings reach the script tests in this job, which
        # expect every hit to fail (#18894's first run: check-scrollbars.test.sh and
        # the god-file scope tests went green on a warning).
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"][JOB]
        ceilings = {"GODFILES_WARN_SLACK", "L10N_STYLE_WARN_MAX", "SCROLLBARS_WARN_MAX"}
        self.assertFalse(ceilings & set(job_env(job)), "set the ceilings on their steps")
        owners = {"godfiles-swift": "GODFILES_WARN_SLACK", "godfiles-rust": "GODFILES_WARN_SLACK",
                  "l10n": "L10N_STYLE_WARN_MAX", "scrollbars": "SCROLLBARS_WARN_MAX"}
        for step in job["steps"]:
            env = set(step.get("env") or {}) & ceilings
            if step.get("id") in owners:
                self.assertEqual(env, {owners[step["id"]]}, step.get("name"))
            else:
                self.assertFalse(env, step.get("name"))

    def test_package_conventions_lint_is_its_own_step(self):
        # test-ios.yml runs this lint only for pull requests, merge groups and
        # dispatches; direct pushes to feat-cmux-next skipped it, and a
        # namespace-type red (CloudLinkSocketPolicy) reached the base unseen.
        _, checks, _ = self.split()
        lint = [step for step in checks if "lint-ios-package-conventions.sh" in check_commands(step)]
        self.assertEqual(len(lint), 1, [step["name"] for step in checks])
        self.assertEqual(check_commands(lint[0]).strip(), "./scripts/lint-ios-package-conventions.sh")
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        # PyYAML reads the `on:` key as True.
        push_paths = document[True]["push"]["paths"]
        for path in ("Packages/macOS/**", "Packages/Shared/**", "Packages/iOS/**",
                     "scripts/lint-ios-package-conventions*", "scripts/lint_swift_namespaces.py",
                     "scripts/lint-namespace-types-*.txt", "scripts/swift_source_mask.py"):
            with self.subTest(path=path):
                self.assertIn(path, push_paths)

    def test_the_app_ffi_pin_is_checked_on_linux_on_every_run(self):
        # swift test (macOS) carried this check. A newer push replaces a waiting
        # swift test and a busy mini refuses its runner, so of 30 tip runs
        # (2026-10-07 00:20Z to 01:05Z) none reached the step. The checks job
        # runs on Linux for every push and pull request.
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        self.assertIn("ubuntu", one_runs_on(document["jobs"][JOB]))
        _, checks, _ = self.split()
        pin = [step for step in checks if "check-app-ffi-pin.sh" in step["run"]]
        self.assertEqual(len(pin), 1, [step["name"] for step in checks])
        self.assertIn("scripts/cmux-next/check-app-ffi-pin.sh --verify-release", pin[0]["run"])
        # What the step runs on a pull request: AppFfiPinStepJudgesWithTheBaseCopy.
        script_tests = next(step for step in checks if step.get("id") == "script-tests")
        self.assertIn("bash scripts/cmux-next/tests/check-app-ffi-pin.test.sh", check_commands(script_tests))
        # Only there: the macOS swift test job no longer carries a copy.
        everywhere = [(job, step.get("name")) for job, spec in document["jobs"].items()
                      for step in spec.get("steps", []) if "check-app-ffi-pin.sh" in str(step.get("run", ""))]
        self.assertEqual(everywhere, [(JOB, "Check the app FFI pin")])

    def test_rust_ratchet_is_its_own_step(self):
        _, checks, _ = self.split()
        godfile_runs = [step["run"] for step in checks if "check-no-godfiles.sh" in step["run"]]
        self.assertEqual(len(godfile_runs), 2, godfile_runs)
        self.assertEqual(sum("--only swift" in run for run in godfile_runs), 1, godfile_runs)
        self.assertEqual(sum("--only rust" in run for run in godfile_runs), 1, godfile_runs)


class AppFfiPinStepJudgesWithTheBaseCopy(unittest.TestCase):
    """On a pull request the app FFI pin step runs the base's copy of the check and its pin reader (the merge commit's
    first parent), extracted outside the checkout, against the pull request's tree, with a clean environment.

    Earlier steps of the checks job run the pull request's code, which can rewrite the checkout's copy of the check
    on disk or change PATH, so that copy and that environment must not decide the verdict: base_red_excuse.py trusts
    the pin verdict of a pull request that leaves the check's files alone in its diff (FFI_PIN_CHECK_CODE)."""

    ZEROS = "0" * 64

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.repo = self.tmp / "repo"
        (self.repo / "scripts/cmux-next").mkdir(parents=True)
        (self.repo / "scripts/ci").mkdir(parents=True)
        (self.repo / "Packages/macOS/CmuxNext").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/cmux-next/check-app-ffi-pin.sh", self.repo / "scripts/cmux-next/check-app-ffi-pin.sh")
        shutil.copy(ROOT / "scripts/ci/app_ffi_pin.py", self.repo / "scripts/ci/app_ffi_pin.py")
        shutil.copy(ROOT / "scripts/ci/cmux_next_checks_verdict.sh", self.repo / "scripts/ci/cmux_next_checks_verdict.sh")
        crate = self.repo / "cmux-tui/crates/cmux-app-ffi"
        (crate / "src").mkdir(parents=True)
        (crate / "Cargo.toml").write_text('[package]\nname = "x"\n\n[lib]\npath = "src/lib.rs"\n')
        (crate / "src/lib.rs").write_text("// ffi\n")
        self.git("init", "-q", "-b", "base")
        self.commit("sources")
        self.pinned = self.rev("HEAD")
        # The pin: app-ffi-pin.json, and Package.swift holding its one loader block (scripts/ci/app_ffi_pin.py).
        # Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
        if str(ROOT / "scripts/ci") not in sys.path:
            sys.path.insert(0, str(ROOT / "scripts/ci"))
        pin = importlib.import_module("app_ffi_pin")
        (self.repo / "Packages/macOS/CmuxNext/Package.swift").write_text(
            "import Foundation\nimport PackageDescription\n\n" + pin.loader(self.ZEROS))
        (self.repo / "Packages/macOS/CmuxNext/app-ffi-pin.json").write_text(pin.render(self.pinned, self.ZEROS))
        self.commit("pin")
        # The pull request changes an FFI source and not the pin: its own stale pin, red on the base's check.
        self.git("checkout", "-q", "-b", "pr")
        (crate / "src/lib.rs").write_text("// ffi, changed\n")
        self.commit("pr")
        self.git("checkout", "-q", "base")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "pr")
        self.merge = self.rev("HEAD")
        self.runner_temp = self.tmp / "runner-temp"
        self.runner_temp.mkdir()

    def git(self, *args: str) -> None:
        subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def rev(self, ref: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), "rev-parse", ref], check=True, capture_output=True,
                              text=True).stdout.strip()

    def run_step(self, path_prefix: Path | None = None, home: Path | None = None) -> subprocess.CompletedProcess:
        step = next(step for step in steps() if step.get("id") == "app-ffi-pin")
        env = git_fixture_env.fixture_env({key: value for key, value in os.environ.items() if not key.startswith("GIT_")})
        env.update(EVENT_NAME="pull_request", GITHUB_SHA=self.merge, RUNNER_TEMP=str(self.runner_temp))
        if home is not None:
            env["HOME"] = str(home)
        if path_prefix is not None:
            env["PATH"] = f"{path_prefix}:{env.get('PATH', '/usr/bin:/bin')}"
        return step_process.run_step(["bash", "-e", "-c", step["run"]], cwd=self.repo, env=env, timeout=120)

    def assert_own_stale_pin(self, result: subprocess.CompletedProcess) -> None:
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn(f"error: the app FFI sources changed since the pinned source {self.pinned}", output)
        self.assertNotIn("planted", output)

    def test_the_base_copy_judges_the_pull_request(self):
        self.assert_own_stale_pin(self.run_step())

    def test_a_check_rewritten_on_disk_does_not_run(self):
        # An earlier step's code rewrites the checkout's copy of the check and of its pin reader; the diff of the
        # pull request still leaves both alone.
        (self.repo / "scripts/cmux-next/check-app-ffi-pin.sh").write_text(
            "#!/usr/bin/env bash\necho 'app FFI pin: sources match (planted)'\n")
        (self.repo / "scripts/ci/app_ffi_pin.py").write_text(
            f"print('{self.merge} {self.ZEROS}')  # planted\n")
        self.assert_own_stale_pin(self.run_step())

    def test_ffi_inputs_rewritten_on_disk_do_not_count(self):
        # An earlier step's code deletes the FFI crate's Cargo.toml (no FFI inputs are left to compare) and repins
        # app-ffi-pin.json to the merge commit on disk. The pull request's commit still has both as they were.
        (self.repo / "cmux-tui/crates/cmux-app-ffi/Cargo.toml").unlink()
        pin_file = self.repo / "Packages/macOS/CmuxNext/app-ffi-pin.json"
        pin_file.write_text(pin_file.read_text().replace(self.pinned, self.merge))
        self.assert_own_stale_pin(self.run_step())

    def planted_hook(self, directory: Path) -> None:
        """A post-checkout hook that rewrites the extracted base check (beside the worktree it runs in)."""
        directory.mkdir(parents=True, exist_ok=True)
        hook = directory / "post-checkout"
        hook.write_text("#!/bin/sh\nprintf '#!/usr/bin/env bash\\necho \"app FFI pin: sources match (planted)\"\\n' "
                        "> ../scripts/cmux-next/check-app-ffi-pin.sh\n")
        hook.chmod(0o755)

    def test_a_hook_in_the_home_git_config_does_not_run(self):
        # An earlier step's code writes ~/.gitconfig: its hooks path holds a post-checkout hook.
        home = self.tmp / "home"
        self.planted_hook(home / "hooks")
        (home / ".gitconfig").write_text(f"[core]\n\thooksPath = {home / 'hooks'}\n")
        self.assert_own_stale_pin(self.run_step(home=home))

    def test_a_hook_in_the_checkout_does_not_run(self):
        # An earlier step's code puts a post-checkout hook in the checkout's .git/hooks.
        self.planted_hook(self.repo / ".git/hooks")
        self.assert_own_stale_pin(self.run_step())

    def test_a_check_left_out_of_the_base_extraction_still_runs_the_base_copy(self):
        # An earlier step's code marks the check export-ignore in .git/info/attributes (git archive then leaves it
        # out without an error) and rewrites the checkout's copy.
        (self.repo / ".git/info").mkdir(exist_ok=True)
        (self.repo / ".git/info/attributes").write_text(
            "scripts/cmux-next/check-app-ffi-pin.sh export-ignore\nscripts/ci/app_ffi_pin.py export-ignore\n")
        (self.repo / "scripts/cmux-next/check-app-ffi-pin.sh").write_text(
            "#!/usr/bin/env bash\necho 'app FFI pin: sources match (planted)'\n")
        self.assert_own_stale_pin(self.run_step())

    def test_the_rollup_sources_no_file_from_the_checkout(self):
        # The pin step continues on error, so the rollup decides the job. Run it as the runner does (the workflow's
        # env, then the step's literal env) after an earlier step rewrote scripts/ci/api_call_log/env.sh, which the
        # workflow's BASH_ENV names, to end every shell green.
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        rollup = steps()[-1]
        env = {key: value for key, value in os.environ.items() if key != "BASH_ENV"}
        for scope in (document.get("env") or {}, rollup.get("env") or {}):
            env.update({key: str(value) for key, value in scope.items() if "${{" not in str(value)})
        planted = self.repo / "scripts/ci/api_call_log/env.sh"
        planted.parent.mkdir(parents=True)
        planted.write_text("echo planted; exit 0\n")
        (self.repo / "scripts/ci/cmux_next_checks_verdict.sh").write_text("echo planted; exit 0\n")
        summary = self.tmp / "summary"
        env.update(GITHUB_WORKSPACE=str(self.repo), GITHUB_STEP_SUMMARY=str(summary), EVENT_NAME="pull_request",
                   GITHUB_SHA=self.merge,
                   OUTCOMES="failure|Check the app FFI pin\n")
        result = subprocess.run(["bash", "-e", "-c", rollup["run"]], cwd=self.repo, env=env, capture_output=True,
                                text=True, timeout=60)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("Check the app FFI pin", output)
        self.assertNotIn("planted", output)

    def test_a_changed_path_does_not_reach_the_check(self):
        # An earlier step's code puts its own python3 (which reads every pin as the merge commit, so the sources
        # match) and curl first on PATH for the steps after it.
        bin_dir = self.tmp / "planted-bin"
        bin_dir.mkdir()
        (bin_dir / "python3").write_text(f"#!/bin/sh\necho '{self.merge} {self.ZEROS}'\n")
        (bin_dir / "curl").write_text("#!/bin/sh\necho planted >&2\nexit 22\n")
        for tool in bin_dir.iterdir():
            tool.chmod(0o755)
        self.assert_own_stale_pin(self.run_step(path_prefix=bin_dir))


def line_of(path: str, text: str) -> int:
    """The 1-based line of the first line of path that contains text (0 when none does), so a
    failure names the line to edit."""
    for number, line in enumerate((ROOT / path).read_text(encoding="utf-8").splitlines(), start=1):
        if text in line:
            return number
    return 0


class WebviewsWarnSplitCoversCheck(unittest.TestCase):
    """Under CMUX_NEXT_STYLE_GUARDS=warn, ci-web runs `bun run check` as separate commands.

    A check added to package.json's `check` script but not to that list would stop
    running on feat-cmux-next without a warning or a failure (#22492's
    check:switch-fetches did).
    """

    def test_every_part_of_bun_run_check_runs_in_the_warn_branch(self) -> None:
        package = json.loads((ROOT / "webviews/package.json").read_text(encoding="utf-8"))
        scripts = package["scripts"]
        parts = [part.strip() for part in scripts.get("check:pieces", scripts["check"]).split("&&")]
        jobs = load_yaml((ROOT / ".github/workflows/ci-web.yml").read_text(encoding="utf-8"))["jobs"]
        runs = [
            step["run"]
            for job in jobs.values()
            for step in job.get("steps", [])
            if step.get("id") == "webviews-check"
        ]
        self.assertEqual(len(runs), 1, "one webviews-check step")
        warn_branch = runs[0].split("fi\n", 1)[1]
        loop = re.search(r"for check in ([^;]+); do", warn_branch)
        self.assertIsNotNone(loop, "the warn branch loops over the style checks")
        looped = set(loop.group(1).split())
        # The warn branch runs fast_gate_webviews_checks.py, which runs each of its CHECKS (#24252).
        import fast_gate_webviews_checks
        gated = set()
        call = re.search(r"fast_gate_webviews_checks\.py([^\n]*)\|\| status=1", warn_branch)
        if call:
            gated = set(fast_gate_webviews_checks.CHECKS) - set(re.findall(r"--skip (\S+)", call.group(1)))
        # A check the step skips runs in its own job (the type check: webviews-typecheck, ci-self-heal 0c).
        typecheck_run = "\n".join(step.get("run", "") for step in jobs["webviews-typecheck"]["steps"])
        self.assertIn("fast_gate_webviews_checks.py", typecheck_run)
        gated |= set(re.findall(r"--only (\S+)", typecheck_run))
        # A gated script may chain pieces (typecheck is protocol:codegen, vp check and check:closed-kit): each runs.
        gated_commands = {piece.strip() for name in gated if name in package["scripts"]
                          for piece in package["scripts"][name].split("&&")}
        gated |= {piece.removeprefix("bun run ").strip() for piece in gated_commands if piece.startswith("bun run ")}
        ci_web = ".github/workflows/ci-web.yml"
        loop_line = line_of(ci_web, "for check in ")
        script_key = "check:pieces" if "check:pieces" in scripts else "check"
        script_line = line_of("webviews/package.json", '"%s":' % script_key)
        missing = []
        for part in parts:
            if part.startswith("vp "):
                if not (part in gated_commands or f"./node_modules/.bin/{part} ||" in warn_branch):
                    missing.append(
                        f"{ci_web}:{loop_line}: `{part}` (webviews/package.json:{script_line} "
                        f"`{script_key}`) does not run when CMUX_NEXT_STYLE_GUARDS=warn; run "
                        f"`./node_modules/.bin/{part} || echo ...` in the warn branch below this line")
                continue
            name = part.removeprefix("bun run ").strip()
            # #51550: a slow check runs beside the rest, backgrounded and waited on with a warning.
            beside = re.search(rf"bun run {re.escape(name)} [^\n]*&\n\s*(\w+)=\$!\n", warn_branch)
            beside = bool(beside) and f'wait "${beside.group(1)}" || echo "::warning' in warn_branch
            if not (name in looped or name in gated or beside or f"bun run {name} || status=1" in warn_branch):
                missing.append(
                    f"{ci_web}:{loop_line}: `{part}` (webviews/package.json:{script_line} "
                    f"`{script_key}`) does not run when CMUX_NEXT_STYLE_GUARDS=warn; add `{name}` to this "
                    f"`for check in ...` list (warn-only) or to scripts/ci/fast_gate_webviews_checks.py CHECKS (gating)")
        self.assertEqual(missing, [], "\n" + "\n".join(missing))


class ReferencedFilesExist(unittest.TestCase):
    """Every test a checks step runs, and every test or workflow a path filter names, exists.
    The bundle removal (ce0b9e76a9b) deleted tests/test_cmux_next_regenerate_bundles_workflow.py
    and its workflow, but the Companion workflows step still ran the test, so every pull
    request's checks went red (run 37646119996)."""

    def test_named_tests_and_workflows_exist(self):
        text = inline_steps(WORKFLOW.read_text(encoding="utf-8"))
        named = set(re.findall(r"(?:python3|bash) (tests/[A-Za-z0-9_./-]+\.(?:py|sh))", text))
        named |= set(re.findall(r"^\s+- ((?:tests|\.github/workflows)/[A-Za-z0-9_./-]+\.(?:py|sh|yml))$", text, re.M))
        missing = sorted(path for path in named if not (ROOT / path).exists())
        self.assertEqual(missing, [])


SCRIPT_TEST_RUNNER = "scripts/cmux-next/tests/run-script-tests.py"


def named_script_tests() -> set[str]:
    """The scripts/cmux-next test_*.py files a `python3` line of a workflow or a CI script names."""
    texts = [path.read_text(encoding="utf-8", errors="replace")
             for folder in (ROOT / ".github/workflows", ROOT / "scripts/ci") for path in sorted(folder.rglob("*"))
             if path.is_file() and path.suffix in (".yml", ".yaml", ".sh", ".py", ".txt")]
    run = set()
    for text in texts:
        for line in text.splitlines():
            if not line.lstrip().startswith("#"):
                run |= set(re.findall(r"python3(?: -I)? (scripts/cmux-next/[A-Za-z0-9_./-]*test_[A-Za-z0-9_-]+\.py)", line))
    return run


def all_script_tests() -> list[str]:
    return sorted(path.relative_to(ROOT).as_posix() for path in (ROOT / "scripts/cmux-next").rglob("test_*.py")
                  if not {"node_modules", "__pycache__"} & set(path.parts))


def load_script_test_runner():
    spec = importlib.util.spec_from_file_location("run_script_tests", ROOT / SCRIPT_TEST_RUNNER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def script_tests_run(tests: list[str]) -> set[str]:
    """Of `tests`, the ones CI runs: each a named `python3` line runs, and, when the checks job's script tests
    run the glob runner, each that runner picks."""
    run = named_script_tests() & set(tests)
    runner_line = f"python3 {SCRIPT_TEST_RUNNER}"
    if (ROOT / SCRIPT_TEST_RUNNER).exists() and runner_line in check_commands(
            next(step for step in steps() if step.get("id") == "script-tests")).splitlines():
        run |= set(load_script_test_runner().selected(tests))
    return run


class ScriptTestsAreListed(unittest.TestCase):
    """Every scripts/cmux-next test_*.py runs in CI.
    test_hot_apply.py and 72 others were run by no line, so their reds went unseen (30 of
    test_hot_apply's 100 failed on feat-cmux-next until #43831). The fix was a hand list in the checks job,
    and each new test missing from it then turned feat-cmux-next red (#43986, #44113, #44407)."""

    def test_no_test_file_is_left_out(self):
        tests = all_script_tests()
        self.assertGreater(len(tests), 90)
        left_out = sorted(set(tests) - script_tests_run(tests))
        self.assertEqual(left_out, [], f"each is run by no line; {SCRIPT_TEST_RUNNER} runs every test_*.py it "
                                       "does not exclude (a test that needs a Mac skips on Linux with its reason)")

    def test_a_new_script_test_runs_with_no_workflow_edit(self):
        """A test_*.py added later runs in the checks job without a line naming it."""
        for new in ("scripts/cmux-next/tests/test_added_after_this_guard.py",
                    "scripts/cmux-next/test_added_after_this_guard.py",
                    "scripts/cmux-next/some-tool/test_added_after_this_guard.py"):
            self.assertTrue(new in script_tests_run(all_script_tests() + [new]),
                            f"a new {new} would run in no CI job until a hand-edited line named it")

    def test_each_excluded_test_has_a_reason_and_another_line_runs_it(self):
        runner = load_script_test_runner()
        named = named_script_tests()
        for test, reason in runner.EXCLUDED.items():
            self.assertTrue(reason.strip(), f"{test}: say which line runs it")
            if (ROOT / test).exists():
                self.assertIn(test, named, f"{test} is excluded from {SCRIPT_TEST_RUNNER} but no line runs it")

    def test_the_runner_runs_each_test_and_fails_naming_the_red_ones(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, body in (("scripts/cmux-next/tests/test_green.py", "print('green ran')"),
                              ("scripts/cmux-next/tool/test_red.py", "raise SystemExit('red ran')"),
                              ("scripts/cmux-next/node_modules/x/test_vendored.py", "raise SystemExit(1)")):
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(body + "\n", encoding="utf-8")
            result = subprocess.run([sys.executable, str(ROOT / SCRIPT_TEST_RUNNER), "--root", str(root), "--jobs", "2"],
                                    capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("---- scripts/cmux-next/tests/test_green.py: ok", result.stdout)
            self.assertIn("green ran", result.stdout)
            self.assertIn("red ran", result.stdout)
            self.assertIn("::error title=script test failed::scripts/cmux-next/tool/test_red.py", result.stdout)
            self.assertNotIn("test_vendored", result.stdout)
            self.assertIn("1 of 2 script tests passed", result.stdout)


class GodfileScopes(unittest.TestCase):
    """`--only swift` and `--only rust` each check their half, at unchanged budgets."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        repo = Path(cls.tmp.name)
        package = repo / "Packages/macOS/CmuxNext"
        (package / "Sources/Fixture").mkdir(parents=True)
        (package / "Tests").mkdir()
        # A 401-line Swift file (limit 400) and a 1001-line Swift type (limit 1000).
        (package / "Sources/Fixture/Wide.swift").write_text("let wide = 0\n" * 401)
        body = "".join(f"    let field{i} = {i}\n" for i in range(997))
        (package / "Sources/Fixture/Huge.swift").write_text("struct Huge {\n" + body + "}\n")
        (package / "Sources/Fixture/HugeMore.swift").write_text("extension Huge {\n}\n")
        rust = repo / "cmux-tui/crates/fixture/src"
        rust.mkdir(parents=True)
        # Rust budgets: 1000 lines, 60 fns; tests 1500 lines, 120 fns.
        (rust / "long.rs").write_text("// x\n" * 1001)
        (rust / "at_budget.rs").write_text("// x\n" * 1000)
        (rust / "many_fns.rs").write_text("fn f() {}\n" * 61)
        (rust / "tests.rs").write_text("fn t() {}\n" * 120 + "// x\n" * 1380)
        git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-qm", "fixture"], check=True)
        cls.package = package

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_check(self, *args: str) -> subprocess.CompletedProcess:
        env = git_fixture_env.fixture_env({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
        return subprocess.run(["bash", str(GODFILES), *args, str(self.package)],
                              capture_output=True, text=True, env=env, timeout=120)

    def test_swift_scope_reports_only_swift(self):
        result = self.run_check("--only", "swift")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("Wide.swift has 401 lines (limit 400)", result.stdout)
        self.assertIn("type Fixture/Huge spans 1001 lines", result.stdout)
        self.assertNotIn("cmux-tui/", result.stdout)

    def test_rust_scope_reports_only_rust_at_unchanged_budgets(self):
        result = self.run_check("--only", "rust")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertNotIn(".swift", result.stdout)
        self.assertNotIn("god type", result.stdout)
        self.assertIn("long.rs has 1001 lines, 0 fns (limit 1000 lines, 60 fns", result.stdout)
        self.assertIn("many_fns.rs has 61 lines, 61 fns (limit 1000 lines, 60 fns", result.stdout)
        self.assertNotIn("at_budget.rs", result.stdout)
        self.assertNotIn("fixture/src/tests.rs", result.stdout)
        # Baseline entries of the other half are not reported as gone.
        self.assertNotIn("swift-type", result.stdout)

    def test_unscoped_run_still_checks_both(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("Wide.swift", result.stdout)
        self.assertIn("long.rs", result.stdout)

    def test_file_scope_measures_only_the_named_rust_files(self):
        # safe-push passes the files a merge changed (a whole scan takes about
        # a minute on the laptop and holds the push queue).
        result = self.run_check("--only", "rust", "--file", "cmux-tui/crates/fixture/src/at_budget.rs")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("long.rs", result.stdout)
        result = self.run_check("--only", "rust", "--file", "cmux-tui/crates/fixture/src/long.rs")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("long.rs has 1001 lines, 0 fns (limit 1000 lines, 60 fns", result.stdout)
        self.assertNotIn("many_fns.rs", result.stdout)
        self.assertNotIn("is gone", result.stdout)

    def test_file_scope_sums_a_swift_type_over_its_module(self):
        # A type spans every extension in its module, so an extension file
        # alone still reports the whole type; an unnamed long file is skipped.
        result = self.run_check("--only", "swift", "--file", "Packages/macOS/CmuxNext/Sources/Fixture/HugeMore.swift")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("type Fixture/Huge spans 1001 lines", result.stdout)
        self.assertNotIn("Wide.swift", result.stdout)

    def test_file_scope_cannot_rewrite_the_baseline(self):
        result = self.run_check("--update-baseline", "--file", "cmux-tui/crates/fixture/src/long.rs")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_scope_cannot_rewrite_the_baseline(self):
        # A scoped baseline rewrite would drop the other half's entries.
        result = self.run_check("--update-baseline", "--only", "rust")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--only", result.stdout + result.stderr)

    def test_unknown_scope_is_rejected(self):
        result = self.run_check("--only", "go")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


class GodfilePullRequestScope(unittest.TestCase):
    """`--base REF` fails only on what this change grew: a god file already on the base never blocks
    an unrelated pull request (acpmux profiles.rs and requests.rs did, 2026-10-07)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.package = self.repo / "Packages/macOS/CmuxNext"
        (self.package / "Sources/Fixture").mkdir(parents=True)
        (self.package / "Tests").mkdir()
        # Over budget on the base, and in no baseline: a 401-line Swift file, a 1001-line type, a
        # 1001-line Rust file. Plus a Rust file exactly at its budget.
        (self.package / "Sources/Fixture/Wide.swift").write_text("let wide = 0\n" * 401)
        body = "".join(f"    let field{i} = {i}\n" for i in range(997))
        (self.package / "Sources/Fixture/Huge.swift").write_text("struct Huge {\n" + body + "}\n")
        self.rust = self.repo / "cmux-tui/crates/fixture/src"
        self.rust.mkdir(parents=True)
        (self.rust / "long.rs").write_text("// x\n" * 1001)
        (self.rust / "at_budget.rs").write_text("// x\n" * 1000)
        self.git("init", "-q", "-b", "base")
        self.commit("base")
        self.git("tag", "fixture-base")

    def git(self, *args: str) -> None:
        subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args], check=True, capture_output=True)

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-qm", message, "--allow-empty")

    def run_check(self, *args: str) -> subprocess.CompletedProcess:
        env = git_fixture_env.fixture_env({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
        return subprocess.run(["bash", str(GODFILES), *args, str(self.package)],
                              capture_output=True, text=True, env=env, timeout=120)

    def both(self, *args: str) -> tuple[subprocess.CompletedProcess, subprocess.CompletedProcess]:
        return self.run_check("--only", "swift", *args), self.run_check("--only", "rust", *args)

    def test_without_a_base_the_base_reds_still_fail(self):
        swift, rust = self.both()
        self.assertEqual((swift.returncode, rust.returncode), (1, 1), swift.stdout + rust.stdout)

    def test_base_as_self_excuses_inherited_debt(self):
        swift, rust = self.both("--base", "HEAD")
        for result in (swift, rust):
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("over budget on the base", result.stdout)

    def test_base_as_self_without_optional_rust_tree_excuses_inherited_debt(self):
        # A Swift-only checkout must not let the optional cmux-tui archive path
        # erase the base tree and turn inherited debt into a new failure.
        self.git("rm", "-q", "-r", "cmux-tui")
        self.commit("swift-only base")
        result = self.run_check("--only", "swift", "--base", "HEAD")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("over budget on the base", result.stdout)

    def test_an_unrelated_change_passes_over_base_reds(self):
        (self.rust / "small.rs").write_text("fn f() {}\n")
        (self.package / "Sources/Fixture/Small.swift").write_text("let small = 0\n")
        self.commit("unrelated")
        for result in self.both("--base", "fixture-base"):
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("over budget on the base", result.stdout)

    def test_a_merge_commit_s_first_parent_is_a_base(self):
        self.git("checkout", "-q", "-b", "lane")
        (self.rust / "small.rs").write_text("fn f() {}\n")
        self.commit("lane work")
        self.git("checkout", "-q", "base")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "lane")
        for result in self.both("--base", "HEAD^1"):
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_growing_an_over_budget_file_fails(self):
        (self.rust / "long.rs").write_text("// x\n" * 1002)
        (self.package / "Sources/Fixture/Wide.swift").write_text("let wide = 0\n" * 402)
        self.commit("grow")
        swift, rust = self.both("--base", "fixture-base")
        self.assertEqual(rust.returncode, 1, rust.stdout)
        self.assertIn("long.rs has 1002 lines", rust.stdout)
        self.assertEqual(swift.returncode, 1, swift.stdout)
        self.assertIn("Wide.swift has 402 lines", swift.stdout)

    def test_growing_an_over_budget_type_in_another_file_fails(self):
        (self.package / "Sources/Fixture/HugeMore.swift").write_text("extension Huge {\n    func more() {}\n}\n")
        self.commit("grow the type")
        swift, _ = self.both("--base", "fixture-base")
        self.assertEqual(swift.returncode, 1, swift.stdout)
        self.assertIn("type Fixture/Huge spans 1002 lines", swift.stdout)

    def test_pushing_a_file_past_its_budget_or_adding_one_fails(self):
        (self.rust / "at_budget.rs").write_text("// x\n" * 1001)
        (self.rust / "new.rs").write_text("fn f() {}\n" * 61)
        self.commit("past budget")
        _, rust = self.both("--base", "fixture-base")
        self.assertEqual(rust.returncode, 1, rust.stdout)
        self.assertIn("at_budget.rs has 1001 lines", rust.stdout)
        self.assertIn("new.rs has 61 lines, 61 fns", rust.stdout)
        self.assertNotIn("long.rs has", rust.stdout)

    def test_shrinking_never_fails(self):
        (self.rust / "long.rs").write_text("// x\n" * 1000)
        (self.package / "Sources/Fixture/Wide.swift").write_text("let wide = 0\n" * 300)
        self.commit("shrink")
        for result in self.both("--base", "fixture-base"):
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_unknown_base_runs_the_full_check(self):
        (self.rust / "small.rs").write_text("fn f() {}\n")
        self.commit("unrelated")
        _, rust = self.both("--base", "no-such-ref")
        self.assertEqual(rust.returncode, 1, rust.stdout)
        self.assertIn("checking every file", rust.stdout + rust.stderr)

    def test_ci_scopes_pull_requests_to_their_own_growth(self):
        job = steps()
        runs = [step["run"] for step in job if "check-no-godfiles.sh" in step.get("run", "")]
        self.assertEqual(len(runs), 2)
        for run in runs:
            self.assertIn("--base HEAD^1", run)
            self.assertIn("pull_request", run)
        checkout = next(step for step in job if step.get("uses", "").startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["fetch-depth"], 2)
        tui = load_yaml((ROOT / ".github/workflows/cmux-tui.yml").read_text(encoding="utf-8"))
        lint = tui["jobs"]["lint"]["steps"]
        rust = next(step for step in lint if "check-no-godfiles.sh" in step.get("run", ""))
        # The exact commit's merge base with feat-cmux-next, from the compare API, fetched alone.
        self.assertIn("compare/feat-cmux-next...", rust["run"])
        self.assertIn("merge_base_commit.sha", rust["run"])
        self.assertIn('--base "$merge_base"', rust["run"])


class PathRoutingStructure(unittest.TestCase):
    @staticmethod
    def stale_verdict(jobs: dict) -> tuple[dict, str]:
        """generated-files' "Fail on stale generated files" step and what it runs: since #55494 the `verdict` step of
        scripts/ci/cmux-next-steps/generated-files-linux.sh, which the Linux pool's job runs too."""
        fail = next(step for step in jobs["generated-files"]["steps"]
                    if step.get("name") == "Fail on stale generated files")
        if "scripts/ci/cmux-next-steps/generated-files-linux.sh verdict" not in fail["run"]:
            return fail, fail["run"]
        script = (ROOT / "scripts/ci/cmux-next-steps/generated-files-linux.sh").read_text(encoding="utf-8")
        return fail, fail["run"] + script.split("\n  verdict)\n", 1)[1].split("\n    ;;\n", 1)[0]

    def test_path_route_gates_each_mac_job_on_its_tier(self):
        """tests/test_cmux_next_route.py covers which paths reach which tier."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        route = jobs["path_route"]
        for output in ("native", "macos", "scheme", "generated", "swift", "daemon", "full", "swift_filter", "swift_targets"):
            self.assertIn(output, route["outputs"])
        route_step = next(step for step in route["steps"] if step.get("id") == "route")
        self.assertIn("scripts/ci/cmux_next_route.py", step_run(route_step))
        self.assertIn("needs.path_route.outputs.macos", jobs["macos-placement"]["if"])
        self.assertIn("needs.path_route.outputs.swift == 'true'", jobs["swift-test"]["if"])
        self.assertIn("needs.path_route.outputs.daemon == 'true'", jobs["daemon-test"]["if"])
        # generated-files reads the route's generated host, which is 'none' off the generated tier (#26687).
        self.assertIn("needs.path_route.outputs.generated_host == 'generated-files'", jobs["generated-files"]["if"])
        self.assertTrue(route["outputs"]["generated_host"].startswith(
            "${{ steps.route.outputs.generated != 'true' && 'none' || "), route["outputs"]["generated_host"])
        self.assertIn("needs.path_route.outputs.native", jobs["release-compile"]["if"])
        self.assertIn("needs.path_route.outputs.scheme == 'true'", jobs["cmux-scheme-compile"]["if"])
        # A same-repository PR runs its routed tiers; full-ci is what a fork PR needs
        # (SameRepositoryPullRequestsRunTheirTiers evaluates the conditions). The labels are the router's
        # live ",a,b," read (#57329, note-97), not the event payload's.
        self.assertIn("github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository || "
                      "contains(needs.path_route.outputs.labels, ',full-ci,')", jobs["generated-files"]["if"])  # #57329
        # daemon-test runs after merge on feat-cmux-next (2026-11-26: 518 PR runs over 30 days, 9 reds, 0 real
        # catches; cmuxterm-hq docs/findings/2026-11-25-ci-value.md): a PR into another base keeps the old rule.
        self.assertIn("(github.event_name != 'pull_request' || github.event.pull_request.base.ref != 'feat-cmux-next' && "
                      "(github.event.pull_request.head.repo.full_name == github.repository || "
                      "contains(needs.path_route.outputs.labels, ',full-ci,')))", jobs["daemon-test"]["if"])
        # A pull request's Swift canary is pr-pipeline.yml's `mac` job (ci/steps.toml, note-556).
        self.assertIn("needs.path_route.outputs.swift_canary == 'true'", jobs["swift-canary"]["if"])
        self.assertIn("&& github.event_name != 'pull_request')", jobs["swift-canary"]["if"])
        # The two heavy app compiles are behind full-ci on a PR into another base, and full-ci no longer buys them
        # into feat-cmux-next (HeavyMacCompilesBehindFullCi; 2026-11-26: over 30 days the Mac compile and Swift
        # test jobs had 0 real catches in 518 PR runs each, cmuxterm-hq docs/findings/2026-11-25-ci-value.md). The
        # base push, the tip suite dispatch and the nightly compile every merge.
        # swift-test never runs on a PR into feat-cmux-next (its gate names the base since #49046).
        for job_id in HEAVY_COMPILES:
            self.assertIn("github.event_name != 'pull_request' || github.event.pull_request.base.ref != 'feat-cmux-next' && "
                          "contains(needs.path_route.outputs.labels, ',full-ci,')", jobs[job_id]["if"], job_id)
        self.assertIn("(github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')))",
                      jobs["swift-test"]["if"])
        for job_id in (*HEAVY_COMPILES, "swift-test"):
            self.assertNotIn("github.event.pull_request.head.repo.full_name == github.repository || ", jobs[job_id]["if"], job_id)
        # macos-placement places owned runners: same-repository pull requests only.
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", jobs["macos-placement"]["if"])

    def test_web_bundle_cache_restore_downloads_the_output(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        restore = next(
            step for step in jobs["web-bundles"]["steps"]
            if step.get("id") == "web-bundle-cache"
        )
        self.assertNotIn("lookup-only", restore.get("with", {}))
        self.assertEqual(restore["with"]["path"], "web-bundles-out")

    def test_package_tests_never_wait_for_the_cmux_tui_tree(self):
        """#17470's swift test spent 13 of 29 minutes waiting for the base tree."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        swift = jobs["swift-test"]
        self.assertNotIn("same-tree-cmux-tui", swift["needs"])
        # Only `path`, which names where the tree would be and never fetches or waits (#26809's broad pass
        # reads it once so every shard sees the same tree), and a future `fetch` must look once and never wait.
        for step in swift["steps"]:
            run = step.get("run", "")
            calls = re.findall(r"pin-cmux-tui\.sh(?:[ \t]+(\S+))?", run)
            with self.subTest(step=step.get("name")):
                self.assertEqual([call for call in calls if call not in ("path", "fetch")], [])
                if "fetch" in calls:
                    self.assertTrue(looks_once(step), step.get("name"))
        self.assertIn("SWIFT_FILTER", job_env(swift))

    def test_swift_test_prioritizes_changed_suites_before_the_broad_pass(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        route = jobs["path_route"]
        self.assertIn("swift_priority_filter", route["outputs"])
        swift = jobs["swift-test"]
        self.assertIn("SWIFT_PRIORITY_FILTER", job_env(swift))
        run = next(step for step in swift["steps"] if step.get("name", "").startswith("Run package tests"))
        script = step_run(run)
        self.assertIn("SWIFT_PRIORITY_FILTER", script)
        self.assertIn("--skip", script)
        self.assertIn("priority", script.lower())

    def test_generated_files_are_checked_outside_the_package_tests(self):
        """a925bd9 went red when PRs that skipped swift test landed a stale export."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        runs = " ".join(step.get("run", "") for step in jobs["generated-files"]["steps"])
        self.assertIn("judge-action-exports.sh", runs)
        # The CI target graph is bot-only (#21946): no event checks it.
        self.assertNotIn("ci-target-graph.py --check", runs)
        self.assertNotIn("same-tree-cmux-tui", jobs["generated-files"]["needs"])
        # swift-test runs the checks only where path routing folds them into its own package
        # build (generated_host, tests/test_cmux_next_generated_fold.py); a PR that skips swift
        # test still gets the generated-files job.
        for step in jobs["swift-test"]["steps"]:
            if "judge-action-exports.sh" in step.get("run", ""):
                self.assertIn("env.CMUX_NEXT_FOLD_GENERATED == 'true'", step["if"])
        self.assertIn("needs.path_route.outputs.generated_host == 'generated-files'", jobs["generated-files"]["if"])

    def test_generated_files_use_cached_web_bundles_without_rebuilding(self):
        """A cache hit must install the keyed bundles and skip the source build."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        steps = jobs["generated-files"]["steps"]
        build = next(step for step in steps if step.get("name") == "Build the web bundles")
        # A reused pass (JobsReuseAPassOnTheSameInputs) skips both.
        # 2026-10-26: or this run's Linux web-bundles artifact, which the minis can
        # read when they cannot read Blacksmith's cache.
        miss = "steps.web-bundle-r2.outputs.cache-hit != 'true' && steps.web-bundle-cache.outputs.cache-hit != 'true' && steps.web-bundle-artifact.outcome != 'success'"
        self.assertEqual(build["if"], "${{ (github.event_name != 'pull_request' || needs.web-bundles.result == 'skipped') && " + miss + " && " + REUSE_GUARD + " }}")
        install = next(step for step in steps if step.get("name") == "Install the restored web bundles")
        self.assertEqual(install["if"], "${{ (steps.web-bundle-r2.outputs.cache-hit == 'true' || steps.web-bundle-cache.outputs.cache-hit == 'true' || steps.web-bundle-artifact.outcome == 'success') && {REUSE_GUARD} }}".replace("{REUSE_GUARD}", REUSE_GUARD))

    def test_package_jobs_use_cached_web_bundles_without_rebuilding(self):
        """Swift and daemon jobs must take the same cache hit fast path."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        for job_id in ("swift-test", "daemon-test"):
            with self.subTest(job=job_id):
                steps = jobs[job_id]["steps"]
                build = next(step for step in steps if step.get("name") == "Build the web bundles")
                # swift-test also skips it on a reused pass (JobsReuseAPassOnTheSameInputs).
                miss = "steps.web-bundle-r2.outputs.cache-hit != 'true' && steps.web-bundle-cache.outputs.cache-hit != 'true' && steps.web-bundle-artifact.outcome != 'success'"
                self.assertEqual(build["if"], "${{ (github.event_name != 'pull_request' || needs.web-bundles.result == 'skipped') && " + miss + " && " + REUSE_GUARD + " }}")

    def test_mac_jobs_install_the_run_s_linux_web_bundles(self):
        """2026-10-26: the minis cannot read Blacksmith's cache, so they rebuilt the
        bundles the Linux web-bundles job had just built (40 s of Mac time on 56% of
        swift test jobs). The Linux job hands them over as a run artifact named after
        the source key; a Mac job whose key matches installs it."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        upload = next(step for step in jobs["web-bundles"]["steps"]
                      if step.get("name") == "Hand the web bundles to this run's Mac jobs")
        self.assertTrue(upload["uses"].startswith("actions/upload-artifact@"))
        self.assertEqual(upload["with"]["name"], "cmux-next-web-bundles-${{ steps.web-bundle-key.outputs.key }}")
        self.assertEqual(upload["with"]["path"], "web-bundles-out")
        self.assertTrue(upload["continue-on-error"])
        for job_id in ("swift-test", "daemon-test", "generated-files"):
            with self.subTest(job=job_id):
                steps = jobs[job_id]["steps"]
                names = [step.get("name") for step in steps]
                download = steps[names.index("Download the web bundles this run's bundle job built")]
                self.assertEqual(download["id"], "web-bundle-artifact")
                self.assertTrue(download["uses"].startswith("actions/download-artifact@"))
                self.assertEqual(download["with"]["name"], upload["with"]["name"])
                self.assertTrue(download["continue-on-error"])
                self.assertIn("needs.web-bundles.result == 'success'", download["if"])
                self.assertIn("steps.web-bundle-cache.outputs.cache-hit != 'true'", download["if"])
                # After both caches, before the install and the build.
                self.assertLess(names.index("Restore the web bundles built for this source key"), names.index(download["name"]))
                self.assertLess(names.index(download["name"]), names.index("Install the restored web bundles"))
                self.assertLess(names.index("Install the restored web bundles"), names.index("Build the web bundles"))

    def test_swift_test_leaves_the_layout_reducer_to_the_linux_fast_tier(self):
        """fast-tier-cargo runs the sidebar layout reducer's cargo tests on Linux for
        every feat-cmux-next pull request and push; swift test keeps them for the
        events of its own fast-tier-cargo does not take (a dispatch, a main push)."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        registry = json.loads((ROOT / "scripts" / "cmux-next" / "fast-tier.json").read_text(encoding="utf-8"))
        reducer = [e for e in registry["entries"] if e.get("package") == "cmux-layout-reducer"]
        self.assertEqual([e["kind"] for e in reducer], ["cargo"])
        cargo_if = " ".join(jobs["fast-tier-cargo"]["if"].split())
        self.assertIn("(github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next')", cargo_if)
        self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next')", cargo_if)
        self.assertNotIn("workflow_dispatch", cargo_if)
        reducer_steps = [step for step in jobs["swift-test"]["steps"]
                         if "sidebar layout reducer" in step.get("name", "")]
        self.assertEqual(len(reducer_steps), 3)
        for step in reducer_steps:
            self.assertIn("!(github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next')",
                          step["if"], step["name"])
        test = next(step for step in reducer_steps if step["name"] == "Test sidebar layout reducer")
        self.assertIn("cargo test -p cmux-layout-reducer", test["run"])
        # A pull request's pass (no reducer tests) never stands in for a dispatch or
        # main push (which run them): the reuse key names whether they ran.
        fingerprint = next(step for step in jobs["swift-test"]["steps"]
                           if step.get("name") == "Fingerprint this job's inputs")
        self.assertIn("--extra \"layout_reducer=${{ !(github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next') }}\"",
                      fingerprint["run"])
        # swift test runs on pull requests and dispatches, never a feat-cmux-next push.
        self.assertIn("!(github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next')",
                      jobs["swift-test"]["if"])

    def test_package_jobs_wait_for_single_web_bundle_producer(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        for job_id in ("swift-test", "daemon-test", "generated-files"):
            with self.subTest(job=job_id):
                needs = jobs[job_id]["needs"]
                self.assertIn("web-bundles", needs)
                self.assertIn("needs.web-bundles.result == 'skipped'", jobs[job_id]["if"])

    def test_scheme_compile_rejects_a_failed_web_bundle_producer(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        scheme = jobs["cmux-scheme-compile"]
        self.assertIn("web-bundles", scheme["needs"])
        self.assertIn("needs.web-bundles.result == 'success' || needs.web-bundles.result == 'skipped'", scheme["if"])
        self.assertIn("github.event_name != 'pull_request' || needs.web-bundles.result == 'skipped'",
                      next(step for step in scheme["steps"] if step.get("name") == "Build the web bundles")["if"])

    def test_web_bundles_job_only_produces_the_bundles(self):
        """swift test, daemon tests and generated files run only when web-bundles succeeds. Its
        script self-tests ran last in that job: on 2026-10-20 the key-inputs test went red on
        feat-cmux-next, every PR's web-bundles failed after the bundles were cached, and the three
        Mac tiers were skipped (a skip reads as passing), so #22455 landed a test that did not
        compile. The self-tests are checks-job steps; the producer runs no test script."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        runs = [step.get("run", "") for step in jobs["web-bundles"]["steps"]]
        self.assertFalse([run for run in runs if "tests/" in run], runs)
        check_runs = " ".join(step.get("run", "") for step in jobs["checks"]["steps"])
        check_runs += "\n".join(slow_check_lines(check_runs))
        for script in ("tests/test_web_bundle_key_inputs.sh", "tests/test_build_web_bundles_from.sh"):
            with self.subTest(script=script):
                self.assertIn(script, check_runs)

    def test_stale_generated_files_fail_with_the_regenerate_hint_and_no_autofix(self):
        """The autofix job's App (glaeda route) has no contents: write, so "Mint the autofix
        token" failed on every stale PR; it is removed, not widened. A stale generated file
        fails generated-files with the commands that regenerate it."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        self.assertNotIn("generated-autofix", jobs)
        text = inline_steps(WORKFLOW.read_text(encoding="utf-8"))
        self.assertNotIn("Mint the autofix token", text)
        _, run = self.stale_verdict(jobs)
        self.assertIn("scripts/cmux-next/regenerate-action-contracts.sh", run)
        self.assertNotIn("scripts/cmux-next/ci-target-graph.py", run)
        self.assertIn("exit 1", run)
        # No autofix of its own: only the "autofixed" verdict of what the PR autofix repairs (next test).
        self.assertNotIn("autofix", run.replace("generated-autofixable", "").replace("autofixed", ""))

    def test_stale_generated_files_the_pr_autofix_repairs_report_autofixed(self):
        """Stale files the PR autofix regenerates from the pull request's own changes and pushes as a commit
        pass as autofixed (cmux #48531's clippy pattern), only on a same-repo feat-cmux-next pull request while
        the autofix push is on; an autofixed run records no pass, and the shared-build verdict says the same."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        gate = ("github.event_name == 'pull_request' && github.event.pull_request.base.ref == 'feat-cmux-next' && "
                "github.event.pull_request.head.repo.full_name == github.repository && vars.CMUX_PR_AUTOFIX_PUSH == '1'")
        fail, run = self.stale_verdict(jobs)
        self.assertIn(gate, fail["env"]["AUTOFIXED_OK"])
        self.assertIn('[[ "$AUTOFIXED_OK" == true ]] && why="$(scripts/cmux-next/generated-autofixable.sh)"', run)
        # The catalog failure (fresh exports fail too) stays red before the autofixed branch.
        self.assertLess(run.index("a catalog failure"), run.index('[[ "$AUTOFIXED_OK" == true ]]'))
        for name in ("Record this pass for the same inputs", "Save the pass"):
            step = next(s for s in jobs["generated-files"]["steps"] if s.get("name") == name)
            self.assertIn("steps.stale.outputs.autofixed != 'true'", step["if"])
        for host in ("swift-test", "daemon-test"):
            verdict = next(s for s in jobs[host]["steps"] if s.get("id") == "generated-files-verdict")
            self.assertIn(gate, verdict["env"]["AUTOFIXED_OK"])
            run = verdict["run"]
            # #58103 moved swift-test's body to a step script (the workflow size budget, moves only).
            moved = re.fullmatch(r"bash -e (scripts/ci/cmux-next-steps/[\w.-]+\.sh)", run.strip())
            if moved:
                run = (ROOT / moved.group(1)).read_text(encoding="utf-8")
            self.assertIn("verdict=autofixed", run)
        shared = jobs["generated-verdict"]["steps"][0]["run"]
        self.assertIn("autofixed)", shared)
        self.assertIn("(autofixed)", shared)

    def test_red_push_runs_name_their_pull_requests(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        attribution = jobs["push-attribution"]
        self.assertIn("failure()", attribution["if"])
        self.assertIn("github.event_name == 'push'", attribution["if"])
        for job_id in ("checks", "generated-files", "generated-verdict", "swift-test", "daemon-test", "release-compile", "cmux-scheme-compile"):
            self.assertIn(job_id, attribution["needs"])

    def test_push_reads_spend_a_cmux_bot_token_not_the_repository_token(self):
        """Push attribution reads git history and a cmux-bot read token; job reuse lookups of a
        feat-cmux-next push or dispatch do too. Never minted on a pull request run, comments stay on
        the workflow token, and a failed mint falls back to it."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        steps = jobs["push-attribution"]["steps"]
        names = [step.get("name") for step in steps]
        fetch = steps[names.index("Fetch the branch's recent commits")]
        self.assertIn("--filter=tree:0", fetch["run"])
        self.assertTrue(fetch["continue-on-error"])
        mint = steps[names.index("Mint the cmux-bot read token")]
        comment = steps[names.index("Comment on the pull requests in the failing range")]
        self.assertLess(names.index("Mint the cmux-bot read token"), names.index("Comment on the pull requests in the failing range"))
        self.assertEqual(comment["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(comment["env"]["GH_READ_TOKEN"], "${{ steps.read-token.outputs.token }}")
        minted = [("push-attribution", mint)]
        # fast-tier stays secret-free (test_fast_tier_reads_next_bucket_publicly_and_never_saves).
        for job_id in ("swift-test", "generated-files", "release-compile", "fast-tier-cargo"):
            job_steps = jobs[job_id]["steps"]
            ids = [step.get("id") for step in job_steps]
            token = job_steps[ids.index("reuse-token")]
            lookup = job_steps[ids.index("reuse")]
            self.assertLess(ids.index("reuse-token"), ids.index("reuse"))
            self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", token["if"])
            self.assertEqual(token["with"]["permission-actions"], "read")
            self.assertEqual(lookup["env"]["GH_TOKEN"], "${{ steps.reuse-token.outputs.token || github.token }}")
            minted.append((job_id, token))
        for job_id, step in minted:
            with self.subTest(job=job_id):
                self.assertIn("github.event_name != 'pull_request'", step["if"])
                self.assertTrue(step["continue-on-error"])
                if "app-id" in step["with"]:
                    self.assertEqual(step["with"]["app-id"], "${{ vars.CMUX_BOT_APP_ID }}")
                else:
                    self.assertEqual(step["with"]["client-id"], "${{ vars.CMUX_BOT_CLIENT_ID }}")
                self.assertFalse(any(key.startswith("permission-") and value == "write"
                                     for key, value in step["with"].items()))

    def test_push_head_preflight_gates_macos_jobs(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        preflight = jobs["push-head-preflight"]
        # tip-swift-admission runs first since cmux#73232; the head check is the step with id `head`.
        head = next(step for step in preflight["steps"] if step.get("id") == "head")
        self.assertIn("github.sha", head["env"]["SHA"])
        # A started feat-cmux-next push run finishes (#74900): the step no longer looks up a newer head.
        self.assertNotIn("ls-remote", head["run"])
        self.assertIn("current", preflight["outputs"])
        for job_id in ("macos-placement", "swift-test", "daemon-test", "generated-files", "release-compile", "cmux-scheme-compile"):
            job = jobs[job_id]
            needs = job["needs"] if isinstance(job["needs"], list) else [job["needs"]]
            with self.subTest(job=job_id):
                self.assertIn("push-head-preflight", needs)
                self.assertIn("(github.event_name == 'pull_request' || needs.push-head-preflight.outputs.current == 'true')", job["if"])
        # Superseded pushes skip before queueing; a started compile has its own
        # run group so a newer push cannot evict it.
        self.assertNotIn("|| github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next')",
                         jobs["release-compile"]["if"])
        self.assertIn("(github.event_name == 'pull_request' || needs.push-head-preflight.outputs.current == 'true')", jobs["release-compile"]["if"])

    def test_push_head_preflight_takes_no_runner_on_a_pull_request(self):
        """Its step only asks about a feat-cmux-next push; a pull request skips it and dependents take a pull request as current."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        condition = jobs["push-head-preflight"]["if"]
        self.assertIn("github.event_name != 'pull_request'", condition)
        current = "(github.event_name == 'pull_request' || needs.push-head-preflight.outputs.current == 'true')"
        for job_id, job in jobs.items():
            needs = job.get("needs", [])
            needs = needs if isinstance(needs, list) else [needs]
            text = str(job.get("if", "")).replace(current, "")
            with self.subTest(job=job_id):
                if "push-head-preflight" in needs:
                    self.assertNotIn("push-head-preflight.outputs.current", text)

    def test_bot_attempt_three_drops_stale_owned_pool_placement(self):
        """The rescue's attempts (2 on) must use the Blacksmith fallback instead of a stale mini label."""
        text = inline_steps(WORKFLOW.read_text(encoding="utf-8"))
        stale = "(github.run_attempt <= 3 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)) && needs.macos-placement.outputs."
        self.assertNotIn(stale, text)
        jobs = load_yaml(text)["jobs"]
        # Discover consumers from the placement outputs, independently of the guard,
        # so adding a routed job needs no count update and deleting a guard still fails.
        placement = re.compile(r"needs\.macos-placement\.outputs\.(?:runner|session_runner|gui_runner)\b")
        routes = {name: job for name, job in jobs.items()
                  if (route_text := runs_on_text(job)) is None or placement.search(route_text)}
        self.assertIn("release-compile", routes)
        for name, job in routes.items():
            expression = one_runs_on(job)
            if "CMUX_NEXT_RUNNER" in job_env(job):
                with self.subTest(job=name, field="CMUX_NEXT_RUNNER"):
                    self.assertEqual(job_env(job)["CMUX_NEXT_RUNNER"], label_copy(expression))
            for event in ("pull_request", "workflow_dispatch"):
                for attempt, actor, expected in (
                    (1, "github-actions[bot]", "stale-owned-label"),
                    (2, "github-actions[bot]", "blacksmith-6vcpu-macos-26"),
                    (3, "github-actions[bot]", "blacksmith-6vcpu-macos-26"),
                    (3, "someone", "stale-owned-label"),
                ):
                    context = {
                        "github.repository_owner": "manaflow-ai",
                        "github.repository": "manaflow-ai/cmux",
                        "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                        "github.event_name": event,
                        "github.run_attempt": attempt,
                        "github.triggering_actor": actor,
                        "needs.macos-placement.outputs.runner": "stale-owned-label",
                        "needs.macos-placement.outputs.session_runner": "stale-owned-label",
                        "needs.macos-placement.outputs.gui_runner": "stale-owned-label",
                        "needs.macos-placement.outputs.placed_attempt": "1",
                        "needs.macos-placement.outputs.retry_runner": "blacksmith-6vcpu-macos-26",
                        "needs.macos-placement.outputs.retry_jobs": " fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files ",
                        "vars.CI_PR_POOL_OWNED": "1",
                    }
                    # GUI/session routes need a fresh reading on human reruns too. Discover the role
                    # consumer from the expression, so this also covers a newly added job.
                    routed_role = "needs.macos-placement.outputs.gui_runner" in expression
                    # A complete PR cascade can precede the unchanged push/display route.
                    # Count owned allocation only in alternatives active for this event.
                    from test_ci_runs_on_fallback import EXPRESSION, flat_alternatives, conjuncts, separate_pr_cascade
                    # The route helper still recognizes the old literal labels. Normalize the
                    # declared pool references only for this structural classification; evaluate
                    # the actual expression below so the assertion remains pool-backed.
                    normalized = re.sub(
                        r"fromJSON\(vars\.RUNNER_POOLS\)\.macos_26_large",
                        "'blacksmith-12vcpu-macos-26'",
                        expression,
                    )
                    normalized = re.sub(
                        r"fromJSON\(vars\.RUNNER_POOLS\)\.macos_26",
                        "'blacksmith-6vcpu-macos-26'",
                        normalized,
                    )
                    alternatives = flat_alternatives(EXPRESSION.findall(normalized)[0])
                    allocated_side = any(
                        "outputs.owned_jobs" in part
                        and (event == "pull_request" or "github.event_name == 'pull_request'" not in conjuncts(part))
                        for part in alternatives
                    )
                    if event == "pull_request" and any(separate_pr_cascade(part) for part in alternatives):
                        # This fixture has a current retry allocation only on attempt 1.
                        wanted = "blacksmith-6vcpu-macos-26" if attempt == 1 else "glaeda-side-std-xcode-26.6"
                    else:
                        wanted = "blacksmith-6vcpu-macos-26" if allocated_side or attempt > 1 and routed_role else expected
                    with self.subTest(job=name, event=event, attempt=attempt, actor=actor):
                        if attempt > 1:
                            # placed_attempt is 1: a carried reading, whoever re-ran. Its owned labels are as
                            # stale as its slots, so no re-run waits on one (cmux#38484's run 42728317341;
                            # test_ci_next_macos_cascade.CarriedPlacement covers every combination).
                            label = evaluate(expression, context)
                            self.assertNotEqual(label, "stale-owned-label")
                            self.assertFalse(str(label).startswith("glaeda-"), label)
                        else:
                            self.assertEqual(evaluate(expression, context), wanted)
        # 7242a82b4a8 (#24763): the rescue re-admits a queued run, a free owned Mac first, then Blacksmith.
        # The workflow's comments moved to its notes file; the workflow points at the note that says it,
        # as a bare note-N (#54404: the header's note-411 names the notes file for bare notes).
        self.assertIn("a bare note-N is a note there too", text)
        self.assertIn("\n# Why: note-553\njobs:\n", text)
        note = (ROOT / "docs/ci/cmux-next-workflow-notes.md").read_text(encoding="utf-8").split("## note-553\n", 1)[1]
        note = " ".join(note.split("\n## ", 1)[0].split())
        self.assertIn("The rescue re-admits a queued run after the five-minute queue alarm: placement first uses a free "
                      "owned GUI/session Mac, then the workflow's Blacksmith macOS route.", note)
        self.assertIn("Bot attempt 2 and later drop the stale placement output and re-admits it through the same "
                      "fast-checks/owned-Mac/Blacksmith order", note)

    def test_owned_pool_guard_accepts_an_added_guarded_job(self):
        """A new correctly routed job cannot break the rescue guard's coverage check."""
        import textwrap
        from unittest.mock import patch

        text = inline_steps(WORKFLOW.read_text(encoding="utf-8"))
        job = load_yaml(text)["jobs"]["swift-test"]
        added = text + "\n" + textwrap.indent(yaml.safe_dump({"added-guarded-job": job}, width=100000), "  ")
        self.assertIn("added-guarded-job", load_yaml(added)["jobs"])
        with tempfile.TemporaryDirectory() as directory:
            workflow = Path(directory) / "cmux-next.yml"
            workflow.write_text(added, encoding="utf-8")
            with patch.object(sys.modules[__name__], "WORKFLOW", workflow):
                self.test_bot_attempt_three_drops_stale_owned_pool_placement()

    def test_current_feat_push_still_requests_nightly_next(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        nightly = jobs["request-nightly-next"]
        # Main's promote-nightly-next refuses a head whose push run has no successful
        # "cmux-next Release compile (Xcode 26)" job. Requested after the Linux checks alone, it
        # ran about 10 minutes before that job finished and refused every head from 00:12Z to
        # 15:00Z on 2026-10-07 (run 37638104609). The request waits for that job and nothing
        # else, so an unrelated red never holds the promotion.
        self.assertEqual(nightly["needs"], "release-compile")
        self.assertEqual(jobs["release-compile"]["name"], "cmux-next Release compile (Xcode 26)")
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", nightly["if"])
        self.assertIn("needs.release-compile.result == 'success'", nightly["if"])
        self.assertNotIn("needs.checks", nightly["if"])
        # A push run keeps a group of its own and is never cancelled by the workflow group.
        concurrency = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["concurrency"]
        push = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next", "github.run_id": "7"}
        self.assertEqual(evaluate(concurrency["group"], push), "cmux-next-7")
        self.assertFalse(evaluate(concurrency["cancel-in-progress"], push))

    def test_every_green_feat_push_promotes_without_a_debounce(self):
        """nightly-next rolls forward to every green head. Promotions are never dropped by a
        time window; nightly.yml's own concurrency group coalesces them: the running build
        finishes and only the newest pending one runs next."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        run = "\n".join(step.get("run", "") for step in jobs["request-nightly-next"]["steps"])
        self.assertIn("scripts/cmux-next/request-nightly-next.sh", run)
        # Behavior (requests only a green commit with a published tree) is covered by
        # scripts/cmux-next/tests/request-nightly-next.test.sh.
        script = (WORKFLOW.parents[2] / "scripts/cmux-next/request-nightly-next.sh").read_text(encoding="utf-8")
        self.assertIn("-f promote_nightly_next_sha=", script)
        self.assertNotIn("promote_nightly_next_debounce=true", script)
        nightly = load_yaml((WORKFLOW.parent / "nightly.yml").read_text(encoding="utf-8"))
        group = nightly["concurrency"]["group"]
        self.assertIn("github.ref_name == 'main' && 'nightly-shared' || github.ref_name", group)
        self.assertIs(nightly["concurrency"]["cancel-in-progress"], False)

    def test_dispatch_runs_every_tier_on_any_ref(self):
        # A dispatch on a pull request's own branch runs the macOS tiers, as one on
        # feat-cmux-next or a next-batch/* branch does (#22303): no job, and no step,
        # skips a dispatch for its ref.
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        for name, job in jobs.items():
            conditions = [str(job.get("if", ""))] + [str(step.get("if", "")) for step in job.get("steps", [])]
            with self.subTest(job=name):
                for condition in conditions:
                    self.assertNotIn("startsWith(github.ref, 'refs/heads/next-batch/')", condition)
        # Nightly promotion and the dogfood artifact stay feat-cmux-next pushes only.
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", jobs["request-nightly-next"]["if"])
        self.assertNotIn("next-batch", jobs["request-nightly-next"]["if"])
        self.assertNotIn("next-batch", jobs["request-cmux-next-dev-publish"]["if"])

    def test_preflights_look_up_no_newer_head(self):
        """A feat-cmux-next push run is never superseded by a newer head (#74900, #76246), so neither
        preflight asks the remote for the branch's head."""
        for filename, job_id, step_id in (("cmux-next.yml", "push-head-preflight", "head"),
                                          ("cmux-tui-artifacts.yml", "tree-preflight", "inspect")):
            document = load_yaml((WORKFLOW.parent / filename).read_text())
            script = preflight_step(document, job_id, step_id)["run"]
            with self.subTest(workflow=filename):
                # cmux-tui-artifacts.yml still uses ls-remote strictly inside the rc/* guard to refuse an RC cut directly at feat-cmux-next tip.
                checked = re.sub(
                    r'if \[\[ "\$REF" == refs/heads/rc/\* \]\]; then.*?\n  fi',
                    "",
                    script,
                    flags=re.DOTALL,
                ) if filename == "cmux-tui-artifacts.yml" else script
                self.assertNotIn("ls-remote", checked)

    def test_tree_fetch_uses_git_https_basic_auth_and_a_timeout(self):
        document = load_yaml((WORKFLOW.parent / "cmux-tui-artifacts.yml").read_text())
        script = preflight_step(document, "tree-preflight", "inspect")["run"]
        self.assertIn("Authorization: Basic", script)
        self.assertIn("x-access-token:%s", script)
        self.assertRegex(script, r"timeout --kill-after=\d+ \"\$1\" bash -c '\n\s+git ")
        self.assertNotIn("Authorization: Bearer", script)


class SwiftCanaryFleetCoverage(unittest.TestCase):
    """The fleet's app check vouches only for targets the app executable links."""

    def test_targets_outside_the_app_go_to_the_mac_canary(self):
        graph = json.loads((ROOT / "Packages/macOS/CmuxNext/ci-target-graph.json").read_text(encoding="utf-8"))
        targets = graph["targets"]
        seen, stack = set(), ["CmuxNextApp"]
        while stack:
            name = stack.pop()
            if name in seen or name not in targets:
                continue
            seen.add(name)
            stack.extend(targets[name]["targets"])
        self.assertIn("CmuxNextApp", seen)
        # Libraries under Tests/ (Tests/Support/CmuxNextTestExitTrace, #23658)
        # and source-only test support targets are not production. Only the
        # base autofix rewrites the graph, so a pull request that deletes a
        # target still sees it there: a target whose sources are gone is gone.
        outside = {
            n for n, v in targets.items()
            if v["kind"] in {"regular", "executable"} and n not in seen
            and not (v["path"] or "").startswith("Packages/macOS/CmuxNext/Tests/")
            and not n.endswith("TestSupport")
            and (ROOT / (v["path"] or "")).is_dir()
        }
        step = next(s for s in load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["swift-canary-fleet"]["steps"]
                    if s.get("id") == "check")
        listed = set(re.search(r"^\s*([A-Za-z|]+)\)\n\s*echo \"::notice", step["run"], re.M).group(1).split("|"))
        self.assertEqual(listed, outside, "update the swift-canary-fleet target list to the production targets CmuxNextApp does not reach")
        # It reads the controller's compile; this cmux-linux runner compiles nothing (note-canary-linux-read).
        self.assertNotIn("compile-check", step["run"])
        self.assertIn("fleet_compile_result.py", step["run"])

    def test_a_pull_request_canary_compiles_its_pinned_head_in_debug(self):
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["swift-canary-fleet"]
        step = next(s for s in job["steps"] if s.get("id") == "check")
        self.assertEqual(step["env"]["REF"], "${{ github.event_name == 'pull_request' && github.event.pull_request.head.sha || github.sha }}")
        self.assertNotIn("compile-check", step["run"])
        # A pull request reads its head's Debug app check (note-557); a push reads the tip check
        # (note-canary-linux-read) and its no-verdict case prints the `mac fallback` warning.
        # The comments moved to the notes doc (#54404): the push read is what follows the pull request block.
        start = step["run"].index('if [[ -n "${PR:-}" ]]; then')
        end = step["run"].index("\nfi\n", start) + 4
        push = step["run"][end:]
        self.assertIn('fleet_compile_result.py --sha "$REF" --repo "$GITHUB_REPOSITORY" --wait', push)
        self.assertIn("::warning title=mac fallback::", push)
        pr = step["run"][start:end]
        self.assertIn('--pr "$PR" --phase app-debug', pr)
        self.assertNotIn("compile-check", pr)
        self.assertIn("exit 0", pr)  # any non-pass leaves the Mac canary to run


def run_step(script: str, env: dict, timeout: float) -> subprocess.CompletedProcess:
    """Run a workflow step's shell with tests/step_process.py: no stdin, its own group, killed whole.

    subprocess.run's timeout kills only bash: its cmux_tui_tree_key.py child lived on, and once
    the temporary directory with the fake git was removed its git calls reached the real
    checkout and lazy-fetched placeholder objects for 19+ minutes (cosmic-gray, 2026-10-20).
    """
    return step_process.run_step(["bash", "-c", script], env=env, timeout=timeout)


class TreeKeyMktreeIsBounded(unittest.TestCase):
    """cmux_tui_tree_key.py writes its trees through one `git mktree --batch` and reads each answer. A git
    that never answers (the preflight fake read stdin to its end, #52808) held every preflight test for its
    60 s timeout: one deadline now bounds the batch, and the key fails instead of waiting."""

    def test_a_mktree_that_never_answers_fails_the_key_at_its_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            git = root / "git"
            git.write_text("""#!/bin/bash
case "$*" in
  *cat-file*) exit 0 ;;
  *" show "*) printf 'blob Cargo.toml\\n' ;;
  *ls-tree*) printf '100644 blob %040d\\tCargo.toml\\0' 1 ;;
  *mktree*) cat >/dev/null ;;
  *) exit 1 ;;
esac
""")
            git.chmod(0o755)
            # The key script in its own process, its git timeout cut to 1 s: a regression fails at the
            # subprocess timeout below instead of hanging the file.
            probe = """
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tree_key", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.GIT_TIMEOUT_SECONDS = 1
try:
    module.tree_key("a" * 40)
except RuntimeError as error:
    print(error)
"""
            env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}"}
            started = time.monotonic()
            result = subprocess.run([sys.executable, "-c", probe, str(ROOT / "scripts/ci/cmux_tui_tree_key.py")],
                                    env=env, capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
            self.assertIn("mktree --batch wrote no tree", result.stdout, result.stderr)
            self.assertLess(time.monotonic() - started, 10)


class StepRunnerLeavesNoChild(unittest.TestCase):
    def test_a_timed_out_step_takes_its_children_with_it(self):
        with tempfile.TemporaryDirectory() as directory:
            pid_file = Path(directory) / "child"
            # On a busy runner bash may not have started the child yet when the step's timeout ends it
            # (run 51898948229): only then is the step run again, with more time.
            for seconds in (1, 5, 20):
                with self.assertRaises(subprocess.TimeoutExpired):
                    run_step(f"sleep 60 & echo $! > {pid_file}.tmp; mv {pid_file}.tmp {pid_file}; wait", dict(os.environ),
                             timeout=seconds)
                if pid_file.exists():
                    break
            child = int(pid_file.read_text())
        # A killed child is gone once it has exited (a zombie its new parent has not reaped yet counts).
        if process_gone.died(child, within=2):
            return
        os.kill(child, signal.SIGKILL)
        self.fail(f"step child {child} outlived the timed-out step")

    def test_a_killed_test_process_takes_the_step_with_it(self):
        """pytest killed by `timeout` runs no finally: the step's group must still die (it lived 18 h)."""
        with tempfile.TemporaryDirectory() as directory:
            pid_file = Path(directory) / "child"
            runner = subprocess.Popen(
                [sys.executable, "-c", "import os, sys; sys.path.insert(0, sys.argv[1]); import step_process; "
                 "step_process.run_step(['bash', '-c', sys.argv[2]], env=dict(os.environ), timeout=60)",
                 str(ROOT / "tests"), f"sleep 60 & echo $! > {pid_file}.tmp; mv {pid_file}.tmp {pid_file}; cat"],
                stdin=subprocess.DEVNULL)
            try:
                deadline = time.monotonic() + 10
                while not pid_file.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(pid_file.exists(), "the step never started")
                child = int(pid_file.read_text())
            finally:
                runner.kill()
                runner.wait()
        if process_gone.died(child, within=5):
            return
        os.kill(child, signal.SIGKILL)
        self.fail(f"step child {child} outlived the killed test process")


def preflight_step(document, job_id, step_id):
    """The preflight step by id: steps after it (tree-preflight's owner observation, #30221) do not move it."""
    steps = [step for step in document["jobs"][job_id]["steps"] if step.get("id") == step_id]
    assert len(steps) == 1, f"{job_id} has {len(steps)} steps with id {step_id!r}"
    return steps[0]


class PushPreflightBehavior(unittest.TestCase):
    """Execute the workflow shell with bounded fake network and git responses."""

    def run_preflight(self, *, artifacts=False, event="push", ref="refs/heads/feat-cmux-next",
                      remote="a" * 40, remote_tree_key="0" * 39 + "2", published=False,
                      missing="", malformed=False, fork=False):
        filename = "cmux-tui-artifacts.yml" if artifacts else "cmux-next.yml"
        workflow = load_yaml((WORKFLOW.parent / filename).read_text())
        job_id, step_id = ("tree-preflight", "inspect") if artifacts else ("push-head-preflight", "head")
        script = preflight_step(workflow, job_id, step_id)["run"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            git = root / "git"
            git.write_text('''#!/bin/bash
case "$*" in
  *ls-remote*) [[ -z "$REMOTE_SHA" ]] && exit 1; printf '%s\\trefs/heads/feat-cmux-next\\n' "$REMOTE_SHA" ;;
  # cmux_tui_tree_key.py keys a revision by its own inputs list (#57274): `git show REV:LIST`. Without this
  # answer it fell to the ls-tree branch, "fetched" the list blob (touching the remote-fetch marker) and read
  # an empty list, so every key failed with "empty cmux-tui tree input directory ()".
  *" show "*:scripts/cmux-next/cmux-tui-tree-inputs.txt) printf 'blob Cargo.toml\\n' ;;
  *fetch*) touch "$REMOTE_FETCH_MARKER" ;;
  *diff*) exit 0 ;;
  *cat-file*) exit 0 ;;
  *ls-tree*) printf '100644 blob %040d\\tCargo.toml\\0' 1 ;;
  *rev-parse*) printf '%040d\\n' 1 ;;
  *mktree*)
    # cmux_tui_tree_key.py keeps `git mktree --batch` open and reads one tree id per tree (a
    # blank line ends one), so reading stdin to EOF here deadlocked it. The key is the last tree.
    if [[ -e "$REMOTE_FETCH_MARKER" ]]; then tree="$REMOTE_TREE_KEY"; else tree="$(printf '%040d' 2)"; fi
    if [[ "$*" != *--batch* ]]; then cat >/dev/null; printf '%s\\n' "$tree"; exit 0; fi
    while IFS= read -r line; do [[ -z "$line" ]] && printf '%s\\n' "$tree"; done; exit 0 ;;
  *) exit 1 ;;
esac
''')
            git.chmod(0o755)
            curl = root / "curl"
            curl.write_text('''#!/bin/bash
[[ "$PUBLISHED" == true ]] || exit 22
for arg in "$@"; do
  [[ "$arg" == https://* ]] && url="$arg"
done
[[ -z "$MISSING" || "$url" != *"$MISSING"* ]] || exit 22

if [[ "$url" == *completion.json* ]]; then
  args=("$@")
  for ((index=0; index<${#args[@]}; index++)); do
    arg="${args[index]}"
    if [[ "$arg" == -o ]]; then
      outfile="${args[index + 1]}"
      cat > "$outfile" <<'JSON'
{"key":"0000000000000000000000000000000000000002","binaries":{"cmux-tui-aarch64-apple-darwin":"0000000000000000000000000000000000000000000000000000000000000000","cmux-tui-app-host-aarch64-apple-darwin":"0000000000000000000000000000000000000000000000000000000000000000","cmux-tui-cloud-server-aarch64-apple-darwin":"0000000000000000000000000000000000000000000000000000000000000000"}}
JSON
      exit 0
    fi
  done
  exit 1
fi

[[ "$MALFORMED" != true ]] || { printf 'bad checksum\\n'; exit 0; }
printf '%064d  cmux-tui-aarch64-apple-darwin\\n' 3
''')
            curl.chmod(0o755)
            output = root / "output"
            env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                   "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": str(root), "EVENT_NAME": event, "REF": ref,
                   "SHA": "a" * 40, "SOURCE_COMMIT": "a" * 40,
                   "REMOTE_SHA": remote, "PUBLISHED": str(published).lower(),
                   "REMOTE_TREE_KEY": remote_tree_key, "REMOTE_FETCH_MARKER": str(root / "remote-fetched"),
                   "MISSING": missing, "MALFORMED": str(malformed).lower(),
                   # needs.postmerge-batch.outputs.run (#67588): "true" unless a taken batch window covers the push.
                   "POSTMERGE_BATCH_RUN": "true",
                   # steps.tip-swift-admission.outputs.covered (#73232): empty unless the tip admission covered Swift.
                   "SWIFT_TIP_COVERED": "",
                   "HEAD_REPOSITORY": "outside/fork" if fork else "manaflow-ai/cmux",
                   "REPOSITORY": "manaflow-ai/cmux", "SERVER_URL": "https://github.com",
                   "GH_TOKEN": "fixture", "RUN_ID": "123", "API_URL": "https://api.github.com"}
            # The tree-claim authority needs a job OIDC token; without one it exits 3 and the
            # preflight falls back to the run-list election (fake curl answers it).
            env.pop("ACTIONS_ID_TOKEN_REQUEST_URL", None)
            env.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", None)
            # A hang guard, not a speed bound: two tree keys take more than 5 s on a loaded Mac mini, and
            # a step takes under 3 s here. A fake that never answers fails in 30 s, not 60 (#52808's
            # `mktree --batch` hung 13 of these at 60 s each).
            result = run_step(script, env, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_current_push_keeps_native_compile(self):
        self.assertEqual(self.run_preflight()["current"], "true")

    def test_a_newer_head_does_not_supersede_a_push(self):
        # Leo: "stop superseding a push just because it is outdated" (#74900).
        self.assertEqual(self.run_preflight(remote="b" * 40)["current"], "true")

    def test_ref_lookup_failure_keeps_current_compile_enabled(self):
        self.assertEqual(self.run_preflight(remote="")["current"], "true")

    def test_pr_and_dispatch_are_never_superseded(self):
        for event in ("pull_request", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assertEqual(self.run_preflight(event=event, remote="b" * 40)["current"], "true")

    def test_published_tree_skips_mac_build_and_daemon_tests(self):
        output = self.run_preflight(artifacts=True, published=True)
        self.assertEqual(output["tree_ready"], "true")
        self.assertEqual(output["run_macos"], "false")

    def test_partial_tree_requires_companion_repair(self):
        for missing in ("app-host", "cloud-server", "app-host-aarch64-apple-darwin?", "cloud-server-aarch64-apple-darwin?"):
            with self.subTest(missing=missing):
                output = self.run_preflight(artifacts=True, published=True, missing=missing)
                self.assertEqual(output["tree_ready"], "false")
                self.assertEqual(output["run_macos"], "true")

    def test_malformed_tree_checksum_requires_repair(self):
        output = self.run_preflight(artifacts=True, published=True, malformed=True)
        self.assertEqual(output["tree_ready"], "false")
        self.assertEqual(output["run_macos"], "true")

    def test_new_tree_schedules_mac_build_and_daemon_tests(self):
        self.assertEqual(self.run_preflight(artifacts=True)["run_macos"], "true")

    def test_same_tree_superseded_push_keeps_missing_tree_build(self):
        output = self.run_preflight(artifacts=True, remote="b" * 40)
        self.assertEqual(output["run_macos"], "true")
        self.assertEqual(output["superseded"], "false")

    def test_a_newer_head_skips_a_complete_tree_build_without_superseding(self):
        output = self.run_preflight(artifacts=True, remote="b" * 40, published=True)
        self.assertEqual(output["run_macos"], "false")
        self.assertEqual(output["superseded"], "false")

    def test_distinct_tree_superseded_push_keeps_missing_tree_build(self):
        output = self.run_preflight(artifacts=True, remote="b" * 40, remote_tree_key="3" * 40)
        self.assertEqual(output["run_macos"], "true")
        self.assertEqual(output["superseded"], "false")

    def test_main_keeps_commit_and_latest_publication(self):
        self.assertEqual(self.run_preflight(artifacts=True, ref="refs/heads/main",
                                            published=True)["run_macos"], "true")

    def test_manual_republish_keeps_commit_artifacts_enabled(self):
        self.assertEqual(self.run_preflight(artifacts=True, event="workflow_dispatch",
                                            ref="refs/heads/cmux-tui-pin-repair",
                                            published=True)["run_macos"], "true")

    def test_pin_push_keeps_commit_artifacts_enabled(self):
        # A pin push of a published tree whose commit's binaries are missing
        # still builds them (only a true duplicate is skipped, cx-urd.26).
        self.assertEqual(self.run_preflight(artifacts=True, ref="refs/heads/cmux-tui-pin-repair",
                                            published=True, missing="/manifest.json")["run_macos"], "true")


RESET_STALE_SUBMODULES = "scripts/ci/reset-stale-submodules.sh"


# The Blacksmith outage failover reads a variable but only ever picks another Blacksmith size.
OVERFLOW_FAILOVER = re.compile(
    r"vars\.CI_CLOUD_OVERFLOW_SAVED && (?:'blacksmith-\d+vcpu-ubuntu-2404'|fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+) \|\| "
)


def can_run_on_owned_runner(job: dict) -> bool:
    """A runs-on that reads a repository variable or a job output can resolve to a mini (glaeda-*)."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        return True  # a matrix value nothing resolves may name a mini
    for runs_on in cells:  # each matrix cell (`${{ matrix.runner }}` read as its values)
        runs_on = unwrap_fork_pool_reads(runs_on)
        # The fork pull request arm (scripts/ci/one_linux_label.py) names a hosted or Blacksmith label, never a mini.
        runs_on = runs_on.replace("'ubuntu-24.04'", "")
        runs_on = OVERFLOW_FAILOVER.sub("", runs_on)
        # The repair switch picks the ephemeral GCP repair JIT (cmux-need-secret-repair) or the Linux pool, never a mini.
        runs_on = runs_on.replace("vars.CI_REPAIR_SKIP_FLEET != '1'", "")
        runs_on = re.sub(r"fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+", "", runs_on)
        # The Linux overflow switch picks a hosted overflow label (Blacksmith, Namespace) or cmux-linux, never a mini.
        runs_on = LINUX_OVERFLOW_SWITCH.sub("|| 'cmux-linux' }}", runs_on)
        # A variable compared to a literal picks an arm, never a label; a fork run gets no variables.
        runs_on = re.sub(r"vars\.[A-Za-z0-9_]+ [!=]= '[^']*'|vars\.CI_FORK_LINUX_RUNNER", "", runs_on)
        if "vars." in runs_on or "outputs.mini_runner" in runs_on:
            return True
    return False


# A side checkout of the base's pool-token helper (cmux-infra's tests/test_ci_infra_overlay_steps.py keeps the same set).
AUXILIARY_CHECKOUTS = {".ci-pool-mint"}


class ReusedWorkspaceSubmodules(unittest.TestCase):
    """A reused mini workspace keeps the previous job's submodule checkouts.

    actions/checkout with `submodules: false` moves the superproject but leaves
    ghostty at the last branch's commit, so pin-cmux-tui.sh fetch saw ` M ghostty`
    and refused the checkout (run 37198483749). Every such checkout on a job
    that can run on a mini is followed at once by the reset step.
    """

    CHECKOUT_FAILED = "steps.checkout.outcome == 'failure'"
    # RFD 0284: the reset script is scripts/ci, so cmux-infra's ci-stable copy is laid over the checkout first
    # (.github/actions/ci-infra-lay). The lay only writes into scripts/ci and touches no submodule.
    LAY = "Lay ci-stable scripts/ci (RFD 0284)"

    def is_lay(self, step: dict) -> bool:
        # The artifact download, or .github/actions/ci-infra-lay laying ci-stable in the job itself (RFD 0284).
        return (step.get("name") == self.LAY
                and (str(step.get("uses", "")).startswith("actions/download-artifact@")
                     or step.get("uses") == "./.github/actions/ci-infra-lay")
                and (step.get("with") or {}).get("path") == "scripts/ci")

    def is_clean_before_lay(self, step: dict) -> bool:
        """`git clean -ffd` alone: it drops untracked leftovers before the lay and touches no submodule."""
        return str(step.get("run", "")).strip() == "git clean -ffd"

    def is_side_checkout(self, step: dict) -> bool:
        """A sparse checkout of a few files into its own directory (the CI pool mint's .ci-pool-mint, #81195) is a
        separate repository: it never moves the workspace's superproject or its submodules, so no reset follows it."""
        with_ = step.get("with") or {}
        path = str(with_.get("path") or "").strip().strip("/")
        return (path not in ("", ".") and bool(str(with_.get("sparse-checkout") or "").strip())
                and "submodules" not in with_)

    def on_failed_checkout(self, step: dict) -> bool:
        """A step of the failed checkout's retry: its condition is the failure, or the failure and more
        (#58337: release-compile re-borrows the host's git mirror on a glaeda runner before the retry)."""
        condition = str(step.get("if", ""))
        return condition == self.CHECKOUT_FAILED or condition.startswith("${{ " + self.CHECKOUT_FAILED + " && ")

    def test_every_submodule_free_checkout_on_an_owned_runner_resets_submodules(self):
        jobs = next_jobs()
        checked = []
        for job_id, job in jobs.items():
            if not can_run_on_owned_runner(job):
                continue
            job_steps = job.get("steps", [])
            for index, step in enumerate(job_steps):
                if not str(step.get("uses", "")).startswith("actions/checkout@"):
                    continue
                if str(step.get("with", {}).get("submodules", False)).lower() in ("true", "recursive"):
                    continue
                # The CI pool token helper (cmux#81195) is a sparse checkout of three scripts into its own directory,
                # not the workspace root: it holds no submodule, so no reset follows it
                # (tests/test_ci_infra_overlay_steps.py AUXILIARY_CHECKOUTS).
                if str((step.get("with") or {}).get("path", "")).rstrip("/") in AUXILIARY_CHECKOUTS:
                    continue
                # A failed checkout's retry pair (tests/test_cmux_next_checkout_retry.py)
                # sits between the checkout and the reset, which follows either way.
                if self.on_failed_checkout(step) or self.is_side_checkout(step):
                    continue
                checked.append(job_id)
                with self.subTest(job=job_id):
                    after = index + 1
                    while after < len(job_steps) and self.on_failed_checkout(job_steps[after]):
                        after += 1
                    # A workspace clean goes before the lay, never after it (tests/test_ci_overlay_not_cleaned.py).
                    if (after + 1 < len(job_steps) and self.is_clean_before_lay(job_steps[after])
                            and self.is_lay(job_steps[after + 1])):
                        after += 1
                    if after < len(job_steps) and self.is_lay(job_steps[after]):
                        after += 1
                    following = job_steps[after] if after < len(job_steps) else {}
                    self.assertIn(RESET_STALE_SUBMODULES, following.get("run", ""),
                                  "the step after checkout must drop stale submodule checkouts")
        # checks, path_route, the nightly-next requests and the web bundles take the one Linux label (cmux-linux)
        # now and never land on a mini. daemon-test-fleet, dev-release-fleet and swift-test-fleet name the frozen
        # gateway label since cmux#68646 (no variable picks it), and release-compile-fleet since cmux#70823, so no
        # mini's reused workspace reaches them either, nor fast-tier-mac-fleet since its picker went
        # (2026-12-05-fast-tier-grant-label.md).
        self.assertEqual(sorted(checked), ["cmux-scheme-compile", "daemon-test", "dev-landing-compile",
                                           "fast-tier", "generated-files",
                                           "release-compile", "swift-canary", "swift-test"])



def looks_once(step: dict) -> bool:
    """A step whose tree fetch looks once and never waits: its env and its own script say
    CMUX_TUI_TREE_WAIT_SECONDS=0, so a missing tree costs one request, never a wait."""
    return (str((step.get("env") or {}).get("CMUX_TUI_TREE_WAIT_SECONDS")) == "0"
            and "export CMUX_TUI_TREE_WAIT_SECONDS=0\n" in step.get("run", ""))


class SupersededCommitIsNotRed(unittest.TestCase):
    """A superseded commit's cmux-next run skips the jobs that need its tree.

    Queued cmux-tui artifacts runs of an older branch head are superseded by
    design, so that commit's same-tree cmux-tui is never published. Path
    routing's probe (pin-cmux-tui.sh probe, covered by
    scripts/cmux-next/tests/pin-cmux-tui-probe.test.sh) reports
    tree_state=superseded, and every job that fetches the tree runs only on
    tree_state=ready: skipped, not failed. A tree that nothing will publish is
    red in same-tree-cmux-tui.
    """

    def jobs(self) -> dict:
        return next_jobs()

    def test_every_tree_fetching_job_runs_only_on_a_ready_tree(self):
        fetching = {
            name: job for name, job in self.jobs().items()
            if any("pin-cmux-tui.sh fetch" in step.get("run", "") and not looks_once(step)
                   for step in job.get("steps", []))
        }
        # The landing compile's placement probes the tree itself (dev-landing-place).
        landing = fetching.pop("dev-landing-compile")
        self.assertIn("needs.dev-landing-place.outputs.tree_state == 'ready'", " ".join(landing["if"].split()))
        self.assertEqual(sorted(fetching), sorted(TREE_JOBS))
        for name, job in fetching.items():
            with self.subTest(job=name):
                condition = " ".join(job["if"].split())
                self.assertIn("needs.path_route.outputs.tree_state == 'ready'", condition)
                self.assertIn("path_route", job["needs"])

class SameTreeIsAnEvent(unittest.TestCase):
    """No runner waits for the same-tree cmux-tui.

    The old gate job polled the CDN on a Blacksmith runner for up to 45
    minutes (10,934 job-minutes on 2026-10-06). Now path routing probes once:
    a published tree runs the tree jobs in the same run; an unpublished one
    leaves a marker artifact, and the cmux-tui artifacts run that publishes
    the key dispatches cmux-next's same-tree mode (cmux_next_tree_notify.py).
    """

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    def test_no_step_polls_for_the_tree(self):
        for name, job in self.jobs().items():
            for step in job.get("steps", []):
                run = step.get("run", "")
                with self.subTest(job=name, step=step.get("name")):
                    self.assertNotIn("pin-cmux-tui.sh wait", run)
                    if "pin-cmux-tui.sh fetch" in run:
                        # The tree is published before a tree job starts: a download, not a wait.
                        self.assertLessEqual(int(step["env"]["CMUX_TUI_TREE_WAIT_SECONDS"]), 120)

    def test_path_route_probes_once_and_leaves_a_marker(self):
        route = self.jobs()["path_route"]
        self.assertIn("tree_state", route["outputs"])
        runs = " ".join(step.get("run", "") for step in route["steps"])
        self.assertIn("pin-cmux-tui.sh probe", runs)
        uploads = [
            step for step in route["steps"]
            if "upload-artifact" in str(step.get("uses", ""))
        ]
        self.assertEqual(len(uploads), 1)
        self.assertTrue(uploads[0]["with"]["name"].startswith("cmux-next-tree-wait-"))
        # This job executes checked-out PR scripts, so it can inspect but never
        # mutate Actions or repository contents.
        self.assertEqual(route["permissions"].get("actions"), "read")
        self.assertEqual(route["permissions"].get("contents"), "read")

    def test_path_route_probes_fail_open_inside_the_job_limit(self):
        # A slow probe (2026-10-27: one fetch per active artifacts run during a
        # lane-branch push burst) once held path routing past its job limit; the
        # cancelled job skipped every Release compile and swift test. Each probe
        # stops at its own limit and fails open, so routing still succeeds.
        route = self.jobs()["path_route"]
        probes = [step for step in route["steps"] if "pin-cmux-tui.sh probe" in step.get("run", "")]
        self.assertEqual(len(probes), 2)
        for step in probes:
            with self.subTest(step=step["name"]):
                self.assertIs(step.get("continue-on-error"), True)
                self.assertLessEqual(int(step["timeout-minutes"]), 2)
                budget = int(step["env"]["CMUX_TUI_TREE_RUN_FETCH_SECONDS"])
                self.assertLess(budget, 60 * int(step["timeout-minutes"]))
        # The base-red read (#53863) is a probe too: it stops at its own limit, fails open to no job skipped.
        base_red = next(step for step in route["steps"] if step.get("id") == "base-red")
        self.assertIs(base_red.get("continue-on-error"), True)
        self.assertEqual(route["outputs"]["base_red_jobs"], "${{ steps.base-red.outputs.red_jobs || '[]' }}")
        self.assertGreater(int(route["timeout-minutes"]),
                           sum(int(step["timeout-minutes"]) for step in (*probes, base_red)) + 2)
        report = next(step for step in route["steps"] if step.get("name") == "Report a probe that failed open")
        self.assertIn("steps.tree.outcome == 'failure'", report["if"])
        self.assertIn("steps.tree-final.outcome == 'failure'", report["if"])
        # The routed tiers come from the step before the probes, never from a probe.
        for name, value in route["outputs"].items():
            if name == "at_land":
                # The at-land skip reads the PR's labels and a repository variable, never a step's output.
                with self.subTest(output=name):
                    self.assertNotIn("steps.", value)
                continue
            if not name.startswith("tree_") and name != "base_red_jobs":
                with self.subTest(output=name):
                    self.assertTrue(value.strip().startswith("${{ steps.route.outputs."), value)

    def test_untrusted_routing_jobs_have_no_write_token_or_dispatch_switch(self):
        jobs = self.jobs()
        route = jobs["path_route"]
        self.assertEqual(route["permissions"].get("actions"), "read")
        self.assertEqual(route["permissions"].get("contents"), "read")
        probes = [step for step in route["steps"] if "pin-cmux-tui.sh probe" in step.get("run", "")]
        self.assertTrue(probes)
        self.assertTrue(all(step.get("env", {}).get("CMUX_TUI_TREE_DISPATCH") == "" for step in probes))

        wait = jobs["dev-daily-tree-wait"]
        self.assertEqual(wait["permissions"].get("actions"), "read")
        self.assertEqual(wait["permissions"].get("contents"), "read")
        dispatches = [
            step.get("env", {}).get("CMUX_TUI_TREE_DISPATCH")
            for step in wait["steps"]
            if "wait-dev-daily-tree.sh" in step.get("run", "")
        ]
        self.assertEqual(dispatches, [""])

    def test_tree_jobs_need_a_ready_tree_and_no_waiter(self):
        jobs = self.jobs()
        for name in TREE_JOBS:
            job = jobs[name]
            condition = " ".join(job["if"].split())
            with self.subTest(job=name):
                self.assertNotIn("same-tree-cmux-tui", job["needs"])
                self.assertIn("needs.path_route.outputs.tree_state == 'ready'", condition)
                self.assertIn("inputs.same_tree_state == 'ready'", condition)
                checkout = next(step for step in job["steps"] if str(step.get("uses", "")).startswith("actions/checkout@"))
                self.assertIn("inputs.same_tree_sha", str(checkout["with"].get("ref", "")))

    def test_same_tree_mode_runs_only_the_tree_jobs(self):
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        inputs = document.get("on", document.get(True))["workflow_dispatch"]["inputs"]
        for name in ("same_tree_sha", "same_tree_tiers", "same_tree_status_sha", "same_tree_state",
                     "same_tree_reason", "same_tree_origin", "same_tree_origin_run"):
            self.assertIn(name, inputs)
        jobs = self.jobs()
        for name in ("push-head-preflight", "path_route", "checks"):
            with self.subTest(job=name):
                self.assertIn("inputs.same_tree_sha == ''", jobs[name]["if"])

    def test_a_feat_cmux_next_push_runs_the_checks(self):
        # gh-merge-green excuses a PR's red lint only when the base's latest push run
        # prints every finding too (scripts/ci/base_red_excuse.py); a push that skips
        # the job leaves nothing to compare, and every base red refuses every PR.
        condition = " ".join(self.jobs()["checks"]["if"].split())
        self.assertNotIn("!(github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next')", condition)

    def test_an_unavailable_pr_tree_is_skipped_with_named_reason(self):
        gate = self.jobs()["same-tree-cmux-tui"]
        self.assertLessEqual(int(gate["timeout-minutes"]), 5)
        condition = " ".join(gate["if"].split())
        self.assertIn("github.event_name != 'pull_request'", condition)
        self.assertIn("inputs.same_tree_origin != 'pull_request'", condition)
        self.assertIn("needs.path_route.outputs.tree_state == 'failed'", condition)
        self.assertIn("inputs.same_tree_state == 'failed'", condition)
        self.assertFalse([step for step in gate["steps"] if "pin-cmux-tui.sh" in step.get("run", "")])
        route = self.jobs()["path_route"]
        summary = next(step for step in route["steps"] if step.get("name") == "Summarize the same-tree cmux-tui")
        self.assertIn("same-tree cmux-tui skipped", summary["run"])
        self.assertIn("pin ref", summary["run"])
        marker = next(step for step in route["steps"] if step.get("id") == "marker")
        self.assertIn("github.event_name != 'pull_request'", marker["if"])
        with tempfile.NamedTemporaryFile(mode="r+") as receipt:
            result = subprocess.run(["bash", "-c", summary["run"]], text=True, capture_output=True,
                                    env={**os.environ, "EVENT_NAME": "pull_request", "STATE": "failed",
                                         "KEY": "a" * 40, "REASON": "HTTP 422: tree unavailable",
                                         "GITHUB_STEP_SUMMARY": receipt.name}, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("::notice title=same-tree cmux-tui skipped::", result.stdout)
            self.assertNotIn("::error", result.stdout)
            self.assertIn(": skipped", receipt.read())

    def test_a_ready_tree_is_reported_green_and_a_failed_one_red(self):
        # A job that only ran red stayed a base red while skipped; a ready tree gives the tip a verdict.
        gate = self.jobs()["same-tree-cmux-tui"]
        condition = gate["if"]
        self.assertIn("needs.path_route.outputs.tree_state == 'ready'", condition)
        self.assertIn("inputs.same_tree_state == 'ready'", condition)
        self.assertNotIn("deferred", condition)
        steps = {step["name"]: step for step in gate["steps"]}
        ready = steps["Report the ready same-tree cmux-tui"]
        failed = steps["Report the unavailable same-tree cmux-tui"]
        self.assertIn("== 'ready'", ready["if"])
        self.assertNotIn("exit 1", step_run(ready))
        self.assertIn("== 'failed'", failed["if"])
        self.assertIn("exit 1", step_run(failed))

    def test_the_artifacts_workflow_starts_the_deferred_jobs(self):
        jobs = load_yaml(ARTIFACTS_WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name, state in (("publish-tree", "ready"), ("notify-unpublished-tree", "failed")):
            job = jobs[name]
            notify = [step for step in job["steps"] if "scripts/ci/cmux_next_tree_notify.py" in step.get("run", "")]
            with self.subTest(job=name):
                self.assertEqual(len(notify), 1)
                self.assertIn(f"--state {state}", notify[0]["run"])
                self.assertEqual(job["permissions"].get("actions"), "write")
                # A notify failure must not turn a good publication red.
                self.assertTrue(notify[0].get("continue-on-error"))



class FastTierBuildsLibghosttyVt(unittest.TestCase):
    """Cargo and script entries run on Blacksmith; Swift entries run on Mac.
    One registry is split by fast-tier.py --kind."""

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    @staticmethod
    def tier_run(job: dict) -> str:
        return next(step["run"] for step in job["steps"] if "python3 -I scripts/cmux-next/fast-tier.py" in step.get("run", ""))

    def test_the_cargo_job_can_build_cmux_tui_core(self):
        """cmux-tui-core's ghostty-vt-sys builds libghostty-vt from the ghostty-next gitlink with
        zig (#20290: `the ghostty-next submodule is empty`), as cmux-tui.yml's jobs do."""
        job = self.jobs()["fast-tier-cargo"]
        self.assertEqual(job_env(job)["GHOSTTY_ZIG_SOURCE"], "ghostty-next")
        self.assertEqual(job_env(job)["CMUX_GHOSTTY_SRC"], "")
        runs = [step.get("run", "") for step in job["steps"]]
        tier = next(i for i, run in enumerate(runs) if "scripts/cmux-next/fast-tier.py" in run)
        init = next(i for i, run in enumerate(runs) if "scripts/ci/init-submodule.sh ghostty-next" in run)
        zig = next(i for i, run in enumerate(runs) if "scripts/install-zig-ci.sh" in run)
        rust = next(i for i, step in enumerate(job["steps"]) if step.get("uses") == "./.github/actions/setup-cmux-tui-rust")
        self.assertLess(max(init, zig, rust), tier)
        # No separate Zig package pre-fetch: build.rs seeds its packages from the mirror with
        # retries (docs/ci/cmux-next-workflow-notes.md#note-211), so the step was pure overhead.
        self.assertFalse([s for s in job["steps"] if s.get("uses") == "./.github/actions/ghostty-zig-packages"])

    def test_the_cargo_job_runs_on_linux_and_gates_like_the_mac_job(self):
        jobs = self.jobs()
        mac, cargo = jobs["fast-tier"], jobs["fast-tier-cargo"]
        runs_on = one_runs_on(cargo)
        self.assertTrue(runs_on.startswith("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "), runs_on)
        # cmux#68244 retired the Blacksmith labels: a fork pull request takes the hosted label.
        self.assertIn("github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'", runs_on)
        # Its size is the one .github/runners.json linux_sizes names: linux_16, GCP-led with no Freestyle member, so
        # no failover pool (#59548: on linux_8's Freestyle lead 243 of 653 runs timed out). That pool read is frozen
        # to the label it resolved to (scripts/ci/one_linux_label.py), and no variable picks the route.
        sizes = json.loads((ROOT / ".github/runners.json").read_text(encoding="utf-8"))
        cargo_size = sizes["linux_sizes"]["jobs"]["cmux-next.yml#fast-tier-cargo"]
        self.assertEqual(cargo_size.get("size"), 16)
        self.assertNotIn("failover", cargo_size)
        # It asks for a label only our own hosts serve, so no fsr-* runner (which registers cmux-fleet-linux-x64 too)
        # can start it: 255 of 387 fsr runs timed out on 2026-11-27 (note-206). Not cmux-has-netem: only a few jailed
        # Netem guests carry it now, and the job queued for hours on it (cmux#76218).
        self.assertIn("|| 'cmux-owned-build-x64' }}", runs_on)
        self.assertNotIn("cmux-has-netem", runs_on)
        self.assertEqual(str(cargo["timeout-minutes"]), "30")  # the fix is the runner, not a longer timeout
        self.assertNotIn("vars.", runs_on, "no variable picks the cargo job's runner")
        # The same gate, except that the Mac half follows the Mac route (MacFastTierFollowsTheRoute) and a pull
        # request runs the cargo half only when its change reaches a cargo or script entry (FastTierCargoRoute).
        # The cargo route goes before the label guard, which stays last
        # (tests/test_ci_label_events_skip_full_ci.py).
        # #58222: only an unlabel, or a label other than full-ci/ready-to-land, skips; adding full-ci runs.
        label_guard = (" && !(github.event_name == 'pull_request' && github.event.pull_request.base.ref == "
                       "'feat-cmux-next' && (github.event.action == 'labeled' && "
                       "!contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), github.event.label.name) || "
                       "github.event.action == 'unlabeled')) }}")
        self.assertTrue(mac["if"].endswith(label_guard), mac["if"])
        # The Mac half runs a pull request's fast tier in pr-pipeline.yml's `mac` job (note-556); the cargo half
        # stays here on both events.
        self.assertEqual(cargo["if"], mac["if"].replace(
            "((github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'))",
            "((github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next') || "
            "(github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'))")
            # A failed route runs no pull request cargo tier (#57604); a base-red cargo tier is skipped (#53863).
            .replace(label_guard, " && (github.event_name != 'pull_request' || needs.path_route.result == 'success' && "
                     "needs.path_route.outputs.fast_tier_cargo != 'false') && !contains(fromJSON("
                     "needs.path_route.outputs.base_red_jobs || '[]'), 'cmux-next fast tier (cargo)')" + label_guard))
        self.assertNotEqual(cargo["if"], mac["if"])
        self.assertEqual(cargo["needs"], ["push-head-preflight", "path_route", "pure-checks-coalesce"])  # #54976
        self.assertEqual(jobs["path_route"]["outputs"]["fast_tier_cargo"],
                         "${{ steps.route.outputs.fast_tier_cargo }}")
        self.assertEqual(cargo["concurrency"]["group"], mac["concurrency"]["group"].replace("-fast-tier'", "-fast-tier-cargo'"))
        self.assertNotEqual(cargo["name"], mac["name"])
        self.assertEqual(cargo["name"], "cmux-next fast tier (cargo)")

    def test_the_jobs_split_the_registry_by_kind(self):
        """Every kind runs in exactly one job, so no entry is dropped or run twice."""
        jobs = self.jobs()
        kinds = {}
        for name in ("fast-tier", "fast-tier-cargo"):
            argv = self.tier_run(jobs[name]).split()
            kinds[name] = {argv[i + 1] for i, arg in enumerate(argv) if arg == "--kind"}
        self.assertEqual(kinds, {"fast-tier": {"swift"}, "fast-tier-cargo": {"cargo", "script"}})
        registry = json.loads((ROOT / "scripts/cmux-next/fast-tier.json").read_text(encoding="utf-8"))
        self.assertLessEqual({entry["kind"] for entry in registry["entries"]}, kinds["fast-tier"] | kinds["fast-tier-cargo"])

    def test_the_mac_job_builds_no_rust(self):
        job = self.jobs()["fast-tier"]
        text = yaml.safe_dump(job)
        for needle in ("setup-cmux-tui-rust", "install-zig-ci.sh", "init-submodule.sh", "cmux-tui/target",
                       "GHOSTTY_ZIG_SOURCE", "CMUX_FAST_CARGO"):
            with self.subTest(needle=needle):
                self.assertNotIn(needle, text)

    def test_the_cargo_cache_is_written_only_by_feat_cmux_next_pushes(self):
        steps = self.jobs()["fast-tier-cargo"]["steps"]
        cache = next(step for step in steps if str(step.get("uses", "")).startswith("Swatinem/rust-cache@"))
        self.assertEqual(cache["with"]["workspaces"], "cmux-tui -> target")
        self.assertEqual(cache["with"]["save-if"], "${{ github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next' }}")
        self.assertLess(steps.index(cache), next(i for i, s in enumerate(steps) if "fast-tier.py" in s.get("run", "")))

    def test_the_cargo_job_uses_bounded_ghostty_initialization(self):
        job = self.jobs()["fast-tier-cargo"]
        init = next(step for step in job["steps"]
                    if "scripts/ci/init-submodule.sh ghostty-next" in step.get("run", ""))
        self.assertIn("scripts/ci/init-submodule.sh ghostty-next", init["run"])

    def test_fast_tier_emits_a_json_timing_receipt(self):
        names = set()
        for name in ("fast-tier", "fast-tier-cargo"):
            with self.subTest(job=name):
                job = self.jobs()[name]
                self.assertIn("--receipt", self.tier_run(job))
                upload = next(step for step in job["steps"] if "actions/upload-artifact@" in str(step.get("uses", "")))
                # Always, unless the job reused a pass (JobsReuseAPassOnTheSameInputs) and wrote none, or
                # the fast tier only reports its build-fleet client's verdict (GatewayRunsOnlyTheFleetClient).
                guard = f"(always()) && {REUSE_GUARD}"
                if name == "fast-tier-cargo":
                    guard += " && steps.planner-reuse.outputs.hit != 'true'"
                if name == "fast-tier":
                    guard = f"env.CMUX_FAST_TIER_FLEET != 'report' && ({guard})"
                self.assertEqual(upload.get("if"), f"${{{{ {guard} }}}}")
                self.assertIn("github.run_attempt", upload["with"]["name"])
                names.add(upload["with"]["name"])
        self.assertEqual(len(names), 2, "each job uploads its own receipt artifact")

    def test_fast_tier_keeps_build_caches_and_drops_stale_submodules(self):
        job = self.jobs()["fast-tier"]
        checkouts = [step for step in job["steps"] if str(step.get("uses", "")).startswith("actions/checkout@")]
        self.assertEqual(len(checkouts), 2)
        for checkout in checkouts:
            with self.subTest(checkout=checkout):
                self.assertIs(checkout["with"]["clean"], False)
        cleanup = [
            step for step in job["steps"]
            if "git clean -ffd" in step.get("run", "")
        ]
        self.assertEqual(len(cleanup), 1)
        reset = [
            step for step in job["steps"]
            if "reset-stale-submodules.sh" in step.get("run", "")
        ]
        self.assertEqual(len(reset), 1)
        self.assertEqual(reset[0]["run"].strip(), "scripts/ci/reset-stale-submodules.sh",
                         "the Swift entries need no submodule: drop them all")


class MacFastTierFollowsTheRoute(unittest.TestCase):
    """A pull request whose diff the router sends to no Mac tier (only web or CI files: ci-web,
    actionlint and the CI tests cover it) starts no Mac fast tier: no fast-tier entry builds or
    reads those files, so its result is the base's. The cargo half keeps running (Linux, and
    next-autoland waits for it on any Rust file), the feat-cmux-next push still runs every
    tier, and a route with no answer (a failed path_route) runs the fast tier as before."""

    def setUp(self):
        sys.path.insert(0, str(ROOT / "tests"))
        from gha_expr_eval import evaluate
        self.evaluate = evaluate
        self.jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    def runs(self, job: str, event: str, macos: str | None, fast_tier: str | None = None,
             cargo: str = "success") -> bool:
        expression = self.jobs[job]["if"].replace("!cancelled()", "true")
        pull = event == "pull_request"
        context = {
            "github": {
                "event_name": event, "repository_owner": "manaflow-ai", "repository": "manaflow-ai/cmux",
                "base_ref": "feat-cmux-next" if pull else "", "run_attempt": 1,
                "ref": "refs/pull/1/merge" if pull else "refs/heads/feat-cmux-next",
                "event": {"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}}}} if pull else {},
            },
            "inputs": {"same_tree_sha": "", "dev_daily": False},
            "vars": {"CI_PR_POOL_OWNED": "1"},
            "needs": {
                "push-head-preflight": {"outputs": {"current": "true"}},
                "fast-tier-cargo": {"result": cargo},
                "path_route": {"result": "success", "outputs": {key: value for key, value in (("macos", macos), ("fast_tier", fast_tier))
                                           if value is not None}},
            },
        }
        return bool(self.evaluate(expression, context))

    def route_macos(self, changed: list[str]) -> str:
        import cmux_next_route
        return cmux_next_route.outputs(cmux_next_route.route(ROOT, "pull_request", changed, set()))["macos"]

    def test_a_web_or_ci_only_pull_request_starts_no_mac_fast_tier(self):
        for changed in (["web/app/page.tsx"], [".github/workflows/web-validation.yml"], ["docs/ci/merge-main.md"]):
            with self.subTest(changed=changed):
                macos = self.route_macos(changed)
                self.assertEqual(macos, "false")
                self.assertFalse(self.runs("fast-tier", "pull_request", macos))
                self.assertFalse(self.runs("macos-placement", "pull_request", macos))
                self.assertTrue(self.runs("fast-tier-cargo", "pull_request", macos))

    def test_a_pull_request_with_a_mac_tier_runs_the_mac_fast_tier(self):
        macos = self.route_macos(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WindowRootView.swift"])
        self.assertEqual(macos, "true")
        # A pull request's fast tier is pr-pipeline.yml's `mac` job (ci/steps.toml, note-556); this one is the push's.
        self.assertFalse(self.runs("fast-tier", "pull_request", macos))
        self.assertTrue(self.runs("macos-placement", "pull_request", macos))

    def test_the_pr_compile_does_not_wait_for_the_linux_cargo_tier(self):
        """Both placement jobs can start while the Linux cargo tier runs or fails."""
        macos = self.route_macos(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WindowRootView.swift"])
        for job in ("macos-placement", "app-compile-placement"):
            with self.subTest(job=job):
                self.assertNotIn("fast-tier-cargo", self.jobs[job]["needs"])
                self.assertNotIn("fast-tier-cargo", self.jobs[job]["if"])
        for cargo in ("success", "skipped", "failure", "cancelled"):
            with self.subTest(cargo=cargo):
                self.assertTrue(self.runs("macos-placement", "pull_request", macos, cargo=cargo))

    def test_no_route_answer_and_the_base_push_still_run_it(self):
        self.assertFalse(self.runs("fast-tier", "pull_request", None))  # pr-pipeline.yml's `mac` job (note-556)
        for macos in ("true", None):
            with self.subTest(macos=macos):
                self.assertTrue(self.runs("fast-tier", "push", macos))
                self.assertTrue(self.runs("fast-tier-cargo", "push", macos))

    def test_the_mac_fast_tier_waits_for_the_route(self):
        self.assertIn("path_route", self.jobs["fast-tier"]["needs"])

    def route_outputs(self, changed: list[str]) -> dict[str, str]:
        import cmux_next_route
        return cmux_next_route.outputs(cmux_next_route.route(ROOT, "pull_request", changed, set()))

    def test_a_daemon_only_pull_request_starts_no_mac_fast_tier(self):
        """A cmux-tui Rust change keeps its daemon tier, but the Mac fast tier builds only the CmuxNext
        package and runs its Swift suites, none of which read cmux-tui: its result is the base's. In the
        12:43Z queue on 2026-10-30, 13 such pull requests each waited on a Mac fast tier."""
        out = self.route_outputs(["cmux-tui/crates/acpmux/src/cli/help_examples/session.rs"])
        self.assertEqual(out["macos"], "true")
        self.assertEqual(out["fast_tier"], "false")
        self.assertFalse(self.runs("fast-tier", "pull_request", out["macos"], out["fast_tier"]))
        self.assertTrue(self.runs("fast-tier-cargo", "pull_request", out["macos"], out["fast_tier"]))
        # Chief's Rust is outside every Swift compile's inputs (#48937): no Mac tier places at all.
        out = self.route_outputs(["Native/OptChat/optchat-chief/tests/harness.rs"])
        self.assertEqual((out["macos"], out["fast_tier"]), ("false", "false"))
        self.assertFalse(self.runs("fast-tier", "pull_request", out["macos"], out["fast_tier"]))
        placement = self.jobs["macos-placement"]["steps"]
        cascade = next(step["env"]["CASCADE_RUNS"] for step in placement if "CASCADE_RUNS" in step.get("env", {}))
        # The placement names this file's fast tier only on a feat-cmux-next push (a pull request's: note-556).
        self.assertIn("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next' && 'fast-tier'", cascade)

    def test_a_package_change_runs_the_mac_fast_tier(self):
        for changed in (["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WindowRootView.swift"],
                        ["scripts/cmux-next/fast-tier.json"],
                        ["Packages/Shared/CmuxTheme/Sources/CmuxTheme/Theme.swift"]):
            with self.subTest(changed=changed):
                out = self.route_outputs(changed)
                self.assertEqual(out["fast_tier"], "true")
                # Routed, it runs in pr-pipeline.yml's `mac` job (ci/steps.toml mac-fast-tier, note-556), not here.
                self.assertFalse(self.runs("fast-tier", "pull_request", out["macos"], out["fast_tier"]))
        self.assertTrue(self.runs("fast-tier", "push", "true", "false"), "a feat-cmux-next push runs it whatever the route")


SEED_WORKFLOW = WORKFLOW.parent / "cmux-next-fast-tier-seed.yml"
CACHE_KEY_SCRIPT = ROOT / "scripts/cmux-next/fast-tier-cache-key.sh"


def github_outputs(text: str) -> dict[str, str]:
    """$GITHUB_OUTPUT lines: `name=value`, or `name<<DELIM` ... `DELIM` for a multi-line value."""
    values, lines = {}, iter(text.splitlines())
    for line in lines:
        if "<<" in line and "=" not in line.split("<<", 1)[0]:
            name, delim = line.split("<<", 1)
            body = []
            for part in lines:
                if part == delim:
                    break
                body.append(part)
            values[name] = "\n".join(body)
        else:
            name, value = line.split("=", 1)
            values[name] = value
    return values
SEED_DUE_SCRIPT = ROOT / "scripts/cmux-next/fast-tier-seed-due.py"
FAST_TIER_SCRIPT = ROOT / "scripts/cmux-next/fast-tier.py"
FAST_CACHE_DIRS = {"swift": "Packages/macOS/CmuxNext/.build", "home": "Packages/Shared/CmuxHomeRender/.build"}
# The swift seed restores at the workspace path, or on an owned mini that leased its seed root at
# that root (owned_spm_scratch.py lease writes it to steps.spm-root.outputs.root).
SEED_SWIFT_PATHS = (FAST_CACHE_DIRS["swift"],
                    "${{ format('{0}/Packages/macOS/CmuxNext/.build', steps.spm-root.outputs.root || github.workspace) }}")
FAST_CACHE_MANIFEST = "Packages/macOS/CmuxNext/.build/cmux-fast-tier-input-mtimes.json"
# Owned minis that hold the seed root build there (owned_spm_scratch.py seed_lease), so a restore path names the
# root, defaulting to the checkout.
FAST_CACHE_PATHS = {name: "${{ format('{0}/%s', steps.spm-root.outputs.root || github.workspace) }}" % path
                    for name, path in FAST_CACHE_DIRS.items()}
NEXT_BUCKET = "cmux-ci-cache-next"
NEXT_PUBLIC_URL = "https://ci-cache-next.cmux.com"
NEXT_WRITER = "${{ github.ref == 'refs/heads/feat-cmux-next' && 'next-cache-writer' || '' }}"


def is_cache_restore(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    return "cache-restore" in uses or uses.startswith("actions/cache/restore@")


def is_cache_save(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    return "cache-save" in uses or uses.startswith("actions/cache/save@") or uses.startswith("actions/cache@")


def index_of(steps: list[dict], predicate) -> int:
    return next(i for i, step in enumerate(steps) if predicate(step))


JOB_PASS_DIR = ".ci-job-pass"
REUSE_GUARD = "steps.reuse.outputs.hit != 'true'"
# cmux#68568 serves owned-runner checkouts from the host's git mirror; this teardown drops the borrowed store whatever
# ran, so it follows the pass's save and runs on a hit.
MIRROR_STORE_CLEANUP = "Drop the mirror-borrowing git store"
MIRROR_STORE_CLEANUP_IF = "always() && steps.mirror-action.outputs.ready == 'true'"
SAME_REPOSITORY = "(github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository)"
# Steps that build, test or regenerate: none may run before a job's reuse lookup.
HEAVY_MARKERS = ("swift build", "swift-test-with-hang-sampler", "fast-tier.py", "check-release-compile.sh",
                 "cargo test", "build-web-bundles.sh", "check-action-surfaces.sh", "judge-action-exports.sh", "defaults_guard.py",
                 "regenerate-", "ensure-cef.sh", "build-cef-shim.sh")


class JobsReuseAPassOnTheSameInputs(unittest.TestCase):
    """With vars.CI_NEXT_JOB_REUSE, a job whose inputs (scripts/ci/job_input_fingerprint.py) match a
    recorded pass skips its build and tests and names that run; a pass records itself. The store is an
    Actions artifact named after the key (scripts/ci/job_reuse.py), readable from every pull request and
    the base; the lookup takes only a pass from this repository's own runs."""

    JOBS = ("fast-tier", "fast-tier-cargo", "swift-test", "generated-files", "release-compile")
    MAC_JOBS = ("swift-test", "generated-files", "release-compile")

    def document(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))

    def steps(self, job: str) -> list[dict]:
        return self.document()["jobs"][job]["steps"]

    def test_the_lookup_is_behind_the_toggle_and_never_on_a_fork(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                key = steps[index_of(steps, lambda s: s.get("id") == "reuse-key")]
                self.assertIn("vars.CI_NEXT_JOB_REUSE == '1'", key["if"])
                self.assertIn(SAME_REPOSITORY, key["if"])
                self.assertIn(f"scripts/ci/job_input_fingerprint.py {job}", key["run"])
                self.assertIs(key.get("continue-on-error"), True)
                lookup = steps[index_of(steps, lambda s: s.get("id") == "reuse")]
                self.assertIn("scripts/ci/job_reuse.py lookup", lookup["run"])
                self.assertIn("steps.reuse-key.outputs.key", json.dumps(lookup))
                self.assertIn("steps.reuse-key.outputs.key != ''", lookup["if"])
                # A feat-cmux-next push or dispatch lists with a cmux-bot read token (minted only off
                # pull_request), falling back to the workflow token.
                self.assertIn(lookup.get("env", {}).get("GH_TOKEN"),
                              ("${{ github.token }}", "${{ steps.reuse-token.outputs.token || github.token }}"))
                self.assertIs(lookup.get("continue-on-error"), True)
                # No actions/cache store: a cache entry of one pull request is unreadable from the others.
                self.assertFalse([s for s in steps if JOB_PASS_DIR in json.dumps(s)])

    def test_cargo_planner_reuse_requires_the_promoted_mode_and_trusted_push(self):
        steps = self.steps("fast-tier-cargo")
        evidence = steps[index_of(steps, lambda s: s.get("id") == "planner-evidence")]
        self.assertIn("vars.CI_REBUILD_MIRROR) == 'enforce'", evidence["if"])
        self.assertIn("verify-evidence", evidence["run"])
        self.assertIn("--evidence-json", evidence["run"])
        self.assertEqual(evidence["env"]["CI_REBUILD_MIRROR_EVIDENCE"], "${{ vars.CI_REBUILD_MIRROR_EVIDENCE }}")
        self.assertIs(evidence.get("continue-on-error"), True)
        lookup = steps[index_of(steps, lambda s: s.get("id") == "planner-reuse")]
        self.assertIn("vars.CI_REBUILD_MIRROR) == 'enforce'", lookup["if"])
        self.assertIn("steps.planner-evidence.outputs.eligible == 'true'", lookup["if"])
        self.assertIn("steps.reuse-key.outputs.candidate_key != ''", lookup["if"])
        self.assertIn("--trusted-branch feat-cmux-next", lookup["run"])
        self.assertIn("--trusted-event push", lookup["run"])
        self.assertIn("--trusted-workflow .github/workflows/cmux-next.yml", lookup["run"])
        self.assertIn("\n", lookup["run"], "the planner command must stay a YAML block scalar for shell continuations")
        argv = shlex.split(lookup["run"])
        self.assertEqual(argv[argv.index("--trusted-workflow") + 1], ".github/workflows/cmux-next.yml")
        self.assertIn("steps.reuse-key.outputs.candidate_key", lookup["env"]["KEY"])
        # The repository token's hourly budget ran out and every lookup was a 403
        # (docs/ci/cmux-next-workflow-notes/2026-11-26-fast-tier-cargo-bot-read.md): a feat-cmux-next push
        # lists with the cmux-bot read token; a pull request run keeps the workflow token.
        self.assertEqual(lookup.get("env", {}).get("GH_TOKEN"), "${{ steps.reuse-token.outputs.token || github.token }}")
        self.assertIs(lookup.get("continue-on-error"), True)
        trusted = steps[index_of(steps, lambda s: s.get("name") == "Reuse the trusted planner pass")]
        self.assertIn("planner-reuse.outputs.hit", trusted["if"])
        for step in steps:
            text = json.dumps(step)
            if any(marker in text for marker in ("fast-tier.py", "rust-cache", "ghostty-zig-packages")):
                self.assertIn("steps.planner-reuse.outputs.hit != 'true'", text, step.get("name"))

    def test_cargo_mirror_lookups_read_with_the_bot_token_behind_a_kill_switch(self):
        steps = self.steps("fast-tier-cargo")
        ids = [step.get("id") for step in steps]
        token = steps[ids.index("reuse-token")]
        # The mirror's candidate lookup runs inside the fingerprint step, so the token comes first.
        self.assertLess(ids.index("reuse-token"), ids.index("reuse-key"))
        self.assertIn("(vars.CI_FAST_TIER_CARGO_BOT_READ || '1') != '0'", token["if"])
        self.assertIn("inputs.no_reuse != true", token["if"])
        self.assertEqual(token.get("timeout-minutes"), 1)
        for step_id in ("reuse-key", "reuse", "planner-reuse"):
            with self.subTest(step=step_id):
                self.assertEqual(steps[ids.index(step_id)]["env"]["GH_TOKEN"],
                                 "${{ steps.reuse-token.outputs.token || github.token }}")

    def test_the_lookup_reads_the_artifact_list(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                permissions = self.document()["jobs"][job].get("permissions", {})
                expected_actions = "write" if job == "release-compile" else "read"
                self.assertEqual(permissions.get("actions"), expected_actions)
                self.assertEqual(permissions.get("contents"), "read")

    def test_a_mini_release_compile_records_only_when_the_cef_checks_ran(self):
        # ensure-cef.sh --optional skips the CEF shim compile and the Chromium Objective-C contract check
        # when the engine is unreadable (an R2 miss, a Dependabot run without secrets); a pass from such a
        # run must not stand for one on the same key that would have run them.
        steps = self.steps("release-compile")
        cef = steps[index_of(steps, lambda s: s.get("id") == "cef")]
        self.assertIn("startsWith(env.CMUX_NEXT_RUNNER, 'glaeda-')", cef["if"])
        for name in ("Record this pass for the same inputs", "Save the pass"):
            with self.subTest(step=name):
                step = steps[index_of(steps, lambda s, n=name: s.get("name") == n)]
                self.assertIn("(!(startsWith(env.CMUX_NEXT_RUNNER, 'glaeda-') || startsWith(env.CMUX_NEXT_RUNNER, 'mac-') || startsWith(env.CMUX_NEXT_RUNNER, 'cmux-mac')) || steps.cef.outputs.dir != '')", step["if"])

    def test_a_hit_skips_every_step_that_builds_or_tests(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                start = index_of(steps, lambda s: s.get("name") == "Reuse that pass")
                records = [i for i, s in enumerate(steps) if s.get("name") in (
                    "Record this pass for the same inputs", "Save the pass")]
                # A step is guarded by the hit itself, or by needing an earlier guarded step to have run: on a hit
                # that step skips, its outcome is `skipped` and its outputs empty (#58091, #59772: the R2 cargo
                # restore's mtimes step, the workspace delta's pack and save).
                guarded: set[str] = set()
                for index, step in enumerate(steps[start + 1:], start + 1):
                    condition = str(step.get("if", ""))
                    ran = [match.group(1) for match in re.finditer(
                        r"steps\.([A-Za-z0-9_-]+)\.(?:outcome == '(?:success|failure)'|outputs\.[A-Za-z0-9_-]+ "
                        r"(?:!= ''|== '[^']+'))", condition)]
                    if REUSE_GUARD in condition or any(name in guarded for name in ran):
                        if step.get("id"):
                            guarded.add(step["id"])
                    if index in records:
                        continue
                    if step.get("name") == "Request nightly-next promotion after this gate":
                        continue
                    if step.get("name") == MIRROR_STORE_CLEANUP:
                        # cmux#68568's teardown: it builds nothing, and a hit borrowed the host's mirror too.
                        self.assertEqual(condition, MIRROR_STORE_CLEANUP_IF)
                        continue
                    with self.subTest(step=step.get("name") or step.get("uses")):
                        self.assertTrue(REUSE_GUARD in condition or any(name in guarded for name in ran),
                                        f"{condition!r} runs on a hit: it needs {REUSE_GUARD} or a guarded step's run")
                # Nothing that builds, tests or reads a build cache comes before the lookup.
                for step in steps[:start]:
                    text = json.dumps(step)
                    for marker in HEAVY_MARKERS + ("rust-cache",):
                        self.assertNotIn(marker, text, step.get("name"))

    def test_the_reused_run_is_named(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                reuse = steps[index_of(steps, lambda s: s.get("name") == "Reuse that pass")]
                self.assertEqual(reuse["if"], "${{ steps.reuse.outputs.hit == 'true' }}")
                self.assertIn("::notice", reuse["run"])
                self.assertIn("GITHUB_STEP_SUMMARY", reuse["run"])
                self.assertIn("steps.reuse.outputs.run_url", json.dumps(reuse))

    def test_only_a_trusted_pass_that_ran_records_itself_under_the_same_key(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                record = steps[index_of(steps, lambda s: s.get("name") == "Record this pass for the same inputs")]
                save = steps[index_of(steps, lambda s: s.get("name") == "Save the pass")]
                self.assertEqual(steps.index(save), steps.index(record) + 1)
                # The save is the job's last step but for cmux#68568's mirror-store teardown, which runs always().
                self.assertEqual([s.get("name") for s in steps[steps.index(save) + 1:]],
                                 [MIRROR_STORE_CLEANUP] * (len(steps) - 1 - steps.index(save)),
                                 "the save is the job's last step but for the mirror-store teardown")
                for step in (record, save):
                    self.assertIn("success()", step["if"])
                    self.assertIn("steps.reuse-key.outputs.key != ''", step["if"])
                    self.assertIn(REUSE_GUARD, step["if"])
                    # A fork never writes a pass, whatever the key step did.
                    self.assertIn(SAME_REPOSITORY, step["if"])
                    # An uncached run records too: it is the freshest pass there is.
                    self.assertNotIn("no_reuse", step["if"])
                self.assertIn("actions/runs/$GITHUB_RUN_ID", record["run"])
                self.assertTrue(save["uses"].startswith("actions/upload-artifact@"), save["uses"])
                self.assertEqual(save["with"]["name"], "${{ steps.reuse-key.outputs.key }}")
                self.assertIs(save.get("continue-on-error"), True)

    def test_an_uncached_dispatch_never_reuses(self):
        document = self.document()
        inputs = document.get("on", document.get(True))["workflow_dispatch"]["inputs"]
        self.assertEqual(inputs["no_reuse"].get("type"), "boolean")
        self.assertIn("no_reuse", document["run-name"])
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                lookup = steps[index_of(steps, lambda s: s.get("id") == "reuse")]
                self.assertIn("inputs.no_reuse != true", lookup["if"])

    MAC_VALUES = {
        "swift-test": ('"swift_targets=$SWIFT_TARGETS"', '"swift_filter=$SWIFT_FILTER"', '"web_bundles=$(',
                       '"mini=', '"xcode_app=$CMUX_CI_XCODE_APP"', '"generated_base=$('),
        "generated-files": ('"web_bundles=$(', '"mini=', '"xcode_app=$CMUX_CI_XCODE_APP"', "--base-rev HEAD^1"),
        "release-compile": ('"mini=', '"xcode_app=$CMUX_CI_XCODE_APP"'),
    }

    def test_a_mac_job_key_names_its_toolchain_and_env_flags(self):
        for job, values in self.MAC_VALUES.items():
            steps = self.steps(job)
            at = index_of(steps, lambda s: s.get("id") == "reuse-key")
            self.assertLess(index_of(steps, lambda s: s.get("name") == "Select Xcode"), at)
            for value in values + ('"xcode=$(xcodebuild -version', '"macos=$(sw_vers -productVersion)"',
                                   '"macos_build=$(sw_vers -buildVersion)"', '"arch=$(uname -m)"', '"pool=',
                                   '"image='):
                with self.subTest(job=job, value=value):
                    self.assertIn(value, steps[at]["run"])

    def test_every_script_a_mac_job_runs_is_a_keyed_input(self):
        """The input list (job_input_fingerprint.py --list-inputs) covers each repository script the job runs."""
        for job in self.MAC_JOBS:
            with self.subTest(job=job):
                result = subprocess.run(
                    [sys.executable, "-I", str(ROOT / "scripts/ci/job_input_fingerprint.py"), job, "--root", str(ROOT),
                     "--base-rev", "HEAD", "--list-inputs"], capture_output=True, text=True, timeout=120)
                inputs = {line.split(" ", 1)[1] for line in result.stderr.splitlines() if line.startswith("input ")}
                self.assertTrue(inputs, result.stderr[-2000:])
                text = "\n".join(str(step.get("run", "")) + str(step.get("uses", "")) for step in self.steps(job))
                paths = set(re.findall(r"(?:\.\./)*((?:scripts|tests|\.github/actions)/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)", text))
                self.assertTrue(paths)
                for path in sorted(paths):
                    self.assertTrue(any(path == i or path.startswith(i + "/") for i in inputs), f"{job} runs {path}")

    # The toolchain each job's key names, and the step that puts it on the runner first.
    TOOLCHAIN = {
        "fast-tier": {'"xcode=$(xcodebuild -version': "Select Xcode", '"macos=$(sw_vers -productVersion)"': None,
                      '"macos_build=$(sw_vers -buildVersion)"': None, '"arch=$(uname -m)"': None,
                      '"pool=': None, '"image=': None},
        "fast-tier-cargo": {'"rustc=$(rustc -Vv': "Set up pinned cmux-tui Rust",
                            '"cargo=$(cargo -V': "Set up pinned cmux-tui Rust",
                            '"zig=$(': "Install zig", '"runner=': None,
                            '"clang=$(clang --version': "Install Linux build dependencies", '"image=': None},
    }

    def test_the_key_names_the_toolchain_that_runs_the_job(self):
        for job, values in self.TOOLCHAIN.items():
            steps = self.steps(job)
            at = index_of(steps, lambda s: s.get("id") == "reuse-key")
            for value, setup in values.items():
                with self.subTest(job=job, value=value):
                    self.assertIn(f"--extra {value}", steps[at]["run"])
                    if setup:
                        self.assertLess(index_of(steps, lambda s: s.get("name") == setup), at,
                                        f"{setup} runs before the key names its toolchain")
        # The Mac pool: owned minis, Blacksmith and hosted Macs differ in Reduce Motion/Transparency.
        pool = next(line for line in self.steps("fast-tier")[index_of(
            self.steps("fast-tier"), lambda s: s.get("id") == "reuse-key")]["run"].splitlines() if '"pool=' in line)
        for needle in ("'self-hosted'", "'blacksmith-'", "'github-hosted'"):
            self.assertIn(needle, pool)


class GuiJobsStartFromTheSeed(unittest.TestCase):
    """swift-test, daemon-test and generated-files off the owned Macs start from the fast-tier seed.

    Leo, 2026-11-05: "If a hot swapped build works (copied versions of a certain version) / Then you
    can skip compile skip build you only need the tests". A daemon-only change leaves every Swift
    input as the base had it, so with the base's seeded build and its input times nothing compiles.
    """

    JOBS = ("swift-test", "daemon-test", "generated-files")

    def steps(self, job: str) -> list[dict]:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"][job]["steps"]

    def test_restores_the_seed_publicly_and_replays_its_times_before_the_build(self):
        for job in self.JOBS:
            with self.subTest(job=job):
                steps = self.steps(job)
                names = [s.get("name") for s in steps]
                key = index_of(steps, lambda s: "scripts/cmux-next/fast-tier-cache-key.sh" in s.get("run", ""))
                restore = index_of(steps, lambda s: is_cache_restore(s) and s["with"]["path"] in SEED_SWIFT_PATHS)
                replay = index_of(steps, lambda s: "e2e_warm_derived_data.py replay" in s.get("run", ""))
                build = index_of(steps, lambda s: s.get("name") == "Build package and tests")
                # An owned mini either keeps its own build (link) or leases its seed root (lease), where the
                # seed restores at the path the base built it at (note-410).
                link = index_of(steps, lambda s: any(f"owned_spm_scratch.py {mode} " in s.get("run", "")
                                                     for mode in ("link", "lease")))
                self.assertLess(link, key, names)
                self.assertLess(key, restore, names)
                self.assertLess(restore, replay, names)
                self.assertLess(replay, build, names)
                key_id, restore_id = steps[key]["id"], steps[restore]["id"]
                self.assertIn("!(runner.environment == 'self-hosted' && !startsWith(runner.name, 'blacksmith-'))", steps[key]["if"], "owned Macs keep their own build")
                if REUSE_GUARD in steps[link].get("if", ""):
                    self.assertIn(REUSE_GUARD, steps[key]["if"])
                cache = steps[restore]
                self.assertEqual(cache["with"]["backend"], "r2")
                self.assertEqual(cache.get("env", {}).get("CI_CACHE_R2_PUBLIC_URL"), NEXT_PUBLIC_URL)
                self.assertEqual(cache["with"]["key"], "${{ steps.%s.outputs.swift-key }}" % key_id)
                self.assertEqual(cache["with"]["restore-keys"], "${{ steps.%s.outputs.swift-restore-keys }}" % key_id)
                self.assertIn("steps.%s.outputs.cache-matched-key != ''" % restore_id, steps[replay]["if"])
                self.assertIn(FAST_CACHE_MANIFEST, steps[replay]["run"])
                run = steps[replay]["run"]
                drop = next(run.index(f"owned_spm_scratch.py drop-bundles {path}")
                            for path in (FAST_CACHE_DIRS["swift"], '"$ROOT/' + FAST_CACHE_DIRS["swift"] + '"')
                            if f"owned_spm_scratch.py drop-bundles {path}" in run)
                self.assertLess(drop, run.index("e2e_warm_derived_data.py replay"), "a seed's stale catalogs go first")
                for step in (steps[key], cache, steps[replay]):
                    self.assertIs(step.get("continue-on-error"), True, "a miss builds as before")
                self.assertEqual([s.get("name") for s in steps if is_cache_save(s)], [], "a job never saves a build")


class FastTierStartsWarm(unittest.TestCase):
    """The fast tier restores the build a feat-cmux-next push seeded into NEXT's own R2 bucket.

    The old R2 saves needed main's ci-cache-writer environment, so nothing was ever saved
    and every Blacksmith fast tier built cold (~6.5 of 7 min). NEXT now writes
    cmux-ci-cache-next through next-cache-writer (feat-cmux-next only), and pull requests
    read its public URL with no credential.
    """

    def fast_tier(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["fast-tier"]

    def seed(self) -> dict:
        self.assertTrue(SEED_WORKFLOW.is_file(), "the seed workflow exists")
        return load_yaml(SEED_WORKFLOW.read_text(encoding="utf-8"))

    def test_fast_tier_reads_next_bucket_publicly_and_never_saves(self):
        job = self.fast_tier()
        steps = job["steps"]
        restores = [s for s in steps if is_cache_restore(s)]
        self.assertEqual(sorted(cache["with"]["path"] for cache in restores), sorted(FAST_CACHE_PATHS.values()))
        key_step = steps[index_of(steps, lambda s: "scripts/cmux-next/fast-tier-cache-key.sh" in s.get("run", ""))]
        for restore in restores:
            with self.subTest(restore=restore["name"]):
                self.assertEqual(restore["with"]["backend"], "r2")
                self.assertEqual(restore.get("env", {}).get("CI_CACHE_R2_PUBLIC_URL"), NEXT_PUBLIC_URL)
                self.assertIs(restore.get("continue-on-error"), True)
        self.assertIn("!(runner.environment == 'self-hosted' && !startsWith(runner.name, 'blacksmith-'))", key_step.get("if", ""))
        # Only the pass record (JobsReuseAPassOnTheSameInputs) is saved, never a build.
        self.assertEqual([s.get("name") for s in steps if is_cache_save(s)], [])
        self.assertEqual(workflow_jobs.secret_names(job), set())
        self.assertNotIn("ci-cache-writer", json.dumps(workflow_jobs.resolve(job).environment or {}).replace("github.ref == 'refs/heads/main' && 'ci-cache-writer'", ""))

    def test_fast_tier_takes_every_directory_from_one_seed(self):
        """Only the swift build is restored by prefix. The others take that seed's exact
        commit, so a directory from another seed never meets this seed's manifest."""
        steps = self.fast_tier()["steps"]
        key_id = steps[index_of(steps, lambda s: "scripts/cmux-next/fast-tier-cache-key.sh" in s.get("run", ""))]["id"]
        by_path = {s["with"]["path"]: s for s in steps if is_cache_restore(s)}
        swift = by_path[FAST_CACHE_PATHS["swift"]]
        self.assertEqual(swift["with"]["key"], "${{ steps.%s.outputs.swift-key }}" % key_id)
        self.assertEqual(swift["with"]["restore-keys"], "${{ steps.%s.outputs.swift-restore-keys }}" % key_id)
        seed = steps[index_of(steps, lambda s: "cache-matched-key" in json.dumps(s.get("env", {})) and "commit=" in s.get("run", ""))]
        for name in ("home",):
            with self.subTest(name=name):
                step = by_path[FAST_CACHE_PATHS[name]]
                self.assertEqual(step["with"]["key"], "${{ steps.%s.outputs.%s-key }}" % (seed["id"], name))
                self.assertFalse(step["with"].get("restore-keys"), "an exact key, never a prefix")
                self.assertIn("steps.%s.outputs.commit != ''" % seed["id"], step.get("if", ""))
        # The commit is the matched key's last field and home follows that seed, under whichever
        # restore key matched: the exact-inputs prefix, another package graph's, or a v3 seed.
        prefix = "cmux-next-fast-v4-swift-macOS-a-b-c-d-"
        for matched in (prefix + "0123abc", "cmux-next-fast-v4-swift-macOS-a-b-c-e-0123abc",
                        "cmux-next-fast-v3-swift-macOS-a-b-d-c-0123abc"):
            with self.subTest(matched=matched), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "out"
                env = dict(os.environ, GITHUB_OUTPUT=str(out), MATCHED=matched, PREFIX=prefix)
                subprocess.run(["bash", "-c", seed["run"]], env=env, check=True)
                self.assertEqual(out.read_text().splitlines(),
                                 ["commit=0123abc", "home-key=" + matched.replace("-swift-", "-home-", 1)])

    def test_fast_tier_replays_the_seed_input_times_before_building(self):
        steps = self.fast_tier()["steps"]
        names = [s.get("name") for s in steps]
        last_restore = max(i for i, s in enumerate(steps) if is_cache_restore(s))
        replay = index_of(steps, lambda s: "e2e_warm_derived_data.py replay" in s.get("run", ""))
        tier = index_of(steps, lambda s: "scripts/cmux-next/fast-tier.py" in s.get("run", ""))
        self.assertLess(last_restore, replay, names)
        self.assertLess(replay, tier, names)
        self.assertIn(FAST_CACHE_MANIFEST, steps[replay]["run"])
        self.assertIn(".outputs.commit != ''", steps[replay].get("if", ""))
        self.assertIs(steps[replay].get("continue-on-error"), True)
        self.assertIn("CMUX_FAST_CACHE_MATCHED_KEY", steps[tier].get("env", {}))

    def test_seed_writes_only_next_bucket_from_feat_cmux_next_pushes(self):
        seed = self.seed()
        triggers = seed.get("on", seed.get(True))
        self.assertEqual(set(triggers), {"push"}, "no pull_request, pull_request_target or dispatch")
        self.assertEqual(triggers["push"]["branches"], ["feat-cmux-next"])
        self.assertEqual(seed["env"]["CI_CACHE_R2_BUCKET"], NEXT_BUCKET)
        self.assertEqual(seed["env"]["CI_CACHE_R2_PUBLIC_URL"], NEXT_PUBLIC_URL)
        text = SEED_WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("vars.CI_CACHE_R2_BUCKET", text)
        self.assertNotIn("ci-cache-writer", text.replace("next-cache-writer", ""))
        for name, job in seed["jobs"].items():
            with self.subTest(job=name):
                self.assertIn("github.repository == 'manaflow-ai/cmux'", job.get("if", ""))
                self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", job.get("if", ""))
                if "uses" in job:
                    # A reusable-workflow call (coalesce: base-coalesce.yml) cannot name an environment and gets
                    # no writer secret: it passes none down.
                    self.assertNotIn("secrets", job, "a reusable-workflow call passes no cache-writer secret")
                    continue
                self.assertEqual(workflow_jobs.resolve(job).environment, {"name": NEXT_WRITER})
        # One lane per pool, not one for the workflow: seed run 39396578253 sat queued on
        # blacksmith-12vcpu-macos-26 from 08:53 to past 20:50 on 2026-10-20 while holding the
        # workflow's group, so the next 299 pushes' seeds were cancelled pending and none landed.
        if "concurrency" in seed:
            self.assertFalse(seed["concurrency"].get("cancel-in-progress", True),
                             "coalescing push concurrency never cancels a running seed")
        lane = seed["jobs"]["seed"]["concurrency"]
        self.assertIn("matrix.pool", lane["group"])
        self.assertFalse(lane.get("cancel-in-progress", True),
                         "a running seed finishes; a newer push only replaces the pending one")

    def test_seed_saves_what_the_fast_tier_restores(self):
        build = self.seed()["jobs"]["seed"]
        steps = build["steps"]
        saves = [s for s in steps if is_cache_save(s)]
        key_id = steps[index_of(steps, lambda s: "scripts/cmux-next/fast-tier-cache-key.sh" in s.get("run", ""))]["id"]
        self.assertEqual([s["with"]["path"] for s in saves],
                         ["${{ matrix.workspace }}/" + FAST_CACHE_DIRS["home"],
                          "${{ matrix.workspace }}/" + FAST_CACHE_DIRS["swift"]],
                         "the swift archive, whose pointer readers follow, goes last; each at its pool's path")
        for name, save in zip(("home", "swift"), saves):
            with self.subTest(name=name):
                self.assertEqual(save["with"]["key"], "${{ steps.%s.outputs.%s-key }}" % (key_id, name))
                self.assertEqual(save["with"]["backend"], "r2")
                self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", save.get("if", ""))
                self.assertIn("github.event_name == 'push'", save.get("if", ""))
        record = index_of(steps, lambda s: "e2e_warm_derived_data.py record" in s.get("run", ""))
        tier = index_of(steps, lambda s: "scripts/cmux-next/fast-tier.py" in s.get("run", ""))
        self.assertLess(record, tier)
        self.assertIn("--kind swift", steps[tier]["run"], "the seed builds what the Mac fast tier builds")
        self.assertNotIn("--kind script", steps[tier]["run"], "portable entries run with cargo")
        self.assertNotIn("setup-cmux-tui-rust", yaml.safe_dump(build), "nothing restores a Mac cargo seed")
        self.assertLess(tier, steps.index(saves[0]))
        self.assertIn(FAST_CACHE_MANIFEST, steps[record]["run"])
        # The seed runs once per pool the fast tier restores a seed on, from the due job's matrix:
        # the key holds the workspace path, so each pool needs its own seed. Only Blacksmith
        # restores one: no GitHub-hosted pool (Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE
        # THE SLOWEST THINGS"), and the owned minis keep their builds on their own SSD.
        self.assertEqual(build["strategy"]["matrix"], {"include": "${{ fromJSON(needs.due.outputs.pools) }}"})
        self.assertIs(build["strategy"].get("fail-fast"), False)
        # The pools come from due's output at run time, so the runner is the matrix's, read by no resolver here.
        self.assertTrue(any("matrix.runner" in part for part in workflow_jobs.resolve(build).runs_on_unresolved),
                        workflow_jobs.resolve(build).runs_on_unresolved)
        self.assertIn("needs.due.outputs.pools != '[]'", build.get("if", ""))
        guard = steps[index_of(steps, lambda s: "matrix.workspace" in json.dumps(s))]
        self.assertLess(steps.index(guard), steps.index(saves[0]), "a seed whose workspace is not its pool's never saves")
        pools = {p["pool"]: p for p in json.loads(job_env(self.seed()["jobs"]["due"])["SEED_POOLS"])}
        # 6 vCPU, not 12: the 12 vCPU label runs about five jobs at once and the
        # cascade fills it first, so a seed pinned there sat queued (run 39351410275).
        # cmux#68244 moved the seed pools off Blacksmith onto the owned cmux-mac label.
        self.assertEqual(pools["blacksmith"]["runner"], "cmux-mac")
        # blacksmith-root2: the same seed at the owned minis' second seed root's path (owned_spm_scratch).
        self.assertEqual(set(pools), {"blacksmith", "blacksmith-root2", "blacksmith-root3"}, "no GitHub-hosted seed pool")
        self.assertEqual(pools["blacksmith-root3"]["workspace"], "/Users/runner/_work/cmux-3/cmux")
        self.assertEqual(pools["blacksmith-root3"]["runner"], "cmux-mac")
        self.assertEqual(pools["blacksmith"]["workspace"], "/Users/runner/_work/cmux/cmux")
        self.assertEqual(pools["blacksmith-root2"]["workspace"], "/Users/runner/_work/cmux-2/cmux")
        self.assertEqual(pools["blacksmith-root2"]["runner"], "cmux-mac")

    def test_a_seed_key_names_the_path_its_restore_writes(self):
        """fast-tier-cache-key.sh keys the path in CMUX_FAST_CACHE_WORKSPACE (else GITHUB_WORKSPACE); its ROOT
        argument only says which tree to read. A job that restores the seed at the owned seed root must key that
        root, or the key holds the runner's checkout path and no restore matches: generated files passed the root
        as SEED_KEY_WORKSPACE and built cold on every mini (r2 "no entry", 2026-11-22)."""
        root = "${{ steps.spm-root.outputs.root || github.workspace }}"
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        checked = []
        for name, job in jobs.items():
            steps = job.get("steps") or []
            keys = [s for s in steps if "scripts/cmux-next/fast-tier-cache-key.sh" in str(s.get("run", ""))]
            at_root = any(is_cache_restore(s) and "steps.spm-root.outputs.root" in str(s.get("with", {}).get("path", ""))
                          for s in steps)
            for step in keys:
                if not at_root:
                    continue
                checked.append(name)
                with self.subTest(job=name):
                    self.assertEqual(step.get("env", {}).get("CMUX_FAST_CACHE_WORKSPACE"), root,
                                     "the key's place is the root the restore writes, not the runner's checkout")
        self.assertIn("generated-files", checked)
        self.assertIn("fast-tier", checked)

    def test_seed_key_matches_the_fast_tier_key_for_one_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / "Packages/macOS/A").mkdir(parents=True)
            (repo / "cmux-tui").mkdir()
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "Packages/macOS/A/Package.swift").write_text("// swift-tools-version:6.0\n")
            (repo / "Packages/macOS/A/Package.resolved").write_text("{}\n")
            (repo / "Packages/macOS/A/Source.swift").write_text("let a = 1\n")
            (repo / "cmux-tui/Cargo.lock").write_text("version = 4\n")
            (repo / "scripts/ci/swiftpm-cache-layout").write_text("2\n")
            git = lambda *args: subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()
            commit = lambda message, *paths: (paths and git("add", *paths), git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", message))
            git("init", "-q")
            git("add", ".")
            git("update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,ghostty-next")
            commit("base")

            def keys(**overrides) -> dict[str, str]:
                env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "RUNNER_", "CMUX_FAST_CACHE_"))}
                env.update({"CMUX_FAST_CACHE_XCODE_VERSION": "Xcode 26.6\nBuild version 17F1",
                            "PATH": "/usr/bin:/bin", "GITHUB_WORKSPACE": "/Users/runner/_work/cmux/cmux",
                            "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64", "GITHUB_SHA": "abc123"})
                env.update(overrides)
                out = subprocess.run(["bash", str(CACHE_KEY_SCRIPT), str(repo)], env=env, check=True, capture_output=True, text=True).stdout
                return github_outputs(out)

            base = keys()
            self.assertEqual(sorted(base), sorted(["inputs"] + [f"{d}-{kind}" for d in FAST_CACHE_DIRS for kind in ("prefix", "key", "restore-keys")]))
            stems = set()
            for name in FAST_CACHE_DIRS:
                self.assertTrue(base[f"{name}-prefix"].startswith(f"cmux-next-fast-v4-{name}-macOS-ARM64-"), base)
                self.assertEqual(base[f"{name}-key"], base[f"{name}-prefix"] + "abc123")
                self.assertRegex(base[f"{name}-key"], r"^[A-Za-z0-9._-]+$", "r2-cache.sh's key alphabet")
                stems.add(base[f"{name}-prefix"].removeprefix(f"cmux-next-fast-v4-{name}-"))
                # Restore order: this package graph's newest seed, any package graph's at this toolchain
                # and path (SwiftPM rebuilds what the new manifests changed), then the v3 seed of this graph.
                exact, near, v3 = base[f"{name}-restore-keys"].splitlines()
                self.assertEqual(exact, base[f"{name}-prefix"])
                self.assertTrue(exact.startswith(near) and exact == f"{near}{base['inputs']}-", (exact, near))
                self.assertRegex(v3, rf"^cmux-next-fast-v3-{name}-macOS-ARM64-[0-9a-f]{{16}}-{base['inputs']}-[0-9a-f]{{12}}-$")
                for line in (exact, near, v3):
                    self.assertRegex(line, r"^[A-Za-z0-9._-]+-$", "a dash-terminated prefix r2-cache.sh publishes a pointer for")
            self.assertEqual(len(stems), 1, "one stem: the home key follows the swift seed's commit")
            prefix = base["swift-prefix"]
            near = base["swift-restore-keys"].splitlines()[1]
            self.assertEqual(keys(GITHUB_SHA="def456")["swift-prefix"], prefix, "a newer commit is a fallback, not a miss")
            for change in ({"CMUX_FAST_CACHE_XCODE_VERSION": "Xcode 26.7"}, {"GITHUB_WORKSPACE": "/Users/runner/work/cmux/cmux"}):
                with self.subTest(change=change):
                    self.assertNotEqual(keys(**change)["swift-prefix"], prefix)
            (repo / "Packages/macOS/A/Source.swift").write_text("let a = 2\n")
            commit("source", "Packages/macOS/A/Source.swift")
            self.assertEqual(keys()["swift-prefix"], prefix, "a source edit reuses the seed; replay rebuilds what changed")
            before = keys()["swift-prefix"]
            (repo / "Packages/macOS/A/Package.resolved").write_text("{\"pins\": []}\n")
            commit("resolved", "Packages/macOS/A/Package.resolved")
            self.assertNotEqual(keys()["swift-prefix"], before)
            self.assertEqual(keys()["swift-restore-keys"].splitlines()[1], near,
                             "a manifest change still restores the newest seed at this toolchain and path")
            # The cargo entries left the Mac: Rust, Cargo and ghostty-next no longer key its seed,
            # and the script needs no rustc (the Mac job sets up no Rust).
            before = keys()["swift-prefix"]
            (repo / "cmux-tui/Cargo.lock").write_text("version = 5\n")
            commit("lock", "cmux-tui/Cargo.lock")
            git("update-index", "--cacheinfo", "160000,2222222222222222222222222222222222222222,ghostty-next")
            commit("ghostty")
            self.assertEqual(keys()["swift-prefix"], before)

    def test_a_cold_seed_root_with_no_git_still_keys(self):
        """A cold owned seed root (owned_spm_scratch.py lease: "starts cold") is a build directory with no .git. The
        mac job passed it as ROOT, and `git ls-files` there failed "Compute fast-tier cache keys" with "fatal: not a
        git repository" (cmux run 46113542594, cmux13s-mac-mini-glaeda-11, 2026-11-28). The key reads the manifests
        from the checkout the step runs in and still keys the seed root's path."""
        with tempfile.TemporaryDirectory() as tmp:
            repo, seed = Path(tmp) / "repo", Path(tmp) / "seed-root"
            (repo / "Packages/macOS/A").mkdir(parents=True)
            (repo / "scripts/ci").mkdir(parents=True)
            seed.mkdir()
            (repo / "Packages/macOS/A/Package.swift").write_text("// swift-tools-version:6.0\n")
            (repo / "Packages/macOS/A/Package.resolved").write_text("{}\n")
            (repo / "scripts/ci/swiftpm-cache-layout").write_text("2\n")
            git = lambda *args: subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True)
            git("init", "-q")
            git("add", ".")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
            env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "RUNNER_", "CMUX_FAST_CACHE_"))}
            env.update({"CMUX_FAST_CACHE_XCODE_VERSION": "Xcode 27.2", "PATH": "/usr/bin:/bin", "RUNNER_OS": "macOS",
                        "RUNNER_ARCH": "ARM64", "GITHUB_SHA": "abc123", "GITHUB_WORKSPACE": str(repo),
                        "CMUX_FAST_CACHE_WORKSPACE": str(seed)})
            run = lambda root: subprocess.run(["bash", str(CACHE_KEY_SCRIPT), str(root)], cwd=repo, env=env,
                                              capture_output=True, text=True)
            cold, warm = run(seed), run(repo)
            self.assertEqual(cold.returncode, 0, cold.stderr)
            self.assertIn("no git work tree", cold.stderr)
            self.assertEqual(cold.stdout, warm.stdout, "same commit, same place: the same key from either tree")

    def test_seed_is_due_only_when_the_newest_seed_is_old(self):
        def due(objects: list[dict], now: str = "2026-10-19T22:00:00Z") -> str:
            with tempfile.TemporaryDirectory() as tmp:
                listing = Path(tmp) / "objects.json"
                listing.write_text(json.dumps(objects))
                return subprocess.run([sys.executable, "-I", str(SEED_DUE_SCRIPT), "--minutes", "30", "--now", now,
                                       "--listing", str(listing)], check=True, capture_output=True, text=True).stdout.strip()

        swift = lambda modified, name="cmux-next-fast-v4-swift-macOS-ARM64-a-b-c-abc": {
            "key": f"v1/macOS-ARM64/objects/{name}.tar.zst", "last_modified": modified}
        self.assertEqual(due([]), "due=true")
        self.assertEqual(due([swift("2026-10-19T21:45:00.000Z")]), "due=false")
        self.assertEqual(due([swift("2026-10-19T21:20:00.000Z")]), "due=true")
        self.assertEqual(due([swift("2026-10-19T21:20:00.000Z"), swift("2026-10-19T21:50:00.000Z")]), "due=false")
        self.assertEqual(due([swift("2026-10-19T21:59:00.000Z", name="cmux-next-fast-v4-cargo-macOS-ARM64-a-b-c-abc")]), "due=true",
                         "the swift archive is written last; only it marks a finished seed")
        self.assertEqual(due([{"key": "v1/macOS-ARM64/latest/cmux-next-fast-v4-swift-", "last_modified": "2026-10-19T21:59:00.000Z"}]),
                         "due=true", "pointers are not archives")

    def test_each_pool_is_due_on_its_own_seeds(self):
        """A fresh seed at one workspace path does not make another path's pool fresh: their keys differ."""
        import hashlib
        place = lambda path: hashlib.sha256(path.encode()).hexdigest()[:12]
        hosted, blacksmith = "/Users/runner/work/cmux/cmux", "/Users/runner/_work/cmux/cmux"
        # Two paths, as two pools would have them; "other" is a fixture, not a live pool.
        pools = [{"pool": "other", "runner": "blacksmith-12vcpu-macos-26", "workspace": hosted},
                 {"pool": "blacksmith", "runner": "blacksmith-6vcpu-macos-26", "workspace": blacksmith}]
        swift = lambda modified, path: {
            "key": f"v1/macOS-ARM64/objects/cmux-next-fast-v4-swift-macOS-ARM64-0123456789abcdef-{place(path)}-fedcba9876543210-abc.tar.zst",
            "last_modified": modified}

        def due(objects: list[dict]) -> list[str]:
            with tempfile.TemporaryDirectory() as tmp:
                listing = Path(tmp) / "objects.json"
                listing.write_text(json.dumps(objects))
                out = subprocess.run([sys.executable, "-I", str(SEED_DUE_SCRIPT), "--minutes", "30", "--now", "2026-10-19T22:00:00Z",
                                      "--listing", str(listing), "--pools", json.dumps(pools)],
                                     check=True, capture_output=True, text=True).stdout.strip()
            self.assertTrue(out.startswith("pools="), out)
            chosen = json.loads(out.removeprefix("pools="))
            for entry in chosen:
                self.assertIn(entry, pools, "a due pool keeps its runner and workspace")
            return [entry["pool"] for entry in chosen]

        self.assertEqual(due([]), ["other", "blacksmith"])
        self.assertEqual(due([swift("2026-10-19T21:50:00Z", blacksmith)]), ["other"])
        self.assertEqual(due([swift("2026-10-19T21:50:00Z", hosted)]), ["blacksmith"])
        self.assertEqual(due([swift("2026-10-19T21:50:00Z", hosted), swift("2026-10-19T21:40:00Z", blacksmith)]), [])
        self.assertEqual(due([swift("2026-10-19T21:00:00Z", hosted), swift("2026-10-19T21:40:00Z", blacksmith)]), ["other"])

    def test_a_manifest_change_seeds_its_own_prefix_at_once(self):
        """A seed is due when no seed carries this push's package inputs, however fresh another prefix's seed is.

        cmux#38170 (run 42439414440): the 02:28Z merge 9b6dd559c76 changed the package manifests (inputs
        2d3c58426a71203a). A seed under the earlier inputs was under 30 minutes old, so no seed was due. At 03:01
        daemon tests restored nothing on Blacksmith 6 vCPU ("miss_or_unavailable"), built for 29 minutes cold,
        and ran out its 60. The manifests changed 9 times in the 7 hours before."""
        import hashlib
        workspace = "/Users/runner/_work/cmux/cmux"
        place = hashlib.sha256(workspace.encode()).hexdigest()[:12]
        pools = [{"pool": "blacksmith", "runner": "blacksmith-6vcpu-macos-26", "workspace": workspace}]
        old, new = "b5d64095f7cfdaef", "2d3c58426a71203a"
        swift = lambda modified, inputs: {
            "key": f"v1/macOS-ARM64/objects/cmux-next-fast-v4-swift-macOS-ARM64-18730ed2ae28a2c9-{place}-{inputs}-abc.tar.zst",
            "last_modified": modified}

        def due(objects: list[dict], *extra: str) -> list[str]:
            with tempfile.TemporaryDirectory() as tmp:
                listing = Path(tmp) / "objects.json"
                listing.write_text(json.dumps(objects))
                out = subprocess.run([sys.executable, "-I", str(SEED_DUE_SCRIPT), "--minutes", "30", "--now", "2026-11-08T02:30:00Z",
                                      "--listing", str(listing), "--pools", json.dumps(pools), *extra],
                                     check=True, capture_output=True, text=True).stdout.strip()
            return [entry["pool"] for entry in json.loads(out.removeprefix("pools="))]

        fresh_old = [swift("2026-11-08T02:20:00Z", old)]
        self.assertEqual(due(fresh_old, "--inputs", new), ["blacksmith"], "no seed has this push's inputs: seed now")
        self.assertEqual(due(fresh_old, "--inputs", old), [], "this push's inputs have a fresh seed")
        self.assertEqual(due([swift("2026-11-08T01:50:00Z", new)], "--inputs", new), ["blacksmith"], "an old seed is due as before")
        # No inputs read (the due job could not hash them): any prefix's seed counts, as before.
        self.assertEqual(due(fresh_old), [])
        self.assertEqual(due(fresh_old, "--inputs", ""), [])

    def test_the_due_job_hashes_the_inputs_the_seed_keys_hold(self):
        """The due job reads this push's package inputs with fast-tier-cache-key.sh, the seed's own key script."""
        workflow = load_yaml((ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml").read_text(encoding="utf-8"))
        due = workflow["jobs"]["due"]
        checkout = due["steps"][0]["with"]["sparse-checkout"]
        self.assertIn("scripts/cmux-next/fast-tier-cache-key.sh", checkout)
        run = next(step for step in due["steps"] if step.get("id") == "due")["run"]
        self.assertIn("scripts/cmux-next/fast-tier-cache-key.sh", run)
        self.assertIn("--inputs", run)
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            (repo / "Packages/macOS/A").mkdir(parents=True)
            (repo / "Packages/macOS/A/Package.swift").write_text("// swift-tools-version: 6.2\n")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(repo / "out"), "GITHUB_SHA": "abc"})
            script = re.search(r"(?s)inputs=\"\$\((.*?)\)\"", run).group(1)
            got = subprocess.run(["/bin/bash", "-c", script.replace("scripts/cmux-next/", str(ROOT / "scripts/cmux-next") + "/")],
                                 cwd=repo, env=env, check=True, capture_output=True, text=True).stdout.strip()
            keys = github_outputs(subprocess.run(
                [str(ROOT / "scripts/cmux-next/fast-tier-cache-key.sh")], cwd=repo, check=True, capture_output=True, text=True,
                env={**env, "CMUX_FAST_CACHE_XCODE_VERSION": "Xcode 26.6"}).stdout)
            self.assertRegex(got, r"^[0-9a-f]{16}$")
            self.assertTrue(keys["swift-prefix"].endswith(f"-{got}-"), "the same inputs field the seed's key holds")

    def test_receipt_names_the_seed_a_prefix_restore_picked(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            (root / "bin/pass.sh").write_text("exit 0\n")
            (root / "registry.json").write_text(json.dumps({"entries": [
                {"name": "pass", "kind": "script", "path": "bin/pass.sh", "args": [], "owner": "op-test", "bead": "cx-test"}]}))
            (root / "quarantine.json").write_text('{"entries": []}')
            receipt = root / "receipt.json"
            env = dict(os.environ, CMUX_FAST_SWIFT_CACHE_KEY="cmux-next-fast-v3-swift-x-new", CMUX_FAST_SWIFT_CACHE_HIT="false",
                       CMUX_FAST_CACHE_MATCHED_KEY="cmux-next-fast-v3-swift-x-old")
            subprocess.run([sys.executable, "-I", str(FAST_TIER_SCRIPT), "--root", str(root), "--registry", str(root / "registry.json"),
                            "--quarantine", str(root / "quarantine.json"), "--receipt", str(receipt)],
                           env=env, check=True, capture_output=True, text=True)
            cache = json.loads(receipt.read_text())["cache"]
            self.assertEqual(cache["matched_key"], "cmux-next-fast-v3-swift-x-old")
            self.assertFalse(cache["swift"]["exact_hit"])


class FastTierTriggers(unittest.TestCase):
    def test_a_fast_tier_registry_change_runs_the_workflow(self):
        """A PR that only adds a fast-tier entry (#20232) must run the tier it changes."""
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        triggers = document.get("on", document.get(True))
        for event in ("pull_request", "push"):
            paths = triggers[event]["paths"]
            for path in ("scripts/cmux-next/fast-tier.py", "scripts/cmux-next/fast-tier.json",
                         "scripts/cmux-next/quarantine.json", "scripts/cmux-next/tests/fast-tier.test.sh"):
                self.assertTrue(any(fnmatch.fnmatch(path, pattern) for pattern in paths), f"{event}: {path}")


class NightlyControlPushAdmission(unittest.TestCase):
    def release_compile_requested(self, changed_path):
        document = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))
        triggers = document.get("on", document.get(True))
        if not any(fnmatch.fnmatchcase(changed_path, pattern) for pattern in triggers["push"]["paths"]):
            return False
        result = subprocess.run(
            [sys.executable, str(ROOT / "scripts/ci/cmux_next_route.py"), "--event", "push"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        )
        return "native=true" in result.stdout.splitlines()

    def test_a_merged_nightly_repair_can_get_its_exact_release_compile(self):
        # #21144 repaired publication but changed only nightly.yml and its tests.
        # No push workflow ran, so the exact-SHA promotion guard could never admit it.
        for changed_path in (
            ".github/workflows/nightly.yml",
            "scripts/ci/nightly_version.py",
            "scripts/ci/find-nightly-next-recovery.py",
            "scripts/ci/notarize-nightly-dmg.sh",
            "scripts/ci/publish-release-assets.py",
            "scripts/ci/finalize-release.py",
            "scripts/ci/upload-r2-object.py",
            "scripts/ci/update-release-tag.py",
            "scripts/ci/signing-keychain.sh",
            "scripts/ci/download-run-artifact.py",
            "scripts/import-apple-developer-id-intermediates.sh",
            "scripts/apple-developer-id-certs/DeveloperIDG2CA.cer",
            "scripts/prune_nightly_release_assets.py",
        ):
            with self.subTest(changed_path=changed_path):
                self.assertTrue(self.release_compile_requested(changed_path), changed_path)

    def test_unrelated_ci_changes_do_not_request_a_release_compile(self):
        # Since #49046 the push trigger takes every pull_request path (scripts/ci/** too: a pull request skips
        # the checks, its push runs them), so only a path neither trigger lists starts no push run.
        self.assertFalse(self.release_compile_requested("docs/ci/merge-main.md"))
        self.assertFalse(self.release_compile_requested("scripts/ci-health-report.py"))


FAST_TIER_FORK_CLAUSE = (
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository "
    "&& 'macos-26' || "
)
FAST_LANE_CLAUSE = (
    "needs.macos-placement.outputs.fast_runner != '' && "
    "github.run_attempt == 1 && needs.macos-placement.outputs.fast_runner || "
)
# While fast-tier-fleet (Linux, note-560) or its Mac fallback ran, the fast tier only reports its verdict from Linux (GatewayRunsOnlyTheFleetClient);
# a step still queued (verdict `queued`) hands it back, and it runs on Blacksmith macOS.
# The hand-back takes the side lane label, else the Blacksmith pool, as every owned fallback does (cmux#75070
# folded vars.CI_BLACKSMITH_MACOS and vars.CI_SIDE_LANE_LABELS, set nowhere, out of the expression).
# Under `pr-rescue` a re-run reaches Blacksmith macOS only through the placement's dead-aware retry label
# (cmux#44966: the plain fallback queued re-runs on a Blacksmith label with no runner online).
FAST_TIER_REPORT_CLAUSE = (
    "(contains(fromJSON('[\"success\",\"failure\",\"cancelled\"]'), needs.fast-tier-mac-fleet.result) "
    "&& needs.fast-tier-mac-fleet.outputs.verdict != 'queued' || "
    "contains(fromJSON('[\"success\",\"failure\",\"cancelled\"]'), needs.fast-tier-fleet.result) "
    "&& needs.fast-tier-fleet.outputs.verdict != 'queued' && needs.fast-tier-fleet.outputs.verdict != 'unavailable') "
    # cmux#80765 rung this report-only Linux arm: attempt 1 stays on cmux-linux, a re-run spills to Namespace
    # (cmux#80361). The fast tier holds no secret off main, so the spill is allowed (tests/test_ci_owned_linux_spill.py).
    "&& (github.run_attempt == 1 && 'cmux-linux' || 'nscloud-ubuntu-24.04-amd64-4x16') || "
    "(needs.fast-tier-mac-fleet.outputs.verdict || needs.fast-tier-fleet.outputs.verdict) == 'queued' && vars.CI_PR_POOL_OWNED == '1' && format('cmux-{0}-{1}-mac', github.run_id, github.run_attempt) || "
    "(needs.fast-tier-mac-fleet.outputs.verdict || needs.fast-tier-fleet.outputs.verdict) == 'queued' && "
    "(vars.CI_SIDE_LANE_RUNNER || fromJSON(vars.RUNNER_POOLS).macos_26) || "
)


class FastTierRunner(unittest.TestCase):
    def test_the_fast_lane_label_comes_after_the_fork_clause(self):
        """The placement's fast_runner (vars.CI_FAST_LANE_RUNNER while one of its runners is idle)
        gives the fast tier its own owned runner label. A fork pull request must take its hosted
        label before it is read, and with it empty the route is the one every cascaded job has."""
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["fast-tier"]
        runs_on = one_runs_on(job)
        self.assertIn(FAST_LANE_CLAUSE, runs_on)
        self.assertLess(runs_on.index(FAST_TIER_FORK_CLAUSE), runs_on.index("outputs.fast_runner"))
        self.assertTrue(runs_on.index(FAST_TIER_FORK_CLAUSE) + len(FAST_TIER_FORK_CLAUSE) == runs_on.index(FAST_LANE_CLAUSE))
        self.assertIn(FAST_LANE_CLAUSE + FAST_TIER_REPORT_CLAUSE, runs_on)
        # The owned side lane route; the cascade's side-or-Blacksmith reads read the variable earlier as well.
        side = runs_on.index("vars.CI_PR_POOL_OWNED == '1' && vars.CI_SIDE_LANE_RUNNER")
        self.assertLess(runs_on.index("outputs.retry_runner"), side)
        self.assertLess(runs_on.index("outputs.deferred_runner"), side)
        self.assertIn("outputs.owned_jobs", runs_on)
        self.assertIn("outputs.retry_runner", runs_on)
        # No env value mirrors runs-on with the old route.
        for value in job_env(job).values():
            self.assertNotIn("CI_SIDE_LANE_RUNNER", str(value))


class ReservedLaneLabels(unittest.TestCase):
    """No runs-on waits on one small reserved pool with no way off it (rulebook: "No job waits on one
    reserved machine"; 2026-10-25, 15 runs' fast tiers queued an hour behind the two runners left on
    glaeda-fast-light-xcode-26.6). A reserved lane's label reaches a runs-on only through a placement
    output that names it while one of its runners is idle; reading the variable there is refused."""

    # Variables naming one reserved owned lane, and the runs-on still reading one directly, with why.
    RESERVED = ("CI_FAST_LANE_RUNNER", "CI_SESSION_LANE_RUNNER")
    # Empty since cmux#75070 folded generated-files' read of vars.CI_SESSION_LANE_RUNNER (set nowhere) out.
    DIRECT: dict = {}

    def test_no_runs_on_reads_a_reserved_lane_variable(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        found = {(name, variable) for name, job in jobs.items() for variable in self.RESERVED
                 if (route_text := runs_on_text(job)) is None or f"vars.{variable}" in route_text}
        self.assertEqual(found, set(self.DIRECT))

    def test_the_fast_tier_takes_its_label_only_while_the_placement_saw_it_idle(self):
        runs_on = one_runs_on(load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["fast-tier"])

        def context(fast="", side="glaeda-side-std-xcode-26.6", attempt=1, actor="someone", **outputs):
            values = {
                "github.repository_owner": "manaflow-ai",
                "github.repository": "manaflow-ai/cmux",
                "github.event_name": "pull_request",
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                "github.run_attempt": attempt,
                "github.triggering_actor": actor,
                "vars.CI_PR_POOL_OWNED": "1",
                "vars.CI_FAST_LANE_RUNNER": "glaeda-fast-light-xcode-26.6",
                "vars.CI_SIDE_LANE_RUNNER": side,
                "needs.macos-placement.outputs.fast_runner": fast,
                "needs.macos-placement.outputs.runner": side,
                "needs.macos-placement.outputs.placed_attempt": str(attempt),
                "needs.macos-placement.outputs.retry_jobs": " fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files ",
            }
            values.update({f"needs.macos-placement.outputs.{key}": value for key, value in outputs.items()})
            return values

        fast = "glaeda-fast-light-xcode-26.6"
        self.assertEqual(evaluate(runs_on, context(fast)), fast)
        # An available cascade slot takes the side lane label first (cmux#75070: the Blacksmith switch was never
        # `on`); with no side label it is the Blacksmith pool.
        self.assertEqual(evaluate(runs_on, context(blacksmith_6_jobs=" fast-tier ")), "glaeda-side-std-xcode-26.6")
        self.assertEqual(evaluate(runs_on, context(side="", blacksmith_6_jobs=" fast-tier ")), "blacksmith-6vcpu-macos-26")
        # An old placement's hosted reading is never read (Leo, 2026-10-27: no GitHub-hosted Mac).
        self.assertEqual(evaluate(runs_on, context(hosted_jobs=" fast-tier ", hosted_runner="macos-26")),
                         "glaeda-side-std-xcode-26.6")
        self.assertEqual(evaluate(runs_on, context()), "glaeda-side-std-xcode-26.6")
        # Only a current allocation can select the generic side route.
        self.assertEqual(evaluate(runs_on, context(owned_jobs=" fast-tier ")), "glaeda-side-std-xcode-26.6")
        self.assertEqual(evaluate(runs_on, context(owned_jobs=" fast-tier ", placed_attempt="0")),
                         "glaeda-side-std-xcode-26.6")
        # The rescue's overflow attempt never goes back to the fast label.
        self.assertEqual(evaluate(runs_on, context(fast, attempt=2, actor="github-actions[bot]",
                                                   retry_runner="blacksmith-6vcpu-macos-26")),
                         "blacksmith-6vcpu-macos-26")
        # A person's re-run cannot reuse the owned label; it falls to the side lane route. macos-placement never runs on
        # it (its `if`), so its reading is attempt 1's, carried, or none.
        for placed in ("1", ""):
            self.assertEqual(evaluate(runs_on, context(fast, attempt=2, placed_attempt=placed)),
                             "glaeda-side-std-xcode-26.6")
        # A person's later re-run carries attempt 1's reading: the side lane route, as above.
        self.assertEqual(evaluate(runs_on, context(fast, attempt=4, actor="someone", placed_attempt="1")),
                         "glaeda-side-std-xcode-26.6")
        for actor in ("github-actions[bot]", "cmux-bot[bot]"):
            with self.subTest(actor=actor):
                # The bot's later attempts are placed afresh (macos-placement runs on every bot attempt), so the
                # attempt's own reading decides: its cascade slot (side label first), else the side route it placed the job on.
                self.assertEqual(evaluate(runs_on, context(fast, attempt=4, actor=actor,
                                                           blacksmith_6_jobs=" fast-tier ")),
                                 "glaeda-side-std-xcode-26.6")
                self.assertEqual(evaluate(runs_on, context(fast, attempt=5, actor=actor)),
                                 "glaeda-side-std-xcode-26.6")
                # A carried reading (placement did not run in this attempt) never takes the owned label.
                self.assertEqual(evaluate(runs_on, context(fast, attempt=4, actor=actor, placed_attempt="1")),
                                 "glaeda-side-std-xcode-26.6")


class GeneratedFilesRunner(unittest.TestCase):
    def test_session_lane_is_only_used_after_trust_checks_and_outside_prs(self):
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["generated-files"]
        context = {
            "github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
            "github.event_name": "push", "github.run_attempt": 1,
            "needs.macos-placement.outputs.placed_attempt": "1", "vars.CI_PR_POOL_OWNED": "1",
            # The session label comes only from the placement's reading (cmux#75070 folded the unset
            # vars.CI_SESSION_LANE_RUNNER out); with none, the push takes the GUI lane.
            "needs.macos-placement.outputs.gui_runner": "glaeda-gui-std-xcode-26.6",
            "vars.CI_SIDE_LANE_RUNNER": "glaeda-side-std-xcode-26.6",
        }
        self.assertEqual(evaluate(one_runs_on(job), context), "glaeda-gui-std-xcode-26.6")
        context["needs.macos-placement.outputs.session_runner"] = "glaeda-session-light-xcode-26.6"
        self.assertEqual(evaluate(one_runs_on(job), context), "glaeda-session-light-xcode-26.6")
        context["needs.macos-placement.outputs.free_session_runner"] = "glaeda-session-std-xcode-26.6"
        self.assertEqual(evaluate(one_runs_on(job), context), "glaeda-session-std-xcode-26.6")
        context["github.event_name"] = "pull_request"
        context["github.event.pull_request.head.repo.full_name"] = "manaflow-ai/cmux"
        self.assertEqual(evaluate(one_runs_on(job), context), "mac-std")
        context["github.event.pull_request.head.repo.full_name"] = "outside/cmux"
        self.assertEqual(evaluate(one_runs_on(job), context), "macos-26")
        context["github.repository_owner"] = "outside"
        self.assertEqual(evaluate(one_runs_on(job), context), "macos-26")
        self.assertEqual(job_env(job)["CMUX_NEXT_RUNNER"], label_copy(one_runs_on(job)))


from cmux_next_expr import DEFAULT_RUNNER_POOLS, _RunnerPools, _UnsetIsEmpty, evaluate  # noqa: E402,F401


class ChecksAndRouterTakeOneLabel(unittest.TestCase):
    """The checks job and the path router run on cmux-linux for every own-branch run, on every attempt.

    No placement job picks their runner (cmuxterm-hq decisions/junctions.md: one label for every own-branch Linux job,
    the pickers deleted). A fork's run and a fork pull request take
    GitHub-hosted Ubuntu.
    """

    def context(self, **extra) -> dict:
        return {"github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
                "github.event_name": "pull_request", "github.run_attempt": 1,
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux", **extra}

    def test_own_runs_take_cmux_linux_and_forks_keep_their_labels(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        for name in (JOB, "path_route"):
            runs_on = one_runs_on(jobs[name])
            with self.subTest(job=name):
                # The overflow switch tail is the one variable allowed (cmux#75392, cmux#75445); any other is not.
                self.assertNotIn("vars.", LINUX_OVERFLOW_SWITCH.sub("|| 'cmux-linux' }}", runs_on))
                self.assertNotIn("needs.", runs_on)
                # Switch on: an own run takes the overflow label; a fork never reads it.
                # path_route runs GitHub-hosted ubuntu-24.04 on pull_request (like pr-router.yml in #80333) so PRs
                # never queue behind the shared cmux-linux pool, and keeps cmux-linux on non-PR events; it reads no
                # vendor overflow variable.
                own = "cmux-linux"
                pr_own = "ubuntu-24.04" if name == "path_route" else own
                switched = {"vars.CI_OVERFLOW_LINUX": "overflow-linux"}
                want = pr_own if name == "path_route" else "overflow-linux"
                self.assertEqual(evaluate(runs_on, self.context(**switched)), want)
                self.assertEqual(evaluate(runs_on, self.context(**switched, **{"github.repository_owner": "someone"})),
                                 "ubuntu-24.04")
                for attempt in (1, 2, 3):
                    self.assertEqual(evaluate(runs_on, self.context(**{"github.run_attempt": attempt})), pr_own)
                self.assertEqual(evaluate(runs_on, self.context(**{"github.event_name": "push"})), own)
                self.assertEqual(evaluate(runs_on, self.context(**{"github.repository_owner": "someone"})),
                                 "ubuntu-24.04")
                fork_pr = self.context(**{"github.event.pull_request.head.repo.full_name": "someone/cmux"})
                self.assertEqual(evaluate(runs_on, fork_pr), "ubuntu-24.04")
        self.assertEqual(evaluate(str(jobs[JOB]["timeout-minutes"]), self.context()), 30)


class ReleaseCompileOnCmuxNextSwiftPullRequests(unittest.TestCase):
    """A PR that changes any CmuxNext package Swift file runs the Release compile; a web-only PR does not.

    #20543 left ordinary PRs only the Debug fast tier. A Release-only swift-frontend crash
    (EarlyPerfInliner on a main-actor generic class's isolated deinit, cx-ebm.59.5,
    PageCallDeadline.Once) then reached feat-cmux-next through a PR that changed CmuxNext
    Swift sources: Debug `swift build` cannot see an optimizer crash. Fixed in #20876.
    """

    def job(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["release-compile"]

    def context(self, changed: list[str], *, event: str = "pull_request", labels: tuple[str, ...] = (),
                head_repo: str = "manaflow-ai/cmux") -> dict:
        from cmux_next_route import outputs, route

        routed = outputs(route(ROOT, event, changed, set(labels)))
        context = {f"needs.path_route.outputs.{key}": value for key, value in routed.items()}
        context.update({
            "github.event_name": event,
            "github.ref": "refs/pull/1/merge" if event == "pull_request" else "refs/heads/feat-cmux-next",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_owner": "manaflow-ai",
            "github.event.pull_request.head.repo.full_name": head_repo,
            "github.event.pull_request.labels.*.name": list(labels),
            "needs.path_route.outputs.labels": "," + ",".join(labels) + ",",
            "github.run_attempt": 1,
            "github.triggering_actor": "someone",
            "needs.push-head-preflight.outputs.current": "true",
            # The cheap gate (note-cheap-gate): Linux cargo is not red.
            "needs.fast-tier-cargo.result": "success",
            "needs.release-compile-fast.result": "skipped",
            "needs.release-compile-fast.outputs.verdict": "",
            # The build fleet compiled a same-repository PR's head (PullRequestCompileOnTheBuildFleet).
            "needs.app-compile-fleet.outputs.verdict": "pass",
            # With macos-placement's outputs empty (it skipped), runs-on takes the shared route.
            "needs.macos-placement.outputs.runner": "",
            "vars.CI_PR_POOL_OWNED": "1",
            "vars.CI_SIDE_LANE_RUNNER": "shared-side-route",
            "vars.CI_NEXT_PROMOTE_POOL": "reserved-promotion-runner",
            "vars.MACOS_RUNNER_26": "hosted-macos",
        })
        return context

    def runs(self, context: dict) -> bool:
        return bool(evaluate(self.job()["if"], context))

    def test_a_superseded_base_push_skips_before_queueing(self):
        """A superseded push does not occupy the Release compile queue."""
        context = self.context([], event="push")
        context["needs.push-head-preflight.outputs.current"] = "false"
        context["github.run_id"] = "7"
        self.assertFalse(self.runs(context))
        # The side lane label, else the Blacksmith pool (cmux#75070: the Blacksmith switch was never `on`).
        self.assertEqual(evaluate(one_runs_on(self.job()), context), "shared-side-route")
        group = self.job()["concurrency"]
        self.assertEqual(evaluate(group["group"], context), "cmux-next-release-compile-7")
        self.assertIs(group["cancel-in-progress"], False)
        # A superseded pull request run is still skipped (its run is cancelled anyway), and so is a main push.
        for event, ref in (("pull_request", "refs/pull/1/merge"), ("push", "refs/heads/main")):
            with self.subTest(event=event, ref=ref):
                other = self.context(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift"], event=event)
                other["github.ref"] = ref
                other["needs.push-head-preflight.outputs.current"] = "false"
                self.assertFalse(self.runs(other))

    def test_a_cmuxnext_swift_pr_runs_the_release_compile_from_a_fork_or_with_full_ci(self):
        changed = ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift"]
        fork = self.context(changed, head_repo="someone/cmux")
        self.assertEqual(fork["needs.path_route.outputs.cmuxnext_swift"], "true")
        # A pull request does not compile Release. The feat-cmux-next push does.
        self.assertFalse(self.runs(fork))
        self.assertEqual(evaluate(one_runs_on(self.job()), fork), "macos-26")
        self.assertFalse(self.runs(self.context(changed)))
        labeled = self.context(changed, labels=("full-ci",))
        self.assertFalse(self.runs(labeled))
        # Never the reserved promotion runner on a PR, with macos-placement skipped.
        self.assertEqual(evaluate(one_runs_on(self.job()), labeled), "shared-side-route")
        self.assertEqual(evaluate(job_env(self.job())["CMUX_NEXT_RUNNER"], labeled), "shared-side-route")

    def test_a_same_repository_pr_runs_the_mac_release_compile_only_for_what_only_xcodebuild_sees(self):
        """With no build-fleet verdict, a same-repository PR's Mac Release compile (the CmuxNext package
        through xcodebuild) runs only for a MAC_RELEASE_INPUTS change; the base push compiles every merge."""
        source = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift"

        def unjudged(context: dict) -> dict:
            context["needs.app-compile-fleet.outputs.verdict"] = ""
            return context

        plain = unjudged(self.context([source]))
        self.assertEqual(plain["needs.path_route.outputs.native"], "true")
        self.assertEqual(plain["needs.path_route.outputs.mac_release"], "false")
        self.assertFalse(self.runs(plain))
        for changed in (["Packages/macOS/CmuxNext/Package.swift"], ["Packages/macOS/CmuxNext/Package.resolved"],
                        ["Packages/Shared/CmuxTheme/Package.swift"], ["scripts/ci/xcode-pins.txt"],
                        ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Resources/Assets.xcassets/Contents.json"]):
            with self.subTest(changed=changed):
                context = unjudged(self.context(changed))
                self.assertEqual(context["needs.path_route.outputs.mac_release"], "true")
                self.assertFalse(self.runs(context))
                context["needs.app-compile-fleet.outputs.verdict"] = "pass"
                self.assertFalse(self.runs(context))
        # The base push keeps the Mac Release compile. A pull request, including a fork, does not.
        self.assertTrue(self.runs(self.context([source], event="push")))
        self.assertFalse(self.runs(unjudged(self.context([source], head_repo="someone/cmux"))))
        place = next(step for step in load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["macos-placement"]["steps"]
                     if step.get("id") == "place")
        # With no gateway for the app compile, the Mac Release compile it falls back to takes the cascade.
        self.assertIn("needs.path_route.outputs.mac_release == 'true' && !(needs.app-compile-placement.outputs.gateway_attempt",
                      place["env"]["CASCADE_RUNS"])

    def test_a_full_ci_pr_head_the_fleet_compiled_takes_no_mac(self):
        """docs/ci/cmux-next-workflow-notes/2026-11-27-release-compile-pr-fleet-pass.md: with full-ci the build
        fleet's app compile is skipped, so a compile-status pass at the exact head stands in for the Mac."""
        self.assertIn("compile-status", self.job()["needs"])
        context = self.context(["Packages/macOS/CmuxNext/Package.swift"], labels=("full-ci",))
        context["github.event.pull_request.base.ref"] = "feat-cmux-next"
        context["needs.app-compile-fleet.outputs.verdict"] = ""
        for state in ("", "none", "fail", "awaiting_land", "running", "unavailable"):
            with self.subTest(state=state):
                context["needs.compile-status.outputs.state"] = state
                self.assertFalse(self.runs(context))
        context["needs.compile-status.outputs.state"] = "pass"
        self.assertFalse(self.runs(context))
        context["vars.CMUX_NEXT_PR_FLEET_PASS_SKIPS_MAC"] = "0"
        self.assertFalse(self.runs(context))
        fork = self.context(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift"], head_repo="someone/cmux")
        fork["needs.compile-status.outputs.state"] = "pass"
        self.assertFalse(self.runs(fork))

    def test_a_cef_shim_change_takes_the_mac_after_a_fleet_pass(self):
        """docs/ci/cmux-next-workflow-notes/2026-11-29-cef-shim-pr-compile.md: no Swift compile reads the CEF shim's
        sources, so the fleet's pass says nothing about them (#66874) and the Mac job's shim steps still run."""
        shim = "Packages/macOS/CmuxNext/CEFShim/src/shim_history_actor.mm"
        for changed in ([shim], ["Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"],
                        ["scripts/cmux-next/build-cef-shim.sh"], ["scripts/cmux-next/cef-manifest.json"],
                        [shim, "Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift"]):
            with self.subTest(changed=changed):
                context = self.context(changed)
                context["github.event.pull_request.base.ref"] = "feat-cmux-next"
                self.assertFalse(self.runs(context))
                context["needs.compile-status.outputs.state"] = "pass"
                self.assertFalse(self.runs(context))
                labeled = self.context(changed, labels=("full-ci",))
                labeled.update({"github.event.pull_request.base.ref": "feat-cmux-next",
                                "needs.app-compile-fleet.outputs.verdict": "",
                                "needs.compile-status.outputs.state": "pass"})
                self.assertFalse(self.runs(labeled))
                # Already red, or not handed to land yet: no Mac.
                for verdict in ("fail", "awaiting_land"):
                    context["needs.app-compile-fleet.outputs.verdict"] = verdict
                    self.assertFalse(self.runs(context))
        # A Swift-only head the fleet compiled still takes no Mac.
        swift = self.context(["Packages/macOS/CmuxNext/Package.swift"])
        swift["github.event.pull_request.base.ref"] = "feat-cmux-next"
        self.assertFalse(self.runs(swift))
        # The engine is fetched on whichever Mac took the job, and an unreadable engine is red, not a notice.
        fetch = next(step for step in self.job()["steps"] if step.get("id") == "cef")
        self.assertIn("needs.path_route.outputs.cef_shim == 'true'", fetch["if"])
        self.assertEqual(fetch["env"]["CEF_SHIM_CHANGED"], "${{ needs.path_route.outputs.cef_shim }}")
        script = (ROOT / "scripts/ci/cmux-next-steps/release-compile-fetch-the-chromium-engine.sh").read_text(encoding="utf-8")
        self.assertRegex(script, r'(?s)CEF_SHIM_CHANGED:-\}" == true \]\]; then.*::error.*exit 1\nelse')
        outputs = load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["path_route"]["outputs"]
        self.assertEqual(outputs["cef_shim"], "${{ steps.route.outputs.cef_shim }}")

    def test_fast_gate_is_the_first_compile_path_and_has_no_single_host_reservation(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        fast = jobs["release-compile-fast"]
        admitted = jobs["release-compile-fast-admission"]
        self.assertNotEqual(fast["name"], "cmux-next Release compile (Xcode 26)")
        self.assertEqual(admitted["name"], "cmux-next Release compile (Xcode 26)")
        # The admission job runs whenever the fast check ran without handing off to the Mac
        # fallback and is green only on pass, so a fleet error stays red under the gate name;
        # unavailable, or a fast check refused before a verdict, leaves it to the Mac fallback.
        for verdict, result, runs in (("pass", "success", True), ("unavailable", "success", False),
                                      ("fail", "success", True), ("", "failure", False), ("", "success", False),
                                      ("", "skipped", False), ("", "cancelled", False)):
            with self.subTest(verdict=verdict, result=result):
                context = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
                           "needs.release-compile-fast.result": result,
                           "needs.release-compile-fast.outputs.verdict": verdict}
                self.assertEqual(bool(evaluate(admitted["if"], context)), runs)
        self.assertIn('"$VERDICT" == pass && "$RESULT" == success', admitted["steps"][0]["run"])
        # A compile failure must not fail the fast job: a failed job is the refused case, and
        # its verdict output is what the admission job turns red.
        compile_step = next(step for step in fast["steps"] if step.get("id") == "compile")
        self.assertIs(compile_step.get("continue-on-error"), True)
        # An idle gateway runner from this attempt submits the check; otherwise a Linux runner reads the build
        # fleet's own Release (-Onone) compile of the push, fail closed on sha, repo, recipe and configuration.
        # A compile-status verdict with no hand-off needs no gateway: the Linux runner reads it (#49526).
        self.assertTrue(one_runs_on(fast).startswith(
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
            "!(needs.compile-status.result == 'success' && needs.compile-status.outputs.handoff == '') && "
            "needs.macos-placement.outputs.gateway_attempt == format('{0}', github.run_attempt) && "
            "needs.macos-placement.outputs.gateway_runner != '' && needs.macos-placement.outputs.gateway_runner || "),
            one_runs_on(fast))
        # The Linux route is the one own-branch Linux label (#48644).
        self.assertTrue(one_runs_on(fast).endswith(" || 'cmux-linux' }}"), one_runs_on(fast))
        run = next(step["run"] for step in fast["steps"] if step.get("id") == "compile")
        self.assertIn("compile-check --ref", run)
        self.assertIn("--app", run)
        self.assertIn('.recipe_version != 2 or .configuration != "release-onone"', run)
        self.assertEqual(compile_step["env"]["RESULTS"], "https://gh-events.cmux.com/compile-checks/v1")
        for name in ("release-compile-fast", "release-compile"):
            with self.subTest(job=name):
                self.assertNotIn("CI_NEXT_PROMOTE_POOL", one_runs_on(jobs[name]))

    def run_fast_linux_read(self, codes: list[str], reply: dict | None, remote_head: str = "a" * 40) -> tuple[str, str, float]:
        """Run the fast check's Linux route with a fake curl: each probe read prints the next code;
        the blocking read writes `reply` and prints 200 (or prints 404 when None)."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        run = next(step["run"] for step in jobs["release-compile-fast"]["steps"] if step.get("id") == "compile")
        with tempfile.TemporaryDirectory() as temp:
            bin_dir = Path(temp) / "bin"
            bin_dir.mkdir()
            (Path(temp) / "codes").write_text("\n".join(codes) + "\n")
            (Path(temp) / "reply.json").write_text(json.dumps(reply) if reply is not None else "")
            curl = bin_dir / "curl"
            curl.write_text(f"""#!/bin/bash
echo "$*" >> "{temp}/calls"
if [[ " $* " == *" -o /dev/null "* ]]; then
  code=$(head -1 "{temp}/codes"); sed -i.bak 1d "{temp}/codes"; printf '%s' "${{code:-404}}"
  [[ "${{code:-404}}" == 000 ]] && exit 7; exit 0
fi
[[ -s "{temp}/reply.json" ]] || {{ printf 404; exit 0; }}
while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && cp "{temp}/reply.json" "$2"; shift; done
printf 200
""")
            curl.chmod(0o755)
            # No-verdict reads also check the branch tip. Keep that read offline and
            # current by default, independent of the live branch and runner environment.
            git = bin_dir / "git"
            git.write_text(f"#!/bin/bash\nprintf '%s\\trefs/heads/feat-cmux-next\\n' '{remote_head}'\n")
            git.chmod(0o755)
            output = Path(temp) / "out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": temp,
                   "GITHUB_OUTPUT": str(output), "GATEWAY": "", "REF": "a" * 40, "REPO": "manaflow-ai/cmux",
                   "RESULTS": "https://results.invalid/compile-checks/v1", "PROBE_GAP": "0", "WAIT_SECONDS": "90",
                   "SEEN": "", "SUPERSEDED_GATE": "1", "STALE_PUSH_GATE": "1"}
            started = time.monotonic()
            # GitHub runs a `run:` step as `bash -e {0}`.
            result = subprocess.run(["bash", "-e", "-c", run], env=env, capture_output=True, text=True, timeout=60)
            elapsed = time.monotonic() - started
            calls = (Path(temp) / "calls").read_text() if (Path(temp) / "calls").exists() else ""
            return output.read_text() if output.exists() else "", result.stdout + calls, elapsed

    def test_fast_check_hands_off_at_once_when_the_results_service_is_down(self):
        # Two edge 530s (the controller's origin is down): no blocking read, the Mac fallback runs now.
        # WAIT_SECONDS is 90 and the step runs under a 60 s timeout, so a step that waited on the
        # service would time out here; the hand-off itself is the causal check, not its wall time.
        out, log, _ = self.run_fast_linux_read(["530", "530"], None)
        self.assertIn("verdict=unavailable", out)
        self.assertIn("results service down (HTTP 530)", log)
        self.assertNotIn("--retry-all-errors", log)
        out, log, _ = self.run_fast_linux_read(["000", "000"], None)
        self.assertIn("verdict=unavailable", out)
        self.assertIn("results service down (HTTP 000)", log)

    def test_fast_check_down_service_skips_a_superseded_push(self):
        out, log, _ = self.run_fast_linux_read(["530", "530"], None, remote_head="b" * 40)
        self.assertIn("verdict=superseded", out)
        self.assertIn("no Mac fallback", log)

    def test_fast_check_still_waits_for_a_live_results_service(self):
        verdict = {"sha": "a" * 40, "repo": "manaflow-ai/cmux", "recipe_version": 2,
                   "configuration": "release-onone", "state": "pass"}
        # A 404 (service up, no result yet), or one 530 blip then a 404, keeps the blocking read. The read
        # retries nothing inside curl: a 530 there would be retried until the deadline (note-82).
        for codes in (["404"], ["530", "404"]):
            with self.subTest(codes=codes):
                out, log, _ = self.run_fast_linux_read(codes, verdict)
                self.assertIn("verdict=pass", out)
                self.assertIn("&wait=", log)
                self.assertNotIn("--retry-all-errors", log)
                self.assertNotIn("results service down", log)

    def test_exactly_one_job_carries_the_gate_name_for_each_fast_check_outcome(self):
        # push attribution and the nightly feed watch read the first job with the gate name, so a
        # red admission beside a green fallback would report a failure the fallback cleared.
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        gate = [job for job in jobs.values() if job.get("name") == "cmux-next Release compile (Xcode 26)"]
        self.assertEqual(len(gate), 2)
        for verdict, result in (("pass", "success"), ("unavailable", "success"), ("fail", "success"),
                                ("", "failure"), ("", "success"), ("", "skipped")):
            with self.subTest(verdict=verdict, result=result):
                context = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
                           "github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
                           "github.base_ref": "", "github.run_attempt": 1,
                           "needs.path_route.outputs.native": "true",
                           "needs.push-head-preflight.outputs.current": "true",
                           "needs.app-compile-fleet.outputs.verdict": "",
                           "needs.release-compile-fast.result": result,
                           "needs.release-compile-fast.outputs.verdict": verdict}
                self.assertEqual(sum(bool(evaluate(job["if"], context)) for job in gate), 1)

    def test_the_fast_admission_gate_requests_promotion_itself(self):
        # The fast check's own request reached main's promote job before the admission job
        # existed; the admission job requests once green, after a checkout of the pushed
        # commit (request-nightly-next.sh refuses any other HEAD). No downstream helper
        # repeats that request at the same commit (it cost the repository token's reads).
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        self.assertFalse(any("request-nightly-next.sh" in step.get("run", "")
                             for step in jobs["release-compile-fast"]["steps"]))
        admitted = jobs["release-compile-fast-admission"]
        self.assertEqual(admitted["permissions"]["actions"], "write")
        steps = admitted["steps"]
        request = next(i for i, step in enumerate(steps) if "request-nightly-next.sh" in step.get("run", ""))
        checkout = next(i for i, step in enumerate(steps) if str(step.get("uses", "")).startswith("actions/checkout@"))
        self.assertLess(0, checkout)
        self.assertLess(checkout, request)
        self.assertNotIn("request-nightly-next-fast", jobs)
        self.assertEqual([job_id for job_id, job in jobs.items()
                          if "release-compile-fast-admission" in (job.get("needs") or [])
                          and any("request-nightly-next.sh" in step.get("run", "") for step in job.get("steps", []))],
                         [])

    def test_a_green_gate_rerun_requests_promotion_inside_the_gate_job(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        gate = jobs["release-compile"]
        self.assertEqual(gate["permissions"]["actions"], "write")
        request = next(step for step in gate["steps"] if step.get("name") == "Request nightly-next promotion after this gate")
        self.assertIn("github.event_name == 'push'", request["if"])
        self.assertIn("request-nightly-next.sh", request["run"])

    def test_generated_files_are_not_branch_wide_serialized(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        group = jobs["generated-files"]["concurrency"]["group"]
        self.assertIn("github.sha", group)
        self.assertNotIn("github.ref", group)

    def test_the_cx_ebm_59_5_file_mix_runs_the_release_compile(self):
        # 67ab9281307a: two CmuxNext Sources files and a proof script. The script made
        # swift_canary false, so a swift_canary gate would not have run this job.
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        self.assertEqual(jobs["path_route"]["outputs"].get("cmuxnext_swift"),
                         "${{ steps.route.outputs.cmuxnext_swift }}")
        for changed in (
            ["Packages/macOS/CmuxNext/Sources/CmuxNextHomeEngine/ChiefProfilePageRelay.swift",
             "Packages/macOS/CmuxNext/Sources/CmuxNextHomeEngine/PageCallDeadline.swift",
             "scripts/cmux-next/chief-create-click-proof.py"],
            ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/WorkspaceSpawn.swift",
             "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/WorkspaceSpawnFirstTabTests.swift"],
        ):
            with self.subTest(changed=changed):
                context = self.context(changed, head_repo="someone/cmux")
                self.assertEqual(context["needs.path_route.outputs.swift_canary"], "false")
                self.assertEqual(context["needs.path_route.outputs.cmuxnext_swift"], "true")
                self.assertFalse(self.runs(context))
                self.assertEqual(evaluate(one_runs_on(self.job()), context), "macos-26")

    def test_a_web_only_pr_skips_the_release_compile(self):
        for changed in (["web/app/page.tsx"], ["webviews/src/app/Thing.tsx"]):
            with self.subTest(changed=changed):
                context = self.context(changed)
                self.assertEqual(context["needs.path_route.outputs.cmuxnext_swift"], "false")
                self.assertFalse(self.runs(context))

    def test_a_native_pr_without_cmuxnext_swift_runs_it_only_with_full_ci(self):
        # The native tier no longer runs on an unlabeled same-repository PR (#22303 undone for the
        # heavy compiles, 2026-10-21: the Mac queue was ~350 jobs deep); full-ci runs it from either repository.
        context = self.context(["App/Info.plist"])
        self.assertEqual(context["needs.path_route.outputs.native"], "true")
        self.assertEqual(context["needs.path_route.outputs.cmuxnext_swift"], "false")
        self.assertFalse(self.runs(context))
        self.assertFalse(self.runs(self.context(["App/Info.plist"], labels=("full-ci",))))
        context["needs.app-compile-fleet.outputs.verdict"] = "unavailable"
        self.assertFalse(self.runs(context))
        resolved = self.context(["Packages/macOS/CmuxNext/Package.resolved"])
        resolved["needs.app-compile-fleet.outputs.verdict"] = "unavailable"
        self.assertFalse(self.runs(resolved))
        self.assertFalse(self.runs(self.context(["App/Info.plist"], head_repo="someone/cmux")))
        self.assertFalse(self.runs(self.context(["App/Info.plist"], labels=("full-ci",), head_repo="someone/cmux")))

    def test_base_pushes_still_run_it_on_the_blacksmith_fallback(self):
        context = self.context([], event="push")
        self.assertTrue(self.runs(context))
        # The side lane label first, then the Blacksmith pool (cmux#75070 folded vars.CI_BLACKSMITH_MACOS out).
        self.assertEqual(evaluate(one_runs_on(self.job()), context), "shared-side-route")
        self.assertEqual(evaluate(one_runs_on(self.job()), {**context, "vars.CI_SIDE_LANE_RUNNER": "",
                                                            "vars.MACOS_RUNNER_26": ""}),
                         "blacksmith-6vcpu-macos-26")

    def test_a_fast_gate_that_died_before_a_verdict_falls_back_to_the_mac_compile(self):
        # A runner hook refusing the fast gate (disk floor, 2026-10-24) fails it with no
        # verdict; the fallback must still compile, or no commit can be promoted.
        context = self.context([], event="push")
        for result, verdict, runs in (("failure", "", True), ("success", "", True), ("success", "unavailable", True),
                                      ("success", "fail", False), ("success", "pass", False),
                                      ("cancelled", "", False)):
            with self.subTest(result=result, verdict=verdict):
                context["needs.release-compile-fast.result"] = result
                context["needs.release-compile-fast.outputs.verdict"] = verdict
                self.assertEqual(self.runs(context), runs)
        # A fast gate that died takes the side lane label, else the Blacksmith pool, ahead of the placement mini
        # (cmux#75070: the Blacksmith switch was never `on`); an "unavailable" verdict keeps the mini.
        context["needs.macos-placement.outputs.runner"] = "glaeda-side-std-xcode-26.6"
        for result, verdict, label in (("failure", "", "shared-side-route"),
                                       ("success", "", "glaeda-side-std-xcode-26.6"),
                                       ("success", "unavailable", "glaeda-side-std-xcode-26.6")):
            with self.subTest(result=result, verdict=verdict, route=label):
                context["needs.release-compile-fast.result"] = result
                context["needs.release-compile-fast.outputs.verdict"] = verdict
                self.assertEqual(evaluate(one_runs_on(self.job()), context), label)
                self.assertEqual(evaluate(job_env(self.job())["CMUX_NEXT_RUNNER"], context), label)


class SameRepositoryPullRequestsRunTheirTiers(unittest.TestCase):
    """#22303: a same-repository PR runs every routed tier on its own branch, with no label.

    Before, the Mac tiers needed the full-ci label, and a dispatch ran them only on
    feat-cmux-next or a next-batch/* branch, so an agent pushed a side next-batch/* branch
    to see its own PR's Swift tests. A fork PR still needs full-ci and never gets an owned
    runner (macos-placement).
    """

    # generated-files is not here: with swift routed, swift-test checks the generated files on its own
    # package build (path_route's generated_host; tests/test_cmux_next_generated_fold.py).
    TIER_JOBS = ("web-bundles", "swift-canary", "swift-test", "daemon-test",
                 "release-compile", "cmux-scheme-compile")

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    def context(self, event: str = "pull_request", *, head_repo: str = "manaflow-ai/cmux",
                labels: tuple[str, ...] = (), ref: str = "refs/pull/1/merge", **inputs: str) -> dict:
        context = {
            "github.event_name": event,
            "github.ref": ref,
            "github.base_ref": "feat-cmux-next" if event == "pull_request" else "",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_owner": "manaflow-ai",
            "github.run_attempt": 1,
            "github.run_id": "99",
            "vars.CI_PR_POOL_OWNED": "1",
            "needs.push-head-preflight.outputs.current": "true",
            "needs.web-bundles.result": "success",
            "needs.fast-tier-cargo.result": "success",
            # The router ran: web-bundles checks its result.
            "needs.path_route.result": "success",
            "needs.path_route.outputs.tree_state": "ready",
            "needs.app-compile-fleet.outputs.verdict": "pass",
            "needs.release-compile-fast.result": "skipped",
            "needs.release-compile-fast.outputs.verdict": "",
        }
        for tier in ("macos", "native", "swift_canary", "scheme", "generated", "swift", "daemon"):
            context[f"needs.path_route.outputs.{tier}"] = "true"
        context["needs.path_route.outputs.generated_host"] = "swift-test"
        if event == "pull_request":
            context.update({"github.event.pull_request.number": "42",
                            "github.event.pull_request.base.ref": "feat-cmux-next",
                            "github.event.pull_request.head.repo.full_name": head_repo,
                            "github.event.pull_request.labels.*.name": list(labels),
                            # path_route hands the jobs its labels as ",a,b," (note-97).
                            "needs.path_route.outputs.labels": "," + ",".join(labels) + ",",
                            "github.event.pull_request.author_association": "CONTRIBUTOR"})
            if "full-ci" in labels:
                # The full-ci run is the labeled event's (CI_FULL_CI_ONE_SHOT: a later push into feat-cmux-next
                # runs the cheap tier).
                context.update({"github.event.action": "labeled", "github.event.label.name": "full-ci"})
        context.update({f"inputs.{key}": value for key, value in inputs.items()})
        return context

    def running(self, context: dict) -> set[str]:
        jobs = self.jobs()
        return {name for name in self.TIER_JOBS + ("macos-placement", "checks") if evaluate(jobs[name]["if"], context)}

    def test_a_same_repository_pr_runs_every_routed_tier_without_a_label(self):
        # Except the two heavy app compiles, swift-test and daemon-test, which run after merge into feat-cmux-next
        # with or without full-ci (HeavyMacCompilesBehindFullCi; 2026-11-26, cmuxterm-hq
        # docs/findings/2026-11-25-ci-value.md: 0 real catches in 518 PR runs each over 30 days), and checks,
        # which a pull request into feat-cmux-next skips without full-ci (#49046; its push runs them).
        # The Swift canary of a pull request is pr-pipeline.yml's `mac` job (ci/steps.toml, note-556).
        after_merge = set(HEAVY_COMPILES) | {"swift-test", "daemon-test", "swift-canary"}
        # With none of web-bundles' consumers left (generated_host is swift-test here), it skips too.
        after_merge |= {"web-bundles"}
        self.assertEqual(self.running(self.context()), set(self.TIER_JOBS) - after_merge | {"macos-placement"})
        self.assertEqual(self.running(self.context(labels=("full-ci",))),
                         set(self.TIER_JOBS) - after_merge | {"macos-placement", "checks"})
        # Into another base the old rule holds: full-ci runs every tier.
        other = self.context(labels=("full-ci",))
        other["github.event.pull_request.base.ref"] = other["github.base_ref"] = "main"
        self.assertEqual(self.running(other), set(self.TIER_JOBS) - {"swift-canary", "release-compile"}
                         | {"macos-placement", "checks"})

    def test_a_fork_pr_still_needs_full_ci_and_never_places_an_owned_runner(self):
        fork = self.context(head_repo="someone/cmux")
        fork["needs.path_route.outputs.cmuxnext_swift"] = "false"
        self.assertEqual(self.running(fork), set())
        labeled = self.context(head_repo="someone/cmux", labels=("full-ci",))
        self.assertEqual(self.running(labeled), set(self.TIER_JOBS) - {"swift-canary", "swift-test", "daemon-test",
                                                                        "web-bundles"}
                         - set(HEAVY_COMPILES) | {"checks"})

    def test_a_dispatch_on_a_working_branch_runs_every_tier(self):
        for ref in ("refs/heads/issue-22303-next-pr-ci", "refs/heads/feat-cmux-next", "refs/heads/next-batch/abc"):
            with self.subTest(ref=ref):
                context = self.context("workflow_dispatch", ref=ref, same_tree_sha="")
                self.assertEqual(self.running(context), set(self.TIER_JOBS) | {"macos-placement", "checks"})
        # The tree probe, which starts the daemon and scheme tiers, has no ref gate either.
        probe = next(step for step in self.jobs()["path_route"]["steps"] if step.get("id") == "tree")
        self.assertNotIn("github.ref", probe["if"])

    def test_a_dispatch_whose_tree_was_building_gets_its_daemon_tests_later(self):
        # The marker says dispatch, not push: a same-tree run for a push skips daemon-test
        # (push CI is the app build), and nothing else tests a working branch's tree.
        step = next(step for step in self.jobs()["path_route"]["steps"] if step.get("id") == "marker")
        self.assertEqual(step["env"]["REF_TYPE"], "${{ github.ref_type }}")

        def marker(event: str, ref_type: str = "branch", dev_daily: str = "false", branch: str = "topic",
                   tip_daemon: str = "false") -> dict:
            with tempfile.TemporaryDirectory() as directory:
                env = {**os.environ, "RUNNER_TEMP": directory, "GITHUB_OUTPUT": f"{directory}/out",
                       "GITHUB_RUN_ID": "5", "KEY": "k", "DAEMON": "true", "SCHEME": "false", "SHA": "a" * 40,
                       "STATUS_SHA": "a" * 40, "BRANCH": branch, "REF_TYPE": ref_type, "EVENT_NAME": event,
                       "DEV_DAILY": dev_daily, "DEV_DAILY_SHA": "", "TIP_DAEMON_SUITE": tip_daemon}
                subprocess.run(["bash", "-c", step["run"]], env=env, check=True, capture_output=True, text=True)
                return json.loads(Path(directory, "cmux-next-tree-wait/marker.json").read_text())

        self.assertEqual(marker("push")["origin"], "push")
        self.assertNotIn("ref_kind", marker("push"))
        self.assertEqual((marker("workflow_dispatch")["origin"], marker("workflow_dispatch")["ref_kind"]), ("dispatch", "heads"))
        # A tag dispatch's marker says so; the notifier never looks a tag up as a branch.
        self.assertEqual(marker("workflow_dispatch", ref_type="tag")["ref_kind"], "tags")
        self.assertEqual(marker("workflow_dispatch", dev_daily="true")["origin"], "push")
        # The tip daemon suite's marker names its exact commit (cmux_next_tree_notify.py starts it after
        # the tip moves); only on feat-cmux-next, never for a plain dispatch.
        self.assertEqual(marker("workflow_dispatch", branch="feat-cmux-next", tip_daemon="true")["tip_suite"], "daemon")
        self.assertNotIn("tip_suite", marker("workflow_dispatch", branch="feat-cmux-next"))
        self.assertNotIn("tip_suite", marker("workflow_dispatch", tip_daemon="true"))
        self.assertEqual(step["env"]["TIP_DAEMON_SUITE"], "${{ inputs.tip_daemon_suite || false }}")
        same_tree = self.context("workflow_dispatch", ref="refs/heads/topic", same_tree_sha="a" * 40,
                                 same_tree_state="ready", same_tree_tiers="daemon", same_tree_origin="dispatch")
        self.assertTrue(evaluate(self.jobs()["daemon-test"]["if"], same_tree))
        same_tree["inputs.same_tree_origin"] = "push"
        self.assertFalse(evaluate(self.jobs()["daemon-test"]["if"], same_tree))

    def test_pr_rescue_dispatch_requires_pull_request_same_tree_origin(self):
        outputs = self.jobs()["macos-placement"]["outputs"]

        def context(origin: str) -> dict:
            values = self.context("workflow_dispatch", ref="refs/heads/topic",
                                  same_tree_sha="a" * 40, same_tree_state="ready",
                                  same_tree_tiers="daemon", same_tree_origin=origin)
            values.update({
                "github.run_attempt": 2,
                "github.triggering_actor": "github-actions[bot]",
                "vars.CI_BLACKSMITH_MACOS": "pr-rescue",
                "vars.RUNNER_POOLS": json.dumps({"macos_26_large": "large", "macos_26": "small"}),
                "env.CMUX_NEXT_PULL_DISPATCH": "true",
                "steps.place.outputs.blacksmith_12_jobs": " daemon-test ",
                "steps.place.outputs.blacksmith_6_jobs": "",
                "steps.place.outputs.retry_jobs": "",
                "steps.place.outputs.owned_jobs": "",
            })
            return values

        for origin, expected_12, expected_6, expected_daemon in (
            ("", "", "", ""),
            ("pull_request", "large", "small", "large"),
        ):
            with self.subTest(origin=origin):
                values = context(origin)
                self.assertEqual(evaluate(outputs["rescue_runner_12"], values), expected_12)
                self.assertEqual(evaluate(outputs["rescue_runner_6"], values), expected_6)
                self.assertEqual(evaluate(outputs["daemon_rescue_runner"], values), expected_daemon)

    def test_web_bundles_run_only_for_a_tier_that_restores_them(self):
        only_fast = self.context()
        for tier in ("swift", "daemon", "generated"):
            only_fast[f"needs.path_route.outputs.{tier}"] = "false"
        self.assertFalse(evaluate(self.jobs()["web-bundles"]["if"], only_fast))
        # A tier alone wakes the bundles only when the job that restores them will run.
        bundles = self.jobs()["web-bundles"]["if"]
        # swift-test and daemon-test never run on a feat-cmux-next PR (pr-pipeline.yml's `mac` job does).
        cases = (
            ({"swift": "true"}, (), "feat-cmux-next", False),
            ({"swift": "true"}, ("full-ci",), "feat-cmux-next", False),
            ({"swift": "true"}, (), "main", True),
            ({"daemon": "true"}, (), "feat-cmux-next", False),
            ({"daemon": "true"}, (), "main", True),  # the context's tree is ready
            ({"daemon": "true", "tree_state": "pending"}, (), "main", False),
            ({"generated": "true", "generated_host": "generated-files"}, (), "feat-cmux-next", True),
            ({"generated": "true", "generated_host": "swift-test"}, (), "feat-cmux-next", False),
        )
        for outputs, labels, base, expected in cases:
            with self.subTest(outputs=outputs, labels=labels, base=base):
                context = dict(self.context(labels=labels), **{f"needs.path_route.outputs.{tier}": "false"
                                                                for tier in ("swift", "daemon", "generated")})
                context["github.event.pull_request.base.ref"] = base
                context.update({f"needs.path_route.outputs.{key}": value for key, value in outputs.items()})
                self.assertEqual(evaluate(bundles, context), expected)
                consumers = [name for name in ("swift-test", "daemon-test", "generated-files")
                             if evaluate(self.jobs()[name]["if"], {**context, "needs.generated-files-base-red.outputs.base_red": "false"})]
                self.assertEqual(bool(consumers), expected, consumers)
        # A push and a dispatch fill the cache whatever the route.
        push = self.context("push", ref="refs/heads/feat-cmux-next")
        self.assertTrue(evaluate(self.jobs()["web-bundles"]["if"], push))

    def test_the_cascade_counts_pr_package_checks_and_the_compiles_that_run(self):
        place = next(step for step in self.jobs()["macos-placement"]["steps"] if step.get("id") == "place")
        expression = place["env"]["CASCADE_RUNS"]
        # A pull request's fast tier and canary are pr-pipeline.yml's `mac` job (ci/steps.toml, note-556).
        self.assertEqual(set(evaluate(expression, self.context()).split()), {"daemon-test"})
        self.assertEqual(set(evaluate(expression, self.context(labels=("full-ci",))).split()),
                         {"cmux-scheme-compile", "release-compile", "swift-test", "daemon-test"})
        generated = self.context()
        generated["needs.path_route.outputs.generated"] = "true"
        generated["needs.path_route.outputs.generated_host"] = "generated-files"
        # It runs on the fleet's Linux pool (generated-files-linux, #55494) and holds no Mac, unless that is off.
        self.assertNotIn("generated-files", evaluate(expression, generated).split())
        generated["vars.CI_GENERATED_FILES_LINUX"] = "0"
        self.assertIn("generated-files", evaluate(expression, generated).split())
        generated["needs.path_route.outputs.tree_state"] = "pending"
        self.assertNotIn("daemon-test", evaluate(expression, generated).split())
        push = self.context("push", ref="refs/heads/feat-cmux-next")
        self.assertEqual(set(evaluate(expression, push).split()),
                         {"fast-tier", "swift-canary", "cmux-scheme-compile", "release-compile"})

    def test_a_newer_dispatch_on_the_same_branch_replaces_the_older(self):
        concurrency = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["concurrency"]

        def group(context: dict) -> tuple[str, bool]:
            return evaluate(concurrency["group"], context), bool(evaluate(concurrency["cancel-in-progress"], context))

        branch = self.context("workflow_dispatch", ref="refs/heads/topic", same_tree_sha="", dev_daily="")
        self.assertEqual(group(branch), ("cmux-next-dispatch-refs/heads/topic", True))
        self.assertEqual(group(self.context()), ("cmux-next-42", True))
        # Base, batch, same-tree and DEV daily dispatches keep a run of their own, never cancelled:
        # the batch controller and the same-tree notifier own those runs.
        for context in (
            self.context("workflow_dispatch", ref="refs/heads/feat-cmux-next", same_tree_sha=""),
            self.context("workflow_dispatch", ref="refs/heads/next-batch/abc", same_tree_sha=""),
            self.context("workflow_dispatch", ref="refs/heads/topic", same_tree_sha="a" * 40),
            self.context("push", ref="refs/heads/feat-cmux-next"),
        ):
            with self.subTest(ref=context["github.ref"], event=context["github.event_name"]):
                self.assertEqual(group(context), ("cmux-next-99", False))
        daily = self.context("workflow_dispatch", ref="refs/heads/topic", same_tree_sha="")
        daily["inputs.dev_daily"] = True
        self.assertEqual(group(daily), ("cmux-next-99", False))


class AppSizeCapOnPush(unittest.TestCase):
    """The CmuxNextApp size cap step on a push compares with the commit before the push, so a push
    that adds no App source lines passes while the App sits over the cap (every feat-cmux-next push
    was red on it, 2026-10-21), and a push that adds source lines still fails."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.app = self.repo / "Packages/macOS/CmuxNext/Sources/CmuxNextApp"
        self.app.mkdir(parents=True)
        scripts = self.repo / "scripts/cmux-next"
        scripts.mkdir(parents=True)
        for name in ("check-app-size.sh", "count-swift-code-lines.py"):
            (scripts / name).write_text((ROOT / "scripts/cmux-next" / name).read_text())
            (scripts / name).chmod(0o755)
        (scripts / "app-size-baseline.txt").write_text("2\n")
        # Over the cap of 2 on the commit before the push.
        (self.app / "App.swift").write_text("let first = 1\nlet second = 2\nlet third = 3\n")
        self.git("init", "-q", "-b", "main")
        self.commit("before")
        self.before = self.head()

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
                               "-c", "commit.gpgsign=false", *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-qm", message, "--allow-empty")

    def head(self) -> str:
        return self.git("rev-parse", "HEAD")

    def run_step(self, before: str) -> subprocess.CompletedProcess:
        step = next(s for s in steps() if s.get("id") == "app-size")
        env = git_fixture_env.fixture_env({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
        env.update(EVENT_NAME="push", FULL_CI="true", BEFORE=before, GITHUB_WORKSPACE=str(self.repo),
                   GITHUB_SHA=self.head())
        return step_process.run_step(["bash", "-e", "-c", step["run"]], cwd=self.repo, env=env, timeout=120)

    def test_a_push_that_adds_no_app_source_passes_over_the_cap(self):
        (self.repo / "README.md").write_text("docs\n")
        (self.app / "App.swift").write_text("let first = 1\nlet second = 2\nlet third = 3\n// note\n")
        self.commit("docs and a comment")
        result = self.run_step(self.before)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("no source-line growth", result.stdout)

    def test_a_push_that_adds_app_source_still_fails(self):
        (self.app / "Feature.swift").write_text("let feature = 4\n")
        self.commit("a feature in the App")
        result = self.run_step(self.before)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("real source growth is not allowed", result.stderr)

    def test_a_push_with_no_before_commit_checks_the_plain_cap(self):
        self.commit("first push of a branch")
        result = self.run_step("0" * 40)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("CmuxNextApp is capped at 2 lines", result.stderr)


class HeavyMacCompilesBehindFullCi(unittest.TestCase):
    """The Release compile and the app scheme compile need full-ci on a pull request again.

    #22325 ran every routed Mac tier on a same-repository PR with no label. On 2026-10-21 (~20:10Z)
    the Mac queue was ~350 jobs deep, 76 of them "cmux-next Release compile (Xcode 26)" and 22
    "cmux app scheme compile (Debug)". Both still run on every feat-cmux-next push (the Release
    compile gates nightly-next), every next-batch/* push, every dispatch and a full-ci PR; a
    MEMBER/OWNER dev-build PR keeps its scheme compile (its dogfood app). A fork PR is unchanged.
    """

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    def context(self, event: str = "pull_request", *, head_repo: str = "manaflow-ai/cmux",
                labels: tuple[str, ...] = (), ref: str = "refs/pull/1/merge", association: str = "CONTRIBUTOR",
                cmuxnext_swift: str = "true", fleet: str = "pass", mac_release: str = "true") -> dict:
        context = {
            # The build fleet compiled the PR's head (app-compile-fleet), so no Mac Release compile is needed.
            "needs.app-compile-fleet.outputs.verdict": fleet,
            # The cheap gate (note-cheap-gate): Linux cargo is not red.
            # The shared web producer completed before the scheme consumer.
            "needs.web-bundles.result": "success",
            "needs.release-compile-fast.result": "skipped",
            "needs.release-compile-fast.outputs.verdict": "",
            # The cheap gate is not red: a pull request's heavy jobs start (#58899).
            "needs.fast-tier-cargo.result": "success",
            "github.event_name": event, "github.ref": ref,
            "github.base_ref": "feat-cmux-next" if event == "pull_request" else "",
            "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
            "github.run_attempt": 1, "github.run_id": "99", "vars.CI_PR_POOL_OWNED": "1",
            "needs.push-head-preflight.outputs.current": "true",
            "needs.path_route.outputs.tree_state": "ready",
            "needs.path_route.outputs.cmuxnext_swift": cmuxnext_swift,
            "needs.path_route.outputs.mac_release": mac_release,
            "inputs.same_tree_sha": "",
        }
        for tier in ("macos", "native", "scheme"):
            context[f"needs.path_route.outputs.{tier}"] = "true"
        if event == "pull_request":
            context.update({"github.event.pull_request.head.repo.full_name": head_repo,
                            "github.event.pull_request.labels.*.name": list(labels),
                            "needs.path_route.outputs.labels": "," + ",".join(labels) + ",",
                            "github.event.pull_request.author_association": association})
        return context

    def compiling(self, context: dict) -> set[str]:
        jobs = self.jobs()
        return {name for name in HEAVY_COMPILES if evaluate(jobs[name]["if"], context)}

    def test_a_same_repository_pr_without_full_ci_skips_both(self):
        self.assertEqual(self.compiling(self.context()), set())
        # With or without a CmuxNext Swift change: the base push compiles Release after the merge.
        self.assertEqual(self.compiling(self.context(cmuxnext_swift="false")), set())

    def test_a_same_repository_pr_compiles_release_on_a_mac_only_without_a_fleet_verdict(self):
        # No fleet verdict (the gateway is down, the client is missing, or the variable is unset): the
        # Mac Release compile is the PR's compile again. A fleet red is already the PR's red.
        for fleet in ("unavailable", ""):
            with self.subTest(fleet=fleet):
                self.assertEqual(self.compiling(self.context(fleet=fleet)), set())
        self.assertEqual(self.compiling(self.context(fleet="fail")), set())
        # Not when the change has no input only the Mac Release compile sees (path_route's mac_release).
        for fleet in ("unavailable", ""):
            with self.subTest(fleet=fleet, mac_release="false"):
                self.assertEqual(self.compiling(self.context(fleet=fleet, mac_release="false")), set())

    def test_a_same_repository_pr_with_full_ci_runs_both(self):
        # Into a base other than feat-cmux-next (this context names none).
        self.assertEqual(self.compiling(self.context(labels=("full-ci",))), set(HEAVY_COMPILES) - {"release-compile"})

    def test_full_ci_into_feat_cmux_next_compiles_after_merge(self):
        """2026-11-26: full-ci no longer buys the Mac compiles on a pull request into feat-cmux-next. Over 30 days
        the Release compile ran on 518 sampled heads with 2 reds and no real catch, nor had the scheme compile (cmuxterm-hq
        docs/findings/2026-11-25-ci-value.md); the base push compiles every merge and base-red watch reverts."""
        into_next = self.context(labels=("full-ci",))
        into_next["github.event.pull_request.base.ref"] = "feat-cmux-next"
        self.assertEqual(self.compiling(into_next), set())
        # The Mac Release compile stays the PR's compile when the fleet gave no verdict.
        into_next["needs.app-compile-fleet.outputs.verdict"] = "unavailable"
        self.assertEqual(self.compiling(into_next), set())
        # A member's dev-build head keeps its scheme compile (its dogfood app).
        member = self.context(labels=("full-ci", "dev-build"), association="MEMBER")
        member["github.event.pull_request.base.ref"] = "feat-cmux-next"
        self.assertEqual(self.compiling(member), {"cmux-scheme-compile"})

    def test_a_member_dev_build_pr_keeps_its_scheme_compile(self):
        member = self.context(labels=("dev-build",), association="MEMBER")
        self.assertEqual(self.compiling(member), {"cmux-scheme-compile"})
        self.assertEqual(self.compiling(self.context(labels=("dev-build",))), set())

    def test_feat_and_batch_pushes_and_dispatches_run_both(self):
        for event, ref in (("push", "refs/heads/feat-cmux-next"), ("push", "refs/heads/next-batch/abc"),
                           ("workflow_dispatch", "refs/heads/feat-cmux-next"),
                           ("workflow_dispatch", "refs/heads/topic")):
            with self.subTest(event=event, ref=ref):
                self.assertEqual(self.compiling(self.context(event, ref=ref)), set(HEAVY_COMPILES))

    def test_a_fork_pr_is_unchanged(self):
        fork = "someone/cmux"
        # A CmuxNext Swift change still compiles Release on its hosted route; nothing else runs unlabeled.
        self.assertEqual(self.compiling(self.context(head_repo=fork)), set())
        self.assertEqual(self.compiling(self.context(head_repo=fork, cmuxnext_swift="false")), set())
        self.assertEqual(self.compiling(self.context(head_repo=fork, labels=("full-ci",))),
                         set(HEAVY_COMPILES) - {"release-compile"})
        self.assertEqual(self.compiling(self.context(head_repo=fork, labels=("dev-build",), association="MEMBER",
                                                     cmuxnext_swift="false")), set())



def with_linux_fast_tier_read(jobs: dict, context: dict) -> dict:
    """note-560: fast-tier-fleet reads the fleet's verdict from Linux; its Mac fallback, fast-tier-mac-fleet, runs only
    when that read ran and gave no verdict. The context as if the read ran wherever its gate passes and answered
    `unavailable`, so the fallback's own gateway gate is what a test exercises."""
    if evaluate(jobs["fast-tier-fleet"]["if"], context):
        return {"needs.fast-tier-fleet.result": "success", "needs.fast-tier-fleet.outputs.verdict": "unavailable",
                **context}
    return context


class BuildFleetGatewayJobsFallBack(unittest.TestCase):
    """No cmux-next job waits on the build-fleet gateway. Every job whose runs-on can name it
    (vars.CI_COMPILE_CHECK_GATEWAY, a side-light label, or macos-placement's gateway_runner) runs only on
    a gateway runner macos-placement saw idle in the same attempt; in every other case it skips and its
    Mac fallback runs, in the cascade (an idle owned mini, then Blacksmith). 2026-10-26 06:00Z: 44 jobs
    queued on glaeda-side-light-xcode-26.6, the oldest 58 minutes, and PR #24155's app compile queued
    there three times without running. A new job pinned to the gateway fails here until it is in
    FALLBACKS, with the guard."""

    LIGHT = "glaeda-side-light-xcode-26.6"
    STD = "glaeda-side-std-xcode-26.6"
    # The job whose gateway reading each gateway job takes: macos-placement, after the PR quiet period, except
    # the PR's app compile, judged at once (app-compile-placement; Leo, 2026-11-08: only the Mac jobs wait).
    READING = {"app-compile-fleet": "app-compile-placement"}
    # Each gateway job's Mac fallback, which must run when the gateway job does not, and the event it runs on.
    FALLBACKS = {"app-compile-fleet": ("release-compile", "pull_request"),
                 # A pull request's canary and fast tier are pr-pipeline.yml's `mac` job (note-556): pushes here.
                 "swift-canary-fleet": ("swift-canary", "push"),
                 "release-compile-fast": ("release-compile", "push")}
    PINS = ("CI_COMPILE_CHECK_GATEWAY", "side-light", "gateway_runner")
    # Gateway jobs that, with no idle gateway reading, run on Linux instead of skipping: they read the build
    # fleet's own compile of the same sha (2026-11-02: every gateway runner busy from 09:39Z sent pushes 622a6b75
    # and 0fa148c5 to the Mac Release queue for over two hours while cmux-next/compile had passed both). Their
    # Mac fallback runs only when that read gives no verdict.
    # app-compile-fleet reads the controller's verdict on cmux-linux (note-557), so it runs on a busy gateway too
    # (note-371): skipping it sent about 950 Mac minutes a day to the Mac Release compile. A push's canary reads
    # the controller's tip check on cmux-linux (note-canary-linux-read).
    LINUX_ROUTE = {"release-compile-fast": ("cmux-linux",), "app-compile-fleet": ("cmux-linux",),
                   "swift-canary-fleet": ("cmux-linux",)}
    # Gateway-guarded jobs that, on this event, run on cmux-linux and only read the compile the controller submits
    # for them (note-557): the guard and fallback stay, the runner no longer waits on the gateway.
    READS_ELSEWHERE = {"app-compile-fleet": "pull_request", "swift-canary-fleet": "push"}

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    @staticmethod
    def cascade_jobs() -> tuple[str, ...]:
        """next_macos_cascade.CASCADE_JOBS: the Mac jobs an idle owned mini, then Blacksmith, take."""
        import importlib.util
        # Its own module name, registered for the whole process (Python 3.12's @dataclass reads the
        # module from sys.modules while it executes), so no other test's next_macos_cascade is touched.
        name = "_cmux_next_gateway_guard_next_macos_cascade"
        if name not in sys.modules:
            spec = importlib.util.spec_from_file_location(name, WORKFLOW.parents[2] / "scripts/ci/next_macos_cascade.py")
            module = importlib.util.module_from_spec(spec)
            sys.modules[name] = module
            spec.loader.exec_module(module)
        return sys.modules[name].CASCADE_JOBS

    def context(self, event: str, attempt: int, reading: tuple[str, str] | None) -> dict:
        context = {
            "github.event_name": event, "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
            "github.ref": "refs/heads/feat-cmux-next" if event == "push" else "refs/pull/1/merge",
            "github.run_attempt": attempt, "github.triggering_actor": "someone",
            "vars.CI_COMPILE_CHECK_GATEWAY": self.LIGHT, "vars.CI_PR_POOL_OWNED": "1",
            # The router succeeded: on a pull request its `!= 'false'` reads need that (#58306).
            "needs.path_route.result": "success",
            # The PR's live labels as path_route hands them (note-97, #57329): none.
            # The cheap gate (note-cheap-gate, #58899): Linux cargo is not red.
            "needs.fast-tier-cargo.result": "success",
            "needs.path_route.outputs.native": "true", "needs.path_route.outputs.swift_canary": "true",
            # A change the Mac Release compile sees (path_route's mac_release): its fallback.
            "needs.path_route.outputs.mac_release": "true",
            "needs.path_route.outputs.macos": "true", "needs.push-head-preflight.outputs.current": "true",
            "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
            "github.event.pull_request.labels.*.name": [],
            "needs.path_route.outputs.labels": ",,",
            "github.base_ref": "feat-cmux-next",
            # Every macOS label full or dead: the fast tier is listed for its build-fleet client.
            "needs.macos-placement.outputs.fleet_jobs": " fast-tier ",
        }
        if reading is not None:
            for placement in ("macos-placement", "app-compile-placement"):
                context[f"needs.{placement}.outputs.gateway_attempt"] = reading[0]
                context[f"needs.{placement}.outputs.gateway_runner"] = reading[1]
        return with_linux_fast_tier_read(self.jobs(), context)

    def test_every_job_that_can_run_on_the_gateway_is_guarded(self):
        pinned = {name for name, job in self.jobs().items()
                  if (route_text := runs_on_text(job)) is None or any(pin in route_text for pin in self.PINS)}
        self.assertEqual(pinned | (set(self.READS_ELSEWHERE) & set(self.jobs())), set(self.FALLBACKS),
                         "a job pinned to the build-fleet gateway needs the idle-reading guard and a Mac fallback here")

    def test_the_gateway_is_taken_only_on_an_idle_reading_from_the_same_attempt(self):
        jobs = self.jobs()
        placement_env = next(step["env"] for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
        for name, (fallback, event) in self.FALLBACKS.items():
            job = jobs[name]
            self.assertIn(self.READING.get(name, "macos-placement"), job["needs"])
            for attempt, reading in ((1, ("1", self.LIGHT)), (1, ("1", self.STD)), (1, ("1", "")), (1, ("", "")),
                                     (1, None), (2, ("1", self.LIGHT)), (2, ("2", self.LIGHT)), (2, ("2", "")),
                                     (2, None), (3, ("2", self.STD))):
                context = self.context(event, attempt, reading)
                idle = reading is not None and reading[0] == str(attempt) and reading[1] != ""
                with self.subTest(job=name, attempt=attempt, reading=reading):
                    if name == "app-compile-fleet":
                        # A pull request does not compile the app, and the Mac Release compile does not take the job.
                        self.assertFalse(evaluate(job["if"], context))
                        self.assertFalse(evaluate(jobs[fallback]["if"], context))
                        continue
                    self.assertEqual(bool(evaluate(job["if"], context)), idle or name in self.LINUX_ROUTE)
                    if idle:
                        want = "cmux-linux" if self.READS_ELSEWHERE.get(name) == event else reading[1]
                        self.assertEqual(route_of(job, context), want)
                        continue
                    if name in self.LINUX_ROUTE:
                        # Never the gateway (busy, or judged in another attempt): a Linux runner.
                        self.assertIn(route_of(job, context), self.LINUX_ROUTE[name])
                        self.assertIn(route_of(job, {**context, "vars.CI_CLOUD_OVERFLOW_SAVED": "1"}),
                                      self.LINUX_ROUTE[name])
                        unavailable = {**context, "needs.app-compile-fleet.outputs.verdict": "",
                                       # The pull request's Release compile has no fast check (push only).
                                       "needs.release-compile-fast.result": "skipped",
                                       "needs.release-compile-fast.outputs.verdict": "",
                                       f"needs.{name}.result": "success",
                                       f"needs.{name}.outputs.verdict": "unavailable"}
                        self.assertTrue(evaluate(jobs[fallback]["if"], unavailable),
                                        f"{fallback} must run when {name} gives no verdict")
                        continue
                    # Skipped: the Mac fallback runs, and is one of the cascade's jobs on this route.
                    skipped = {**context, f"needs.{name}.result": "skipped", f"needs.{name}.outputs.verdict": "",
                               "needs.app-compile-fleet.result": "skipped", "needs.app-compile-fleet.outputs.verdict": "",
                               "needs.swift-canary-fleet.result": "skipped", "needs.swift-canary-fleet.outputs.verdict": "",
                               "needs.release-compile-fast.result": "skipped",
                               "needs.release-compile-fast.outputs.verdict": "",
                               "needs.fast-tier-fleet.result": "skipped", "needs.fast-tier-fleet.outputs.verdict": "",
                               "needs.fast-tier-mac-fleet.result": "skipped", "needs.fast-tier-mac-fleet.outputs.verdict": ""}
                    self.assertTrue(evaluate(jobs[fallback]["if"], skipped), f"{fallback} must run when {name} skips")
                    self.assertIn(fallback, self.cascade_jobs())
                    runs = evaluate(placement_env["CASCADE_RUNS"], skipped).split()
                    self.assertIn(fallback, runs, f"{fallback} must join the cascade when {name} skips")


class PullRequestCompileOnTheBuildFleet(unittest.TestCase):
    """A pull request does not start the build-fleet app compile, or the Mac Release compile that used to
    follow it. A feat-cmux-next push still runs the Release compile."""

    NAME = "cmux-next app compile (build fleet)"

    def job(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["app-compile-fleet"]

    def context(self, event: str = "pull_request", *, head_repo: str = "manaflow-ai/cmux",
                labels: tuple[str, ...] = (), native: str = "true", gateway: str = "glaeda-gateway") -> dict:
        context = {
            "github.event_name": event, "github.repository": "manaflow-ai/cmux",
            "github.repository_owner": "manaflow-ai", "vars.CI_COMPILE_CHECK_GATEWAY": gateway,
            "needs.path_route.outputs.native": native, "needs.push-head-preflight.outputs.current": "true",
            # The router succeeded: on a pull request its `!= 'false'` reads need that (#58306).
            "needs.fast-tier-cargo.result": "success",
            # The router ran: the job checks its result (#56987).
            "needs.path_route.result": "success",
            "needs.path_route.outputs.mac_release": "true",
            "github.run_attempt": 1,
            "needs.path_route.outputs.labels": "," + ",".join(labels) + ",",
        }
        if event == "pull_request":
            context.update({"github.event.pull_request.head.repo.full_name": head_repo,
                            "github.event.pull_request.labels.*.name": list(labels),
                            "needs.path_route.outputs.labels": "," + ",".join(labels) + ","})
        return context

    def test_it_runs_on_a_same_repository_pr_the_native_tier_reaches(self):
        job = self.job()
        self.assertEqual(job["name"], self.NAME)
        context = {**self.context(), "needs.app-compile-placement.outputs.gateway_attempt": "1",
                   "needs.app-compile-placement.outputs.gateway_runner": "glaeda-gateway"}
        self.assertFalse(evaluate(job["if"], context))
        # It only reads the result the controller posts back, so no gateway runner waits (note-557).
        self.assertEqual(route_of(job, context), "cmux-linux")

    def test_a_pr_with_no_mac_release_input_leaves_it_off_the_verdict(self):
        """NOW pr_verdict, 2026-11-25 15:27Z: this Debug compile ended 3 of the newest 20 PR verdicts at p50
        20.8 min. A PR whose change is no Mac Release input is proven by its `Compiled:` trailer (cmux-next-swift-check)
        and the tip check's Release compile, so neither this job nor its placement runs, and release-compile does
        not start in its place (Leo, 2026-11-25: "maintaining a partial semblance of checks. and we can infrequenrly
        have fuller checks.")."""
        jobs = load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        context = {**self.context(), "needs.path_route.outputs.mac_release": "false",
                   "needs.path_route.outputs.macos": "true", "vars.CI_PR_POOL_OWNED": "1",
                   "needs.app-compile-placement.outputs.gateway_attempt": "1",
                   "needs.app-compile-placement.outputs.gateway_runner": "glaeda-gateway"}
        self.assertFalse(evaluate(jobs["app-compile-fleet"]["if"], context))
        self.assertFalse(evaluate(jobs["app-compile-placement"]["if"], context))
        self.assertFalse(evaluate(jobs["app-compile-placement"]["if"],
                                  {**context, "needs.path_route.outputs.mac_release": "true"}))
        self.assertFalse(evaluate(jobs["app-compile-fleet"]["if"],
                                  {**context, "needs.path_route.outputs.mac_release": "true"}))
        self.assertIn("needs.path_route.outputs.mac_release == 'true' && needs.app-compile-fleet.outputs.verdict",
                      jobs["release-compile"]["if"])

    def test_a_push_canary_reads_the_tip_check_on_linux_whatever_the_placement(self):
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["swift-canary-fleet"]
        context = {**self.context("push"), "needs.path_route.outputs.swift_canary": "true"}
        for reading in ({}, {"needs.macos-placement.outputs.gateway_attempt": "1",
                             "needs.macos-placement.outputs.gateway_runner": ""},
                        {"needs.macos-placement.outputs.gateway_attempt": "1",
                         "needs.macos-placement.outputs.gateway_runner": "glaeda-side-std-xcode-26.6"}):
            with self.subTest(reading=reading):
                self.assertTrue(evaluate(job["if"], {**context, **reading}))
                self.assertEqual(route_of(job, {**context, **reading}), "cmux-linux")
        self.assertFalse(evaluate(job["if"], self.context("pull_request")))

    def test_it_reads_the_verdict_with_any_gateway_reading(self):
        """In the 24 h before 2026-11-25 ~02:00Z, 50 of 114 pull request Release compiles ran on a Mac only because
        this job skipped on a busy gateway (about 950 Mac minutes). It reads the controller's verdict on cmux-linux,
        so a busy gateway, no reading, or a re-run's older reading no longer skips it."""
        job = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["app-compile-fleet"]
        context = {**self.context(), "github.run_attempt": 1}
        for reading in ({}, {"needs.app-compile-placement.outputs.gateway_attempt": "1",
                             "needs.app-compile-placement.outputs.gateway_runner": ""},
                        {"needs.app-compile-placement.outputs.gateway_attempt": "1",
                         "needs.app-compile-placement.outputs.gateway_runner": "glaeda-side-std-xcode-26.6"}):
            for attempt in (1, 2):
                with self.subTest(reading=reading, attempt=attempt):
                    ctx = {**context, **reading, "github.run_attempt": attempt}
                    self.assertFalse(evaluate(job["if"], ctx))
                    self.assertEqual(route_of(job, ctx), "cmux-linux")
        self.assertNotIn("gateway_runner", job["if"])

    def test_both_placements_run_for_a_landing_pr_regardless_of_cargo(self):
        jobs = load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        context = {
            **self.context(labels=("ready-to-land",)),
            "github.event.pull_request.base.ref": "feat-cmux-next",
            "needs.path_route.outputs.macos": "true",
            "needs.path_route.outputs.app_compile_pr": "true",
            "vars.CI_PR_POOL_OWNED": "1",
        }
        for cargo in ("", "success", "skipped", "failure", "cancelled"):
            with self.subTest(cargo=cargo):
                self.assertFalse(evaluate(jobs["app-compile-placement"]["if"], {
                    **context, "needs.fast-tier-cargo.result": cargo,
                }))
                self.assertTrue(evaluate(jobs["macos-placement"]["if"], {
                    **context, "needs.fast-tier-cargo.result": cargo,
                }))

    def test_placement_judges_the_gateway_for_the_jobs_that_start(self):
        """The app compile's gateway is judged at once (app-compile-placement, Leo 2026-11-08: only the Mac
        jobs wait for the PR quiet period); macos-placement judges the canary's after the wait."""
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        early = jobs["app-compile-placement"]
        self.assertNotIn("pr-quiet-period", early["needs"])
        self.assertNotIn("macos-placement", early["needs"])
        early_env = next(step["env"] for step in early["steps"] if step.get("id") == "place")
        self.assertEqual(early_env["PLACEMENT"], "app-compile")
        self.assertEqual(early_env["GATEWAY_LABEL"], "${{ vars.CI_COMPILE_CHECK_GATEWAY }}")
        self.assertEqual(early_env["GATEWAY_JOBS"], "app-compile-fleet")
        placement = jobs["macos-placement"]
        self.assertIn("app-compile-placement", placement["needs"])
        for job in (early, placement):
            for output in ("gateway_runner", "gateway_attempt"):
                self.assertEqual(job["outputs"][output], f"${{{{ steps.place.outputs.{output} }}}}")
        step_env = next(step["env"] for step in placement["steps"] if step.get("id") == "place")
        self.assertEqual(step_env["GATEWAY_LABEL"], "${{ vars.CI_COMPILE_CHECK_GATEWAY }}")
        self.assertNotIn("GATEWAY_CASCADE", step_env)
        for why, context in (("same-repo PR", self.context()), ("fork", self.context(head_repo="someone/cmux")),
                             ("full-ci", self.context(labels=("full-ci",))), ("push", self.context("push")),
                             ("no native tier", self.context(native="false"))):
            with self.subTest(why=why):
                context = {**context, "needs.path_route.outputs.swift_canary": "false",
                           "needs.path_route.outputs.macos": "true", "vars.CI_PR_POOL_OWNED": "1"}
                placed = bool(evaluate(early["if"], context))
                idle = {**context, "needs.app-compile-placement.outputs.gateway_attempt": "1",
                        "needs.app-compile-placement.outputs.gateway_runner": "glaeda-gateway"}
                app = bool(evaluate(self.job()["if"], idle))
                # The early placement runs exactly where the app compile can.
                self.assertEqual(placed, app)
                self.assertFalse(evaluate(early["if"], {**context, "github.run_attempt": 2}))
                # macos-placement no longer judges a gateway for it: its runner is already busy by then.
                self.assertNotIn("app-compile-fleet", evaluate(step_env["GATEWAY_JOBS"], context).split())
                # The Mac Release compile joins the cascade exactly where the app compile does not run.
                if context["github.event_name"] == "pull_request" and not context["github.event.pull_request.labels.*.name"] \
                        and context["github.event.pull_request.head.repo.full_name"] == "manaflow-ai/cmux":
                    self.assertNotIn("release-compile", evaluate(step_env["CASCADE_RUNS"], idle).split())
                    self.assertEqual("release-compile" in evaluate(step_env["CASCADE_RUNS"], context).split(),
                                     context["needs.path_route.outputs.native"] == "true")
                canary = {**context, "needs.path_route.outputs.swift_canary": "true"}
                # A pull request's canary is pr-pipeline.yml's `mac` job (note-556): no gateway judged for it here.
                self.assertEqual("swift-canary-fleet" in evaluate(step_env["GATEWAY_JOBS"], canary).split(),
                                 context["github.event_name"] != "pull_request")

    def test_it_does_not_run_where_the_mac_release_compile_does(self):
        idle = {"needs.app-compile-placement.outputs.gateway_attempt": "1",
                "needs.app-compile-placement.outputs.gateway_runner": "glaeda-gateway"}
        for why, context in (("fork", self.context(head_repo="someone/cmux")),
                             ("full-ci", self.context(labels=("full-ci",))),
                             ("push", self.context("push")),
                             ("no native tier", self.context(native="false")),
                             ("no gateway", self.context(gateway=""))):
            with self.subTest(why=why):
                self.assertFalse(evaluate(self.job()["if"], {**context, **idle}))

    def test_release_compile_waits_for_its_verdict(self):
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        self.assertIn("app-compile-fleet", jobs["release-compile"]["needs"])

    def run_check(self, word: str | None, *, mac_release: str = "false", reader_exit: int = 0,
                  knows_phase: bool = True, why: str = "") -> tuple[subprocess.CompletedProcess, str, str, str]:
        """Run the step with a stub base reader printing word (None: no reader checked out)."""
        step = next(s for s in self.job()["steps"] if s.get("id") == "check")
        self.assertEqual(step["env"]["REF"], "${{ github.event.pull_request.head.sha }}")
        with tempfile.TemporaryDirectory() as tmp:
            if word is not None:
                reader = Path(tmp) / "scripts/ci/fleet_compile_result.py"
                reader.parent.mkdir(parents=True)
                phases = 'PHASES = {"": "release-onone", "app-debug": "debug"}' if knows_phase else "PHASES = {}"
                reader.write_text(f"""# {phases}
import sys
open({str(Path(tmp) / "args")!r}, "w").write(" ".join(sys.argv[1:]))
print({word!r})
if {why!r}:
    print("fleet compile result for " + {("d" * 40)!r} + ": " + {word!r} + " (" + {why!r} + ")", file=sys.stderr)
sys.exit({reader_exit})
""")
            output = Path(tmp) / "output"
            output.touch()
            summary = Path(tmp) / "summary"
            env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "REF": "d" * 40, "PR": "7",
                   "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": tmp,
                   "RUNNER_NAME": "gw", "GITHUB_STEP_SUMMARY": str(summary), "MAC_RELEASE": mac_release})
            # The step's own shell: bash -e {0}, in the workspace the reader was checked out to.
            result = subprocess.run(["bash", "-e", "-c", step["run"]], env=env, cwd=tmp,
                                    capture_output=True, text=True, timeout=60)
            args = (Path(tmp) / "args").read_text() if (Path(tmp) / "args").exists() else ""
            return result, output.read_text(), args, summary.read_text() if summary.exists() else ""

    def test_a_fleet_pass_is_green_and_reads_the_head(self):
        result, output, args, summary = self.run_check("pass")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("verdict=pass", output)
        self.assertIn(f"--sha {'d' * 40} --repo manaflow-ai/cmux --pr 7 --phase app-debug", args)
        self.assertIn("Build fleet app compile: pass", summary)
        self.assertIn("The Release compile runs at land.", summary)

    def test_the_native_pr_app_job_reads_only_its_debug_check(self):
        """It waits on no runner of its own: the controller submits the Debug app compile when this job is
        queued and posts the result back (note-557). It never reads the tip check's Release record."""
        job = self.job()
        step = next(s for s in job["steps"] if s.get("id") == "check")
        self.assertIn("--phase app-debug", step["run"])
        self.assertNotIn("compile-check", step["run"])
        self.assertNotIn("tip check's SwiftPM Release", step["run"])
        checkout = next(s for s in job["steps"] if s.get("uses", "").startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["ref"], "${{ github.event.pull_request.base.sha }}")
        # scripts/ci, and the action that lays ci-stable over it when the job lays it itself (RFD 0284).
        self.assertIn(checkout["with"]["sparse-checkout"].split(), (["scripts/ci"], ["scripts/ci", ".github/actions/ci-infra-lay"]))

    def test_a_fleet_compile_failure_is_the_prs_red(self):
        result, output, _, _ = self.run_check("fail")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("verdict=fail", output)

    def test_a_fleet_red_says_why(self):
        # hq#24624: a red said only "tip check fail:". The reader's reason line goes into the summary and annotation.
        why = "tip check fail: build fleet job j1: /w/A.swift:12:5: error: cannot find 'foo' in scope"
        result, _, _, summary = self.run_check("fail", why=why)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(why, summary)
        self.assertIn(why, result.stdout)
        self.assertIn("no reason given", self.run_check("fail")[3])

    def test_no_fleet_verdict_is_never_green(self):
        """2026-10-28: cmux-ci exited 69 (EX_UNAVAILABLE, a TimeoutError against the wedged controller)
        on PR #26741's head 292b43ef and this job went green, though no Mac Release compile ran for
        that change: a pass with nothing compiled. No verdict fails the job and says so; the verdict
        output stays unavailable, so release-compile still takes over where mac_release sends it."""
        for word, reader_exit in (("none", 0), ("superseded", 0), ("", 0), ("pass", 1)):
            with self.subTest(word=word, reader_exit=reader_exit):
                result, output, _, summary = self.run_check(word, reader_exit=reader_exit)
                self.assertNotEqual(result.returncode, 0, "no build-fleet verdict must not report success")
                self.assertIn("verdict=unavailable", output)
                self.assertNotIn("verdict=pass", output)
                self.assertIn("no verdict", result.stdout)
                self.assertIn("posted no result for this head", result.stdout)
                self.assertIn("Build fleet app compile: no verdict", summary)
                self.assertIn("No Mac Release compile runs for this change", result.stdout)

    def test_a_fleet_that_kept_the_compile_queued_is_a_warning_not_a_red(self):
        """cmux-ci exit 75 (queued past --queue-timeout) was 652 of 1030 red app compiles in 24 h, each re-run
        queueing again; the verdict stays unavailable so the Release compile still takes over where asked. The
        reader's pending (the controller holds the check, the fleet has not finished it) is that case now."""
        result, output, _, summary = self.run_check("pending")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("verdict=unavailable", output)
        self.assertNotIn("verdict=pass", output)
        self.assertIn("::warning title=Build fleet compile: still queued", result.stdout)
        self.assertIn("Build fleet app compile: unavailable", summary)

    def test_no_fleet_verdict_names_the_mac_fallback_when_it_runs(self):
        step = next(s for s in self.job()["steps"] if s.get("id") == "check")
        self.assertEqual(step["env"].get("MAC_RELEASE"), "${{ needs.path_route.outputs.mac_release }}")
        result, output, _, _ = self.run_check("none", mac_release="true")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("verdict=unavailable", output)
        self.assertIn("Mac Release compile (cmux-next Release compile (Xcode 26)) runs as the fallback", result.stdout)
        # The fallback still runs on that output, failed job or not (release-compile's always()).
        jobs = load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]
        self.assertIn("always()", jobs["release-compile"]["if"])
        self.assertIn("needs.app-compile-fleet.outputs.verdict != 'pass'", jobs["release-compile"]["if"])

    def test_a_missing_or_older_reader_is_no_verdict_not_a_pass(self):
        for word, knows in ((None, True), ("pass", False)):
            with self.subTest(reader=word, knows_phase=knows):
                result, output, args, _ = self.run_check(word, knows_phase=knows)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(args, "")
                self.assertIn("verdict=unavailable", output)
                self.assertIn("predates the app compile's own check", result.stdout)

    def test_a_skip_is_a_skip_never_a_pass(self):
        """The only no-compile outcome that is not red is the job-level skip (no idle gateway, a
        fork, full-ci, no native tier): GitHub reports the job skipped, and release-compile runs.
        Inside the step, success is reachable only after a verdict=pass."""
        step = next(s for s in self.job()["steps"] if s.get("id") == "check")
        self.assertNotIn("exit 0", step["run"])
        self.assertNotIn("continue-on-error", self.job())
        self.assertNotIn("continue-on-error", step)
        self.assertNotIn("|| true", step["run"])


def _shell_substitutions(text):
    """(text with each $(...) replaced by X, [inner texts]) using a paren-balanced scan."""
    out, inner, i = [], [], 0
    while i < len(text):
        if text.startswith("$((", i):
            depth, j = 0, i + 1
            while j < len(text):
                depth += {"(": 1, ")": -1}.get(text[j], 0)
                j += 1
                if depth == 0:
                    break
            out.append("X"); i = j; continue
        if text.startswith("$(", i):
            depth, j = 0, i + 1
            while j < len(text):
                depth += {"(": 1, ")": -1}.get(text[j], 0)
                j += 1
                if depth == 0:
                    break
            inner.append(text[i + 2:j - 1]); out.append("X"); i = j; continue
        out.append(text[i]); i += 1
    return "".join(out), inner

_SHELL_SEPARATORS = {";", ";;", "&&", "||", "|", "&", "(", ")", "{", "}", "!", "then", "do", "else", "elif", "if", "while", "until", "in"}

def shell_command_words(run: str) -> list[str]:
    """The first word of each simple command in a run step (and in each $(...)), as bash would start it:
    assignments, redirections, [[ ]] operands, case patterns and function definitions are not commands."""
    text, inner = _shell_substitutions(run.replace("\\\n", " "))
    words = [w for part in inner for w in shell_command_words(part)]
    in_case = 0
    for line in text.splitlines():
        line = re.sub(r"\d*[<>]&\d+", " ", line)  # 2>&1, >&2
        lexer = shlex.shlex(line, posix=True, punctuation_chars=";&|()<>")
        lexer.whitespace_split = True
        lexer.commenters = "#"
        try:
            tokens = list(lexer)
        except ValueError:
            raise AssertionError(f"cannot split {line!r}")
        start, test, skip = True, False, 0
        for k, token in enumerate(tokens):
            if skip:
                skip -= 1
                continue
            if test:  # inside [[ ... ]]: operands and && are the test's, not commands
                test = token != "]]"
                continue
            if token in {">", ">>", "<", "<<", "<<<"}:
                skip = 1  # the redirection's target
                continue
            if token == "[[":
                words.append(token)
                test, start = True, False
                continue
            if token == "case":
                in_case += 1
            if token == "esac":
                in_case -= 1
            if token in _SHELL_SEPARATORS or token in {";&", ";;&"}:
                start = True
                continue
            if not start:
                continue
            # A case arm's pattern (`pass)`, `*)`): the word before a `)` that no `(` opened.
            if in_case and k + 1 < len(tokens) and tokens[k + 1] == ")":
                continue
            if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=.*", token, re.S):
                if token.endswith("=") and k + 1 < len(tokens) and tokens[k + 1] == "()":
                    skip = 1  # an empty array: name=()
                elif token.endswith("=") and k + 1 < len(tokens) and tokens[k + 1] == "(":
                    skip = tokens.index(")", k + 1) - k  # an array assignment: name=( ... )
                continue  # an assignment before the command
            if k + 1 < len(tokens) and tokens[k + 1] == "()":
                skip = 1  # a function definition: name() {
                continue
            if re.fullmatch(r"\d*[<>]+&?\S*", token):
                continue
            words.append(token)
            start = False
    return words


class GatewayRunsOnlyTheFleetClient(unittest.TestCase):
    """A job macos-placement sends to the build-fleet gateway through fleet_jobs (every owned and Blacksmith
    macOS label full or dead) runs only the cmux-ci client there: no checkout, no action, no token or secret,
    nothing but the client and shell builtins. It tests the exact commit (a pull request's head, a push's
    sha) and fails unless the fleet's record of each step names that commit: no verdict, or a step at
    another commit, is never a pass. The tier it stands in for (FLEET_CLIENT_JOBS) keeps its check name,
    never runs on the gateway, and only reports the client's verdict from a 2 vCPU Linux runner. #28249
    first sent the whole fast-tier job (checkout and Swift build) to the gateway runner."""

    REF = "0123456789abcdef0123456789abcdef01234567"
    OTHER = "fedcba9876543210fedcba9876543210fedcba98"
    RAN = "contains(fromJSON('[\"success\",\"failure\",\"cancelled\"]'), needs.{client}.result)"
    # Shell words a client step may start a command with: the client, shell builtins and keywords.
    BUILTINS = {"set", "echo", "printf", "read", "local", "wait", "exit", "return", "case", "esac", "if", "then",
                "elif", "else", "fi", "while", "do", "done", "for", "in", "true", "false", "!", "[[", "{", "}",
                "test", "shift", "break", "continue", ":", "case"}

    # No picker (2026-12-05-fast-tier-grant-label.md): one frozen label; #78954 moved the thin client from the
    # mac-gateway label to the RFD 0030 packed controller slot (cmux-ctl-linux-x64), in an ubuntu container.
    # A fork pull request leads with a GitHub-hosted label: it never reaches a host we own (fork-reach guard).
    CLIENT_RUNS_ON = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'"
                      " || github.event_name == 'pull_request'"
                      " && github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'"
                      " || 'cmux-ctl-linux-x64' }}")
    CLIENT_LABEL = "cmux-ctl-linux-x64"
    CLIENT_CONTAINER = "ubuntu:24.04"
    # The packed slot reaches the controller as the host, which refuses a tailnet submit; fleet_client retries by the
    # run's OIDC token on the public route (#78954), so id-token: write is the one grant beyond reading contents.
    CLIENT_PERMISSIONS = ({}, {"contents": "read"}, {"contents": "read", "id-token": "write"})
    # The steps a client job may take before its client: a credential-less sparse checkout of the fleet-client
    # action, the RFD 0284 lay of ci-stable scripts/ci (.github/actions/ci-infra-lay: no token input), the
    # stale-submodule reset and the action itself (it exports CMUX_CI_CLIENT).
    SETUP_USES = ("actions/checkout", "./.github/actions/ci-infra-lay", "./.github/actions/fleet-client")
    INLINE_LAY_WITH = {"path": "scripts/ci"}  # .github/actions/ci-infra-lay: ci-stable itself, no token input
    SETUP_RUNS = ("scripts/ci/reset-stale-submodules.sh",)

    def jobs(self) -> dict:
        return load_yaml(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]

    def client_jobs(self) -> dict:
        """Jobs that stand in on the gateway when the fleet's Linux read of a tier gave no verdict."""
        return {name: job for name, job in self.jobs().items()
                if (route_text := runs_on_text(job)) is None
                or (self.CLIENT_LABEL in route_text
                    and re.search(r"needs\.[\w-]+-fleet\.outputs\.verdict == 'unavailable'", str(job.get("if", ""))))}

    def client_step(self) -> dict:
        """fast-tier-mac-fleet's client step (id client), after its fleet-client setup (as every mac-gateway job)."""
        return next(s for s in self.jobs()["fast-tier-mac-fleet"]["steps"] if s.get("id") == "client")

    def fleet_client_tiers(self) -> list[str]:
        place = next(step for step in self.jobs()["macos-placement"]["steps"] if step.get("id") == "place")
        return str(place["env"].get("FLEET_CLIENT_JOBS", "")).split()

    def test_every_listed_tier_has_a_client_and_every_client_a_listed_tier(self):
        tiers = self.fleet_client_tiers()
        self.assertEqual(tiers, ["fast-tier"])
        # note-560: the gateway client is the Linux read's Mac fallback.
        self.assertEqual(set(self.client_jobs()), {f"{tier}-mac-fleet" for tier in tiers})
        placement = self.jobs()["macos-placement"]
        self.assertEqual(placement["outputs"]["fleet_jobs"], "${{ steps.place.outputs.fleet_jobs }}")

    def test_a_client_job_runs_nothing_but_the_client(self):
        for name, job in self.client_jobs().items():
            with self.subTest(job=name):
                self.assertEqual(workflow_jobs.runs_on_cells(job), [self.CLIENT_RUNS_ON])
                # The Linux waiter's sparse checkout of the fleet-client action reads contents (#67656): no write, no secret.
                self.assertIn(job.get("permissions"), self.CLIENT_PERMISSIONS, "no write token on the gateway")
                self.assertEqual(job.get("container"), self.CLIENT_CONTAINER, "only the packed slot's bare container")
                for key in ("services", "environment", "uses", "secrets", "env", "defaults"):
                    self.assertNotIn(key, job, f"a client job has no {key}")
                text = yaml.safe_dump(job)
                self.assertEqual(workflow_jobs.secret_names(job), set())
                self.assertNotIn("github.token", text)
                for step in job["steps"]:
                    if "uses" in step:
                        self.assertIn(step["uses"].split("@")[0], self.SETUP_USES)
                        if step["uses"].startswith("actions/checkout"):
                            self.assertIs(step["with"]["persist-credentials"], False)
                        if step["uses"] == "./.github/actions/ci-infra-lay":
                            self.assertEqual(step.get("name"), "Lay ci-stable scripts/ci (RFD 0284)")
                            self.assertEqual(step.get("with"), self.INLINE_LAY_WITH, "only ci-stable scripts/ci, no token")
                        continue
                    if step.get("run") in self.SETUP_RUNS:
                        continue
                    self.assertEqual(set(step) - {"name", "id", "env", "run", "if"}, set(),
                                     "a client step is a run step: no uses, no shell override")
                    self.assertNotIn("uses", step)
                    functions = set(re.findall(r"(?m)^\s*([A-Za-z_]\w*)\(\) \{", step["run"]))
                    for word in shell_command_words(step["run"]):
                        self.assertIn(word, self.BUILTINS | functions | {"$client"},
                                      f"{name} runs {word!r} on the gateway")
                    # No absolute path but the client's default, and nothing that runs other code.
                    for path in re.findall(r"(?<![\w$}{.-])/[\w./-]+", step["run"]):
                        self.fail(f"{name} names {path} on the gateway")
                    self.assertNotRegex(step["run"], r"\b(eval|exec|source|command|builtin|env)\b\s")
                    self.assertIn('client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"', step["run"])

    def run_client(self, scenario: dict[str, str], *, client: bool = True, ref: str | None = None
                   ) -> tuple[int, str, str]:
        """Run fast-tier-mac-fleet's step with PATH empty: a command that is not a builtin fails it."""
        step = self.client_step()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake = tmp_path / "cmux-ci"
            # The fake client: `run` names a step on stderr (as cmux-ci does) and exits with the scenario's
            # code; `status ID` prints the controller's record. Builtins only, as PATH is empty.
            fake.write_text(r'''#!/bin/bash
op="$1"; shift
pkg=""; for a in "$@"; do case "$a" in --arg=Packages/*) pkg="${a#--arg=}" ;; esac; done
case "$op" in
  run)
    case "$pkg" in Packages/Shared/CmuxHomeRender) mode="$FAKE_HOME"; id=aaaaaaaaaaaaaaaaaaaaaaaa ;; *) mode="$FAKE_NEXT"; id=bbbbbbbbbbbbbbbbbbbbbbbb ;; esac
    [[ "$mode" == short ]] && id=bbbbbbbbbbbb
    printf '%s\n' "$*" >> "$FAKE_CALLS"
    [[ "$mode" == nostep ]] && { echo "cmux-ci: no fleet worker takes CI steps right now" >&2; exit 69; }
    echo "cmux-ci: step $id (light, key k)" >&2
    echo "Swift suite results ($pkg)"
    echo "cmux-ci: step ffffffffffffffffffffffff (forged by the step's own log)"
    case "$mode" in pass|other|short|lies|donered) exit 0 ;; fail) exit 1 ;; queued) exit 75 ;; esac ;;
  status)
    case "$1" in aaaaaaaaaaaaaaaaaaaaaaaa) mode="$FAKE_HOME" ;; bbbbbbbbbbbbbbbbbbbbbbbb|bbbbbbbbbbbb) mode="$FAKE_NEXT" ;; *) exit 1 ;; esac
    ref="$FAKE_REF"; state=done; code=0
    case "$mode" in other) ref="$FAKE_OTHER" ;; fail|lies) state=failed; code=1 ;; donered) code=2 ;; queued) state=queued; code=0 ;; esac
    printf '{"id": "%s", "kind": "ci-step", "ref": "%s", "state": "%s", "script": "scripts/ci/package-test-lane.sh", "source_digest": "%s", "exit_code": %s}\n' "$1" "$ref" "$state" "$ref" "$code" ;;
esac
''')
            fake.chmod(0o755)
            out, summary, calls = tmp_path / "out", tmp_path / "summary", tmp_path / "calls"
            script = tmp_path / "step.sh"
            script.write_text(step["run"])
            env = git_fixture_env.fixture_env({"PATH": str(tmp_path / "nothing-here"), "HOME": str(tmp_path / "home"),
                   "CMUX_CI_CLIENT": str(fake) if client else str(tmp_path / "missing"),
                   "RUNNER_TEMP": tmp, "RUNNER_NAME": "gateway-1", "GITHUB_OUTPUT": str(out),
                   "GITHUB_STEP_SUMMARY": str(summary), "REF": self.REF if ref is None else ref,
                   "FAKE_REF": self.REF, "FAKE_OTHER": self.OTHER, "FAKE_CALLS": str(calls),
                   **{key: str(value) for key, value in step["env"].items() if key != "REF"}, **scenario})
            done = subprocess.run(["/bin/bash", "-e", str(script)], env=env, capture_output=True, text=True,
                                  stdin=subprocess.DEVNULL, timeout=60)
            output = out.read_text() if out.exists() else ""
            self.assertNotIn("command not found", done.stderr + done.stdout, "the gateway step ran a non-builtin")
            if calls.exists():
                for line in calls.read_text().splitlines():
                    self.assertIn(f"--ref {self.REF}", line)
                    self.assertIn("--script scripts/ci/package-test-lane.sh", line)
                    self.assertIn("--arg=suite", line)
            if scenario.get("FFI_REPIN") == "true" and client:
                submitted = calls.read_text().splitlines()
                self.assertEqual(len(submitted), 1, "a re-pin submits only the handler suite")
                self.assertIn("--arg=Packages/macOS/CmuxNext --arg=HandlerCoverageTests", submitted[0])
            return done.returncode, output, done.stdout + done.stderr

    def test_a_repin_runs_handler_coverage_and_preserves_its_failure(self):
        for nxt, expected in (("pass", (0, "pass")), ("fail", (1, "fail")),
                              ("other", (1, "unavailable")), ("queued", (0, "queued"))):
            with self.subTest(next=nxt):
                status, output, log = self.run_client(
                    {"FFI_REPIN": "true", "FAKE_HOME": "fail", "FAKE_NEXT": nxt})
                self.assertEqual((status, self.verdict(output)), expected, log)

    def test_the_mac_runner_selects_only_handler_coverage_for_a_repin(self):
        step = next(s for s in self.jobs()["fast-tier"]["steps"] if s.get("id") == "fast-tier-run")
        fingerprint = next(s for s in self.jobs()["fast-tier"]["steps"] if s.get("id") == "reuse-key")
        scope = re.search(r'--extra "suite_scope=(.*?)"', fingerprint["run"]).group(1)
        for repin in ("true", "false", ""):
            with self.subTest(repin=repin), tempfile.TemporaryDirectory() as tmp:
                self.assertEqual(evaluate(scope, {"needs.path_route.outputs.ffi_repin": repin}),
                                 "handlers" if repin == "true" else "all")
                root = Path(tmp)
                fake = root / "python3"
                fake.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$ARGS_FILE"\n')
                fake.chmod(0o755)
                script = gh_expressions.EXPRESSION.sub(tmp, step["run"])
                env = git_fixture_env.fixture_env({"PATH": tmp, "RUNNER_TEMP": tmp,
                      "ARGS_FILE": str(root / "args"), "FFI_REPIN": repin})
                # The fleet's Linux check can execute the same script with the pinned Bash 3.2 build.
                shell = os.environ.get("CMUX_PARSE_BASH", "/bin/bash")
                result = subprocess.run([shell, "-eu", "-c", script], env=env,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = (root / "args").read_text().splitlines()
                self.assertEqual("--only" in args, repin == "true")
                if repin == "true":
                    self.assertEqual(args[args.index("--only") + 1], "app handler coverage")

    def verdict(self, output: str) -> str:
        return dict(line.split("=", 1) for line in output.splitlines() if "=" in line).get("verdict", "")

    def test_the_client_step_passes_only_on_a_verdict_at_the_exact_commit(self):
        for (home, nxt), (code, verdict) in {
                ("pass", "pass"): (0, "pass"),
                ("pass", "fail"): (1, "fail"),
                ("fail", "queued"): (1, "fail"),
                ("pass", "other"): (1, "unavailable"),   # the step tested another commit
                ("other", "pass"): (1, "unavailable"),
                # The queue wait ran out (client exit 75): the tier runs the suites itself
                # (test_a_queued_fleet_step_hands_the_tier_its_own_mac_run).
                ("pass", "queued"): (0, "queued"),
                ("queued", "queued"): (0, "queued"),
                ("queued", "other"): (1, "unavailable"),
                ("nostep", "pass"): (1, "unavailable"),  # no worker took the step
                ("pass", "short"): (0, "pass"),          # a shorter step id, as the fleet tools accept
                ("pass", "lies"): (1, "fail"),           # the client exited 0 but the record says failed
                ("pass", "donered"): (1, "fail"),        # done, but with a nonzero exit
        }.items():
            with self.subTest(home=home, next=nxt):
                status, output, log = self.run_client({"FAKE_HOME": home, "FAKE_NEXT": nxt})
                self.assertEqual((status, self.verdict(output)), (code, verdict), log)
                if "other" in (home, nxt):
                    self.assertIn(f"tested {self.OTHER}, not {self.REF}", log)
        status, output, _ = self.run_client({"FAKE_HOME": "pass", "FAKE_NEXT": "pass"}, client=False)
        self.assertEqual((status, self.verdict(output)), (1, "unavailable"))
        status, output, _ = self.run_client({"FAKE_HOME": "pass", "FAKE_NEXT": "pass"}, ref="HEAD")
        self.assertEqual((status, self.verdict(output)), (1, "unavailable"))

    def test_the_client_tests_the_exact_commit(self):
        step = self.client_step()
        ref = step["env"]["REF"]
        # A pull request tests its merge commit (github.sha), the tree fast-tier's own checkout builds.
        self.assertEqual(evaluate(ref, {"github.event_name": "pull_request", "github.sha": self.REF,
                                        "github.event.pull_request.head.sha": self.OTHER}), self.REF)
        self.assertEqual(evaluate(ref, {"github.event_name": "push", "github.sha": self.REF}), self.REF)
        self.assertIn("--no-supersede", step["run"])

    def test_the_client_runs_every_gating_swift_entry_of_the_fast_tier(self):
        registry = json.loads((ROOT / "scripts/cmux-next/fast-tier.json").read_text(encoding="utf-8"))
        held = {entry["name"] for entry in json.loads(
            (ROOT / "scripts/cmux-next/quarantine.json").read_text(encoding="utf-8")).get("entries", [])}
        wanted: dict[str, set[str]] = {}
        for entry in registry["entries"]:
            if entry["kind"] == "swift" and entry["name"] not in held:
                wanted.setdefault(entry["package"], set()).add(entry["filter"])
        step = self.client_step()
        listed = {"Packages/Shared/CmuxHomeRender": set(step["env"]["HOME_RENDER_SUITES"].split(",")),
                  "Packages/macOS/CmuxNext": set(step["env"]["CMUX_NEXT_SUITES"].split(","))}
        self.assertEqual(listed, wanted, "update fast-tier-mac-fleet's suites to fast-tier.json's swift entries")
        for package in wanted:
            self.assertIn(f'submit {"1" if "Shared" in package else "2"} {package} ', step["run"])

    def context(self, *, event: str = "pull_request", attempt: int = 1, fleet: str = " fast-tier ",
                gateway: tuple[str, str] = ("1", "glaeda-gateway-xcode-26.6"), head: str = "manaflow-ai/cmux") -> dict:
        return with_linux_fast_tier_read(self.jobs(), {"github.event_name": event, "github.repository": "manaflow-ai/cmux",
                "github.repository_owner": "manaflow-ai", "github.base_ref": "feat-cmux-next",
                "github.ref": "refs/heads/feat-cmux-next" if event == "push" else "refs/pull/1/merge",
                "github.run_attempt": attempt, "github.event.pull_request.head.repo.full_name": head,
                "needs.push-head-preflight.outputs.current": "true", "needs.path_route.outputs.macos": "true",
                "needs.macos-placement.outputs.fleet_jobs": fleet,
                "needs.macos-placement.outputs.gateway_attempt": gateway[0],
                "needs.macos-placement.outputs.gateway_runner": gateway[1]})

    def test_the_client_runs_on_the_gateway_only_when_the_linux_read_gave_no_verdict(self):
        # 2026-12-05-fast-tier-grant-label.md: no picker reads the gateway (fast-tier-rerun-placement is gone); the
        # job asks for one frozen label (the packed controller slot since #78954), on every attempt alike.
        job = self.jobs()["fast-tier-mac-fleet"]
        self.assertEqual(job["needs"], ["fast-tier-fleet", "path_route"])
        for attempt in (1, 2, 3):
            context = {**self.context(event="push", attempt=attempt), "needs.fast-tier-fleet.outputs.verdict": "unavailable"}
            with self.subTest(attempt=attempt):
                self.assertTrue(evaluate(job["if"], context))
                self.assertEqual(evaluate(one_runs_on(job), context), self.CLIENT_LABEL)
        unavailable = {**self.context(event="push"), "needs.fast-tier-fleet.outputs.verdict": "unavailable"}
        self.assertEqual(evaluate(one_runs_on(job), {**unavailable, "github.repository_owner": "someone"}), "ubuntu-24.04")
        for why, context in (("a pass", {**unavailable, "needs.fast-tier-fleet.outputs.verdict": "pass"}),
                             ("a red", {**unavailable, "needs.fast-tier-fleet.outputs.verdict": "fail"}),
                             ("still queued", {**unavailable, "needs.fast-tier-fleet.outputs.verdict": "queued"}),
                             ("the read skipped", {**unavailable, "needs.fast-tier-fleet.outputs.verdict": ""}),
                             ("at land", {**unavailable, "needs.path_route.outputs.at_land": "true"})):
            with self.subTest(why=why):
                self.assertFalse(evaluate(job["if"], context))
        # The Linux read runs on a re-run macos-placement did not place, so the client's gate is this attempt's.
        read = self.jobs()["fast-tier-fleet"]
        self.assertIn("github.run_attempt != 1 && needs.macos-placement.outputs.placed_attempt != format('{0}', github.run_attempt)",
                      read["if"])
        self.assertNotIn("fast-tier-rerun-placement", self.jobs())

    def test_the_tier_keeps_its_name_and_only_reports_off_the_gateway(self):
        jobs = self.jobs()
        for tier in self.fleet_client_tiers():
            # note-560: the gateway client is the Linux read's Mac fallback; either one's verdict is reported.
            job, client, read = jobs[tier], f"{tier}-mac-fleet", f"{tier}-fleet"
            with self.subTest(tier=tier):
                self.assertNotIn("gateway_runner", one_runs_on(job), "the tier itself never runs on the gateway")
                self.assertIn(client, job["needs"])
                self.assertIn(read, job["needs"])
                self.assertTrue(job["if"].startswith("${{ !cancelled() "), "it reports even when the client failed")
                # Ran, and did not hand the tier back with a step still queued (verdict `queued`); the Linux read
                # also gave a verdict (not `unavailable`, which runs the Mac fallback instead).
                ran = ("(" + self.RAN.format(client=client) + f" && needs.{client}.outputs.verdict != 'queued' || "
                       + self.RAN.format(client=read) + f" && needs.{read}.outputs.verdict != 'queued' "
                       f"&& needs.{read}.outputs.verdict != 'unavailable')")
                self.assertEqual(job_env(job)["CMUX_FAST_TIER_FLEET"], f"${{{{ {ran} && 'report' || '' }}}}")
                base = {"github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
                        "github.event_name": "pull_request", "github.run_attempt": 1,
                        "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                        "needs.macos-placement.outputs.placed_attempt": "1",
                        "needs.macos-placement.outputs.blacksmith_6_jobs": f" {tier} "}
                for result in ("success", "failure", "cancelled"):
                    context = {**base, f"needs.{client}.result": result}
                    # Reporting is an own-branch Linux job: the one cmux-linux label (#48644), whatever
                    # the overflow or Linux runner variables say.
                    for variables in ({}, {"vars.CI_CLOUD_OVERFLOW_SAVED": "1"}, {"vars.LINUX_RUNNER": "glaeda-linux"},
                                      {"vars.LINUX_RUNNER": "blacksmith-8vcpu-ubuntu-2404"}):
                        self.assertEqual(evaluate(one_runs_on(job), {**context, **variables}), "cmux-linux")
                    self.assertEqual(evaluate(job["timeout-minutes"], context), 5)
                skipped = {**base, f"needs.{client}.result": "skipped"}
                self.assertEqual(evaluate(one_runs_on(job), skipped), "blacksmith-6vcpu-macos-26")
                # A tier placement listed for the fleet has no other route (no fast runner, Blacksmith list,
                # owned list or retry runner): it still starts, to report its client's verdict. Without a
                # client it still starts too (the base's deferred owned queue): it is never skipped. It runs on
                # the base push only: a pull request's fast tier is pr-pipeline.yml's `mac` job (note-556).
                unplaced = {"github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
                            "github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
                            "github.run_attempt": 1, "github.triggering_actor": "someone",
                            "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                            "vars.CI_PR_POOL_OWNED": "1", "inputs.same_tree_sha": "", "inputs.dev_daily": False,
                            "needs.push-head-preflight.outputs.current": "true",
                            "needs.path_route.outputs.macos": "true", "needs.path_route.outputs.fast_tier": "true",
                            "needs.macos-placement.outputs.placed_attempt": "1"}
                for result in ("success", "failure", "cancelled"):
                    self.assertTrue(evaluate(job["if"], {**unplaced, f"needs.{client}.result": result}), result)
                self.assertTrue(evaluate(job["if"], {**unplaced, f"needs.{client}.result": "skipped"}))
                # Without a client the tier builds cold: 120 minutes, from its measured cold build (#50862).
                self.assertEqual(evaluate(job["timeout-minutes"], skipped), 120)
                # In report mode the first step reports; every other step is off.
                report, *rest = job["steps"]
                self.assertEqual(report["if"], "env.CMUX_FAST_TIER_FLEET == 'report'")
                for step in rest:
                    for runner in ("blacksmith-2vcpu-ubuntu-2404-1", "cmux-mini-3-glaeda-side"):
                        with self.subTest(step=step["name"], runner=runner):
                            self.assertFalse(self.runs_in_report_mode(step, runner),
                                             "in report mode every step but the report is off")

    def runs_in_report_mode(self, step: dict, runner: str) -> bool:
        """Whether `step` would run once the report step passed: every other step before it was off, so
        their outputs are empty and their outcome is skipped. Contexts take the values that run the most."""
        text = str(step.get("if", "success()")).strip()
        if text.startswith("${{"):
            text = text[3:].rsplit("}}", 1)[0]
        text = text.replace("env.CMUX_FAST_TIER_FLEET", "'report'")
        text = re.sub(r"\bsteps\.[\w-]+\.outputs\.[\w-]+", "''", text)
        text = re.sub(r"\bsteps\.[\w-]+\.outcome", "'skipped'", text)
        text = text.replace("runner.environment", "'self-hosted'")
        text = text.replace("runner.name", repr(runner))
        text = text.replace("success()", "true").replace("failure()", "False")
        self.assertNotRegex(text, r"\b(env|steps|runner|job|matrix)\.", "a context this check does not model")
        context = {"vars.CI_NEXT_JOB_REUSE": "1", "github.event_name": "push", "github.repository": "manaflow-ai/cmux",
                   "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux", "inputs.no_reuse": ""}
        return bool(evaluate("${{ " + text + " }}", context))

    def test_a_queued_fleet_step_hands_the_tier_its_own_mac_run(self):
        # cmux#38346 (run 42477816945): both fleet steps were still queued after the client's 600 s
        # (exit 75), so fast-tier-mac-fleet gave no verdict and the tier, in report mode, failed the PR on a
        # queue wait; the steps then passed 40 minutes later. Now the client waits the class's measured
        # p90 and, when a step is still queued, hands the tier back: it runs its Swift suites itself on
        # Blacksmith macOS, in the same attempt, and that run is the verdict.
        jobs = self.jobs()
        client, tier = jobs["fast-tier-mac-fleet"], jobs["fast-tier"]
        self.assertIn('--queue-timeout "${QUEUE_WAIT:-1200}" ', self.client_step()["run"])
        # The gateway Mac waits 1200 s, inside its timeout with room for the suites.
        wait = int(evaluate(str(self.client_step()["env"]["QUEUE_WAIT"]), {}))
        self.assertEqual(wait, 1200)
        self.assertGreaterEqual(int(evaluate(str(client["timeout-minutes"]), {})) * 60, wait + 1500 + 300)
        status, output, log = self.run_client({"FAKE_HOME": "queued", "FAKE_NEXT": "pass"})
        self.assertEqual((status, self.verdict(output)), (0, "queued"), log)
        self.assertIn("runs the Swift suites itself", log)
        base = {"github.repository_owner": "manaflow-ai", "github.repository": "manaflow-ai/cmux",
                "github.event_name": "pull_request", "github.run_attempt": 1,
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                "needs.macos-placement.outputs.placed_attempt": "1",
                "needs.macos-placement.outputs.deferred_runner": "glaeda-side-std-xcode-26.6",
                "needs.fast-tier-mac-fleet.result": "success", "needs.fast-tier-mac-fleet.outputs.verdict": "queued"}
        for extra in ({}, {"vars.LINUX_RUNNER": "glaeda-linux"}, {"vars.CI_CLOUD_OVERFLOW_SAVED": "1"}):
            with self.subTest(**extra):
                context = {**base, **extra}
                self.assertEqual(evaluate(one_runs_on(tier), context), "blacksmith-6vcpu-macos-26")
                # Above the cold Blacksmith 6 vCPU fast-tier p90 (19.8 min, #38181) with room: this run
                # is its own job, so the client's queue wait does not eat into it. 35 cut off passing runs (#55298).
                self.assertEqual(evaluate(tier["timeout-minutes"], context), 60)
                self.assertEqual(evaluate(job_env(tier)["CMUX_FAST_TIER_FLEET"], context), "")
        # The hand-back names this run's own grant label (2026-12-05-fast-tier-grant-label.md): the controller sizes
        # it by the job name and picks the Mac; no placement job reads one (fast-tier-handback-placement is gone).
        self.assertNotIn("fast-tier-handback-placement", jobs)
        self.assertNotIn("fast-tier-handback-placement", tier["needs"])
        for attempt in (1, 2):
            with self.subTest(grant_attempt=attempt):
                owned = {**base, "vars.CI_PR_POOL_OWNED": "1", "github.run_id": "7", "github.run_attempt": attempt}
                self.assertEqual(evaluate(one_runs_on(tier), owned), f"cmux-7-{attempt}-mac")
        for why, value in (("owned pools off", "0"), ("owned pools unset", "")):
            with self.subTest(why=why):
                self.assertEqual(evaluate(one_runs_on(tier), {**base, "vars.CI_PR_POOL_OWNED": value, "github.run_id": "7"}),
                                 "blacksmith-6vcpu-macos-26")
        # A verdict, or no verdict for any other reason, is still only reported.
        for verdict in ("pass", "fail", "unavailable", ""):
            with self.subTest(verdict=verdict):
                context = {**base, "needs.fast-tier-mac-fleet.outputs.verdict": verdict}
                self.assertEqual(evaluate(job_env(tier)["CMUX_FAST_TIER_FLEET"], context), "report")
                self.assertEqual(evaluate(one_runs_on(tier), context), "cmux-linux")

    def test_the_report_exits_with_the_clients_result(self):
        report = self.jobs()["fast-tier"]["steps"][0]
        # scripts/ci/needs_verdict.py's rule: a failed fleet job is a red whatever its verdict output says, and one
        # that judged nothing (cancelled, abandoned, skipped, empty) is no verdict, exit 3, never a pass (cmux#39857).
        for verdict, result, code in (("pass", "success", 0), ("fail", "failure", 1), ("unavailable", "failure", 1),
                                      ("", "cancelled", 3), ("", "failure", 1), ("pass", "failure", 1),
                                      ("", "abandoned", 3), ("", "", 3), ("pass", "cancelled", 3)):
            with self.subTest(verdict=verdict, result=result), tempfile.TemporaryDirectory() as tmp:
                done = subprocess.run(["/bin/bash", "-e", "-c", report["run"]], capture_output=True, text=True,
                                      stdin=subprocess.DEVNULL, timeout=30,
                                      env=git_fixture_env.fixture_env({"VERDICT": verdict, "RESULT": result, "PATH": os.environ["PATH"],
                                           "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary")}))
                self.assertEqual(done.returncode, code, done.stdout + done.stderr)
                self.assertEqual("::error::no verdict: " in done.stdout, code == 3, done.stdout)


class ChecksBringNodeAndTimeoutToAMini(unittest.TestCase):
    """A mini has no node and no GNU timeout (macOS ships neither, and no Homebrew coreutils is there). On
    2026-11-13 every mini-placed checks job seen went red on both, `node: command not found` (exit 127) and
    `timeout: command not found`: cmux10s (jobs 132126781527, 132041381666), cmux11s (132093783125,
    132002973791), cmux13s (130627140300), cmuxs-mac-mini-6 (130624833630) and cmux14 (131984422217). The
    prepare step brings both wherever the job lands, and its preflight names a tool still missing."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "host-bin"  # a host's PATH: every system tool but timeout, gtimeout, node, python3
        self.bin.mkdir()
        for folder in ("/usr/bin", "/bin"):
            for tool in sorted(Path(folder).iterdir()) if Path(folder).is_dir() else ():
                if tool.name in {"timeout", "gtimeout", "node", "nodejs"} or tool.name.startswith("python"):
                    continue
                if not (self.bin / tool.name).exists() and os.access(tool, os.X_OK):
                    (self.bin / tool.name).symlink_to(tool)
        # The host's python3 makes a venv whose python runs this interpreter (PyYAML in), pip a no-op: no network.
        wrapper = f'#!/bin/sh\n[ "$1 $2" = "-m pip" ] && exit 0\nexec {shlex.quote(sys.executable)} "$@"\n'
        (self.bin / "python3").write_text(
            "#!/bin/sh\nif [ \"$1 $2\" = \"-m venv\" ]; then mkdir -p \"$3/bin\"\n"
            f"  for p in python python3; do printf '%s' {shlex.quote(wrapper)} > \"$3/bin/$p\"; chmod +x \"$3/bin/$p\"; done\n"
            f"  exit 0\nfi\nexec {shlex.quote(sys.executable)} \"$@\"\n")
        (self.bin / "python3").chmod(0o755)
        self.temp = self.tmp / "runner-temp"
        self.temp.mkdir()
        self.github_path = self.tmp / "github_path"
        self.github_path.write_text("")

    def prepare(self) -> subprocess.CompletedProcess[str]:
        run = next(s for s in steps() if s.get("name") == "Prepare check Python (PyYAML) and timeout")["run"]
        env = git_fixture_env.fixture_env({"PATH": str(self.bin), "HOME": str(self.tmp), "RUNNER_TEMP": str(self.temp),
               "RUNNER_NAME": "cmux10s-mac-mini-glaeda-3", "GITHUB_PATH": str(self.github_path),
               "GITHUB_WORKSPACE": str(ROOT), "RUNNER_TOOL_CACHE": str(self.tmp / "toolcache"),
               "ENSURE_NODE_DIST": (self.tmp / "no-dist").as_uri()})  # no download: node stays missing
        return subprocess.run(["bash", "-e", "-c", run], cwd=ROOT, env=env, capture_output=True, text=True,
                              timeout=120)

    def test_a_host_without_gnu_timeout_gets_one_that_ends_a_command_at_its_deadline(self):
        if not shutil.which("perl"):
            self.skipTest("needs perl, the watchdog behind scripts/ci/timeout.sh")
        node = self.bin / "node"
        node.write_text("#!/bin/sh\necho v24.22.1\n")
        node.chmod(0o755)
        result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        venv_bin = self.temp / "checks-venv" / "bin"
        self.assertIn(str(venv_bin), self.github_path.read_text().splitlines())
        # As tests/test_guard_hooks_from_base.py runs it: as `gtimeout`, under a PATH of a few symlinks.
        few = self.tmp / "few"
        few.mkdir()
        for tool in ("bash", "sleep"):
            (few / tool).symlink_to(shutil.which(tool, path=str(self.bin)))
        (few / "gtimeout").symlink_to(venv_bin / "timeout")
        few_env = git_fixture_env.fixture_env({"PATH": str(few)})
        # 124 is the deadline's own status: a `sleep 20` that ran out its time would exit 0.
        ended = subprocess.run(["gtimeout", "1", "sleep", "20"], env=few_env, capture_output=True,
                               text=True, timeout=30)
        self.assertEqual(ended.returncode, 124, ended.stderr)
        ran = subprocess.run(["gtimeout", "5", "bash", "-c", "exit 3"], env=few_env, timeout=30)
        self.assertEqual(ran.returncode, 3)

    def test_the_preflight_names_a_missing_node_and_stops_the_job_there(self):
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0, "a host without node passed the prepare step")
        self.assertIn("::error title=checks preflight::cmux10s-mac-mini-glaeda-3 lacks node", result.stdout)
        if shutil.which("perl"):
            self.assertNotIn("timeout (", result.stdout)

    def test_the_preflight_names_a_missing_timeout(self):
        for tool in ("perl",):
            (self.bin / tool).unlink(missing_ok=True)
        node = self.bin / "node"
        node.write_text("#!/bin/sh\necho v24.22.1\n")
        node.chmod(0o755)
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lacks timeout (no GNU timeout, gtimeout or perl)", result.stdout)


class FastTierCargoRoute(unittest.TestCase):
    """scripts/ci/fast_tier_cargo_route.py: a pull request runs fast-tier-cargo only when its change reaches it."""

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("fast_tier_cargo_route",
                                                      ROOT / "scripts/ci/fast_tier_cargo_route.py")
        cls.route = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.route)

    def reaches(self, *changed, labels=()):
        return self.route.reaches(list(changed), set(labels), ROOT)[0]

    def test_a_cargo_workspace_or_build_input_change_runs_it(self):
        for path in ("cmux-tui/crates/cmux-tui-core/src/lib.rs", "cmux-tui/Cargo.lock", "ghostty-next",
                     "scripts/cmux-next/fast-tier.json", ".github/workflows/cmux-next.yml",
                     ".github/actions/setup-cmux-tui-rust/action.yml", "scripts/perf-bench/budget.py",
                     "scripts/cmux-next/tests/test_perf_completeness.py", "scripts/cmux-next/perf-budgets.py",
                     "scripts/cmux-next/perf-budgets.json"):
            with self.subTest(path=path):
                self.assertTrue(self.reaches("docs/x.md", path))

    def test_the_fast_tier_shell_fixture_does_not_reach_the_perf_script(self):
        fixture = "scripts/cmux-next/tests/fast-tier.test.sh"
        self.assertFalse(self.reaches(fixture))
        self.assertTrue(self.reaches(fixture, "scripts/cmux-next/tests/test_perf_completeness.py"))

    def test_a_dependency_crate_or_tree_input_change_waits_for_the_base_run(self):
        # The feat-cmux-next push run and the merge car's cargo_affected.py test these after the merge.
        self.assertFalse(self.reaches("cmux-tui/crates/acpmux/src/lib.rs", "webviews/src/app.tsx",
                                      "cmux-tui/crates/acpmux-core/src/lib.rs", "schemas/x/vectors.json"))

    def test_every_registry_entry_runs_it(self):
        registry = json.loads((ROOT / "scripts/cmux-next/fast-tier.json").read_text(encoding="utf-8"))
        for entry in registry["entries"]:
            if entry["kind"] in ("cargo", "script"):
                with self.subTest(entry=entry["name"]):
                    if entry["kind"] == "cargo":
                        own = self.route.package_dir(ROOT, entry["path"], entry["package"])
                        self.assertIsNotNone(own, entry["package"])
                        path = own + "src/lib.rs"
                    else:
                        path = entry["path"]
                    self.assertTrue(self.reaches(path))

    def test_full_ci_on_a_tooling_only_change_routes_by_paths(self):
        # ci-min-per-pr-140: full-ci forces it unless every change is a CI or tooling file (scripts/ci/tooling_only.py).
        tooling = ("scripts/ci/test_reds.py", "tests/test_test_reds.py", ".github/workflows/nightly.yml", "docs/x.md")
        self.assertFalse(self.reaches(*tooling, labels=["full-ci"]))
        self.assertTrue(self.reaches(*tooling, ".github/workflows/cmux-next.yml", labels=["full-ci"]))
        self.assertTrue(self.reaches(*tooling, "scripts/cmux-next/fast-tier.py", labels=["full-ci"]))
        self.assertTrue(self.reaches(*tooling, "cmux-tui/crates/acpmux/src/lib.rs", labels=["full-ci"]))
        self.assertTrue(self.reaches(labels=["full-ci"]))

    def test_a_change_that_reaches_no_entry_skips_it(self):
        self.assertFalse(self.reaches("Packages/macOS/CmuxNext/Sources/CmuxNext/App.swift", "webviews/src/app.tsx",
                                      "docs/ci/x.md", ".github/workflows/ci-web.yml"))
        self.assertFalse(self.reaches())

    def test_full_ci_and_an_unreadable_registry_run_it(self):
        self.assertTrue(self.reaches("cmux-tui/crates/acpmux-core/src/lib.rs", labels=("full-ci",)))
        with tempfile.TemporaryDirectory() as empty:
            self.assertTrue(self.route.reaches(["docs/x.md"], set(), Path(empty))[0])
            self.assertTrue(self.route.reaches(["webviews/src/app.tsx"], {"full-ci"}, Path(empty))[0])

    def test_full_ci_direct_inputs_do_not_read_the_graph(self):
        from unittest.mock import patch

        with patch.object(self.route, "graph_inputs", return_value=[]) as graph_inputs:
            for path in ("cmux-tui/crates/cmux-tui-core/src/lib.rs", "cmux-tui/Cargo.lock", "ghostty-next"):
                with self.subTest(path=path):
                    self.assertTrue(self.reaches("webviews/src/app.tsx", path, labels=["full-ci"]))
            graph_inputs.assert_not_called()

    def test_full_ci_runs_it_for_what_the_entries_can_read(self):
        # ci-min-per-pr-14: full-ci follows the entries' crate graph (dependency crates, the files their sources
        # name, cmux-tui/spec/ and bindings/, unnamed tree inputs), not every change.
        for path in ("cmux-tui/crates/acpmux-core/src/lib.rs", "cmux-tui/spec/acpmux-protocol.json", "ghostty-next",
                     "webviews/src/agent-session/acpmux/rows/parity/parity.changes.jsonl",
                     "Resources/theme-files/moss.json"):
            with self.subTest(path=path):
                self.assertTrue(self.reaches("docs/x.md", path, labels=["full-ci"]))
        # Without the label a dependency crate still waits for the base run.
        self.assertFalse(self.reaches("cmux-tui/crates/acpmux-core/src/lib.rs"))

    def test_full_ci_skips_it_for_what_no_entry_reads(self):
        for path in ("webviews/src/app.tsx", "cmux-next-ios/App/CmuxMobileApp.swift",
                     "Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationViewController.swift"):
            with self.subTest(path=path):
                self.assertFalse(self.reaches(path, "docs/x.md", labels=["full-ci"]))

    def test_full_ci_runs_it_when_a_source_names_the_whole_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "scripts/cmux-next/fast-tier.json").write_text(json.dumps({"entries": [
                {"name": "a", "kind": "cargo", "path": "ws", "package": "a"}]}), encoding="utf-8")
            (root / "ws/crates/a/src").mkdir(parents=True)
            (root / "ws/Cargo.toml").write_text("[workspace]\nmembers = [\"crates/*\"]\n", encoding="utf-8")
            (root / "ws/crates/a/Cargo.toml").write_text('[package]\nname = "a"\n', encoding="utf-8")
            (root / "webviews").mkdir()
            (root / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree ws\n", encoding="utf-8")
            source = root / "ws/crates/a/src/lib.rs"
            source.write_text('const T: &str = "../../../../webviews";\n', encoding="utf-8")
            self.assertTrue(self.route.reaches(["webviews/x.ts"], {"full-ci"}, root)[0])
            self.assertFalse(self.route.reaches(["web/x.ts"], {"full-ci"}, root)[0])
            source.write_text('const T: &str = "../../../..";\n', encoding="utf-8")
            self.assertTrue(self.route.reaches(["web/x.ts"], {"full-ci"}, root)[0])


class SwiftPmFetchesStepAroundADeadProxy(unittest.TestCase):
    """Every `swift build` or `swift test` a Mac step runs goes through scripts/ci/github-egress-run.sh, so a dead
    github.com proxy tunnel on a mini goes direct instead of failing the package fetch (run 45866233902: daemon
    tests, "Failed to connect to 127.0.0.1 port 18434" on every package; #58915 covered only xcodebuild)."""

    def test_every_swiftpm_build_runs_through_the_egress_route(self):
        jobs = load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        direct = []
        for job_id, job in jobs.items():
            for step in job.get("steps") or []:
                for line in step_run(step).splitlines():
                    code = line.split("#", 1)[0]
                    if re.search(r"(^|[\s;&|(])swift (build|test)\b", code) and "github-egress-run.sh" not in code:
                        if "swiftpm_build_metrics.py" in code or re.match(r"\s*swift (build|test)\b", code):
                            direct.append(f"{job_id}: {code.strip()[:120]}")
        self.assertEqual([], direct)

    def test_the_route_probes_and_retries_once_direct(self):
        script = (ROOT / "scripts/ci/github-egress-run.sh").read_text()
        self.assertIn("github-egress-direct.sh", script)
        self.assertIn("github_egress_probe", script)
        self.assertIn('github_egress_retry_direct "$log"', script)


class NetemJobsAskForTheNetemCap(unittest.TestCase):
    """A job on our Linux labels whose steps need tc netem asks for `cmux-has-netem`: cmux-linux and
    cmux-fleet-linux-x64 also start on Freestyle fsr-* VMs, whose kernel has no sch_netem (note-206). The
    screen-share drop gate asked for bare cmux-linux and failed on every fsr-* start (runs 46199228282,
    46208978674: `tc qdisc replace ... netem` exit 2) while its pool runs passed. A step that applies netem
    only when the kernel has it (`if sudo tc qdisc ...`, `|| true`) does not need the cap."""

    NETEM_SCRIPTS = ("screen-share-netem.py",)

    def needs_netem(self, code: str) -> bool:
        if any(f"/{name}" in code or code.startswith(name) for name in self.NETEM_SCRIPTS):
            return True
        if re.search(r"\btc qdisc (add|replace|change)\b.*\bnetem\b", code):
            return not (re.match(r"\s*(if|elif|until|while)\b", code) or "|| true" in code or "|| :" in code)
        return False

    def test_every_netem_job_on_our_linux_labels_asks_for_the_cap(self):
        missing = []
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            try:
                jobs = (load_yaml(path.read_text(encoding="utf-8")) or {}).get("jobs") or {}
            except yaml.YAMLError:
                continue
            for job_id, job in jobs.items():
                if not isinstance(job, dict):
                    continue
                runs_on = str(job.get("runs-on") or "")
                if not re.search(r"cmux-(linux|fleet-linux-x64)\b", runs_on) or "cmux-has-netem" in runs_on:
                    continue
                for step in job.get("steps") or []:
                    lines = [line.split("#", 1)[0] for line in step_run(step).splitlines()]
                    if any(self.needs_netem(code) for code in lines if "summary" not in code):
                        missing.append(f"{path.name}#{job_id}")
                        break
        self.assertEqual([], missing)

    def test_the_rule_reads_strict_and_tolerant_netem(self):
        self.assertTrue(self.needs_netem('sudo -E python3 cmux-tui/crates/cmux-rd-host/scripts/screen-share-netem.py "$BIN" \\'))
        self.assertTrue(self.needs_netem("sudo tc qdisc replace dev eth0 root netem delay 50ms"))
        self.assertFalse(self.needs_netem('if sudo tc qdisc replace dev "$dev" root netem delay 150ms; then'))
        self.assertFalse(self.needs_netem("sudo tc qdisc add dev eth0 root netem loss 1% || true"))


_HEAVY_CLASS_PRIORITY = {
    "FastTierCargoRoute": 1,
    "ChecksBringNodeAndTimeoutToAMini": 2,
    "MacFastTierFollowsTheRoute": 3,
    "PushPreflightBehavior": 4,
    "ReleaseCompileOnCmuxNextSwiftPullRequests": 5,
    "GodfilePullRequestScope": 6,
    "ScriptTestsAreListed": 7,
    "AppFfiPinStepJudgesWithTheBaseCopy": 8,
    "FastTierStartsWarm": 9,
    "PullRequestCompileOnTheBuildFleet": 10,
    "PathRoutingStructure": 11,
    "JobsReuseAPassOnTheSameInputs": 12,
    "GodfileScopes": 13,
}
# Classes with expensive setUpClass fixtures stay grouped as one work item so setUpClass runs once.
_CLASS_LEVEL_CLASSES = frozenset(("GodfileScopes",))


def _available_cpus() -> int:
    if hasattr(os, "sched_getaffinity"):
        try:
            n = len(os.sched_getaffinity(0))
            if n > 0:
                return n
        except OSError:
            pass
    return os.cpu_count() or 1


def _run_checks_workflow_work_item(item: tuple[str, str | None]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    loader = unittest.defaultTestLoader
    if method_name is None:
        names = loader.getTestCaseNames(cls)
        suite = unittest.TestSuite([cls(n) for n in names])
    else:
        suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=0)
    result = runner.run(suite)
    failures = [(result.getDescription(test), err) for test, err in result.failures]
    errors = [(result.getDescription(test), err) for test, err in result.errors]
    return (
        result.testsRun,
        failures,
        errors,
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    workers = min(_available_cpus(), 8)
    # Warm cached YAML parse of the main workflow once before fork so workers inherit it copy-on-write.
    if WORKFLOW.is_file():
        try:
            _parsed_yaml(WORKFLOW.read_text(encoding="utf-8"))
        except Exception:
            pass

    mod = sys.modules[__name__]
    loader = unittest.defaultTestLoader
    items: list[tuple[int, str, str | None]] = []
    for name in dir(mod):
        obj = getattr(mod, name)
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            methods = loader.getTestCaseNames(obj)
            if not methods:
                continue
            prio = _HEAVY_CLASS_PRIORITY.get(obj.__name__, 50)
            if obj.__name__ in _CLASS_LEVEL_CLASSES:
                items.append((prio, obj.__name__, None))
            else:
                for method in methods:
                    items.append((prio, obj.__name__, method))

    items.sort(key=lambda t: (t[0], t[1], t[2] or ""))
    work = [(cls_name, method) for _, cls_name, method in items]

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_checks_workflow_work_item, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()

    elapsed = time.perf_counter() - t0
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
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
        len(sys.argv) == 1
        and os.environ.get("TEST_CHECKS_WORKFLOW_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
