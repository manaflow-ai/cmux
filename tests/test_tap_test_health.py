"""Measured base flakes may waive their exact quarantined diagnostic, never an unreadable or new failure."""
import copy
import importlib.util
import json
import os
import tempfile
import subprocess
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch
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


def module(name, path):
    return _script_module.load(ROOT / path, name)


sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
import test_reds as reds  # by name: one module object per file (tests/test_script_module_loads.py)
import webviews_test_results as web_results  # noqa: E402
import test_base_red_excuse as base  # noqa: E402
excuse = base.excuse
NOW = datetime.now(timezone.utc)
ISSUE = "https://github.com/manaflow-ai/cmux/issues/123"
SUMMARY = "✔ Test run with 40 tests in 3 suites passed after 1.0 seconds."
FAIL = "✘ Test sometimes() recorded an issue at A.swift:1:2: Expectation failed: ready == true"
HEAD = FAIL + "\n" + SUMMARY
JOB = "cmux-next swift test"
WORKFLOW = "cmux-next"


def state(log=HEAD, job=JOB, workflow=WORKFLOW):
    failed = next(row for row in reds.observations(log) if row["outcome"] == "fail")
    return {"schema": "tap-tests/v1", "generated_at": NOW.isoformat(), "tests": [
        {"workflow": workflow, "job": job, "test": failed["test"], "observations": 10,
         "last_observed_at": NOW.isoformat(),
         "passes": 6, "failures": 4, "flips": 4, "flip_rate": 4 / 9,
         "failure_signatures": [failed["signature"]],
         "quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                        "signatures": [failed["signature"]]}}]}


class PositiveObservations(unittest.TestCase):
    def test_records_explicit_results_across_readers_never_skips_or_absences(self):
        text = "\n".join([HEAD, "✔ Test works() passed after 0.01 seconds.",
                          "Test Case '-[Suite testExample]' passed (0.01 seconds).",
                          "test crate::works ... ok", "test crate::ignored ... ignored",
                          "test_works (test_module.Suite.test_works) ... ok", "Ran 1 test in 0.1s",
                          "test_file.py::test_works PASSED [100%]", "test_file.py::test_skip SKIPPED [100%]"])
        got = {row["test"]: row for row in reds.observations(text)}
        self.assertEqual(set(got), {"sometimes()", "works()", "Suite testExample", "crate::works",
                                   "test_works (test_module.Suite.test_works)", "test_file.py::test_works"})
        self.assertEqual(got["sometimes()"], {"test": "sometimes()", "outcome": "fail", "signature": FAIL})
        self.assertTrue(all(row["outcome"] == "pass" for name, row in got.items() if name != "sometimes()"))

    def test_whole_bun_runs_and_retries_use_classifier_names_and_diagnostics(self):
        log = "\n".join(["bun test v1.3.0", "test/a.test.ts:", "error: Expected ready",
                         "(fail) first [1.2ms]", "(pass) other [0.2ms]", "1 pass", "1 fail",
                         "--- retry, alone ---", "bun test v1.3.0", "test/a.test.ts:",
                         "(pass) first [0.2ms]", "(pass) other [0.1ms]", "2 pass", "0 fail"])
        got = reds.observations(log)
        self.assertEqual(got, [{"test": "test/a.test.ts > first", "outcome": "pass", "signature": ""},
                               {"test": "test/a.test.ts > other", "outcome": "pass", "signature": ""}])

    def test_crash_truncation_runner_loss_and_echoed_scripts_supply_no_samples(self):
        for tail in ["error: exited with unexpected signal code 6", "##[error]The operation was canceled",
                     "The runner has received a shutdown signal", "◇ Test unfinished() started."]:
            with self.subTest(tail=tail):
                self.assertEqual(reds.observations(HEAD + "\n" + tail), [])
        self.assertEqual(reds.observations("\n".join(["##[group]Run echo results", FAIL,
                          "✔ Test works() passed after 1s.", "shell: /bin/bash -e {0}", "##[endgroup]"])), [])


class WebPositiveExport(unittest.TestCase):
    def test_real_runner_exports_green_names_by_default_with_a_kill_switch(self):
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            (repo / "webviews/test").mkdir(parents=True)
            (repo / "webviews/test/a.test.ts").write_text("// fixture\n")
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            tools = repo / "bin"
            tools.mkdir()
            bun = tools / "bun"
            bun.write_text("#!/bin/sh\nprintf '%s\\n' 'bun test v1.3.0' 'test/a.test.ts:' '(pass) first [1ms]' '1 pass' '0 fail' 'Ran 1 test across 1 file.'\n")
            bun.chmod(0o755)
            env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                       CMUX_WEB_TEST_JOBS="1", CMUX_WEB_TEST_RETRIES="0", GITHUB_ACTIONS="true")
            env.pop("CMUX_BROWSER_TESTS", None)
            env.pop("TAP_CI_ENABLED", None)
            for enabled, expected in [("0", 0), ("1", 1)]:
                if enabled == "0":
                    env["TAP_CI_ENABLED"] = "0"
                else:
                    env.pop("TAP_CI_ENABLED", None)
                done = subprocess.run(["bash", str(ROOT / "scripts/ci/run-webviews-tests.sh")],
                                       cwd=repo / "webviews", env=env, capture_output=True, text=True, timeout=30)
                self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
                self.assertEqual(len(reds.observations(done.stdout)), expected)

    def export(self, text, outcome="PASS"):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "test.log"
            path.write_text(text)
            summary = Path(folder) / "summary"
            summary.write_text(f"{outcome} test/a.test.ts {path}\n")
            done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"),
                                   "--tap-markers", str(summary)], capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            return done.stdout

    def test_green_names_are_emitted_and_round_trip_without_raw_green_output(self):
        raw = "bun test v1.3.0\ntest/a.test.ts:\nsecret diagnostic noise\n(pass) first [1ms]\n1 pass\n0 fail\nRan 1 test across 1 file."
        exported = self.export(raw)
        self.assertNotIn("secret diagnostic noise", exported)
        self.assertEqual(reds.observations(exported), [{"test": "test/a.test.ts > first", "outcome": "pass", "signature": ""}])

    def test_final_retry_only_has_canonical_failure_signatures(self):
        first = "bun test v1.3.0\ntest/a.test.ts:\nerror: old\n(fail) old [1ms]\n0 pass\n1 fail\nRan 1 test across 1 file."
        final = "bun test v1.3.0\ntest/a.test.ts:\nerror: new\n(fail) new [1ms]\n(pass) worked [1ms]\n1 pass\n1 fail\nRan 2 tests across 1 file."
        exported = self.export(first + "\n--- retry, alone ---\n" + final, "FAIL")
        self.assertEqual(reds.observations(exported), reds.observations(final))
        self.assertEqual(len(reds.observations(exported)), 2)

    def test_skips_crashes_timeout_partial_and_oversized_diagnostics(self):
        whole = "bun test v1.3.0\ntest/a.test.ts:\n(pass) worked [1ms]\n1 pass\n0 fail\nRan 1 test across 1 file."
        for raw, outcome in [(whole, "TIMEOUT"), (whole + "\npanic(main thread): crash", "FAIL"),
                             (whole + "\n##[error]Process completed with exit code 134.", "FAIL"),
                             (whole + "\nThe runner has received a shutdown signal", "FAIL"),
                             (whole + "\nbun test v1.3.0\n(pass) partial", "PASS"),
                             ("X" * (web_results.MAX_LINE_BYTES + 1) + "\n" + whole, "PASS")]:
            with self.subTest(outcome=outcome, length=len(raw)):
                self.assertEqual(reds.observations(self.export(raw, outcome)), [])

    def test_incomplete_export_and_conflicting_duplicate_ids_supply_no_evidence(self):
        row = {"schema": "tap-test/v1", "file": "test/a.test.ts", "test": "test/a.test.ts > first",
               "outcome": "pass", "signature": ""}
        header = "::group::TAP final named results\n"
        line = "tap-test/v1 " + json.dumps(row) + "\n"
        self.assertEqual(reds.observations(header + line), [])
        other = dict(row, outcome="fail", signature="different")
        self.assertEqual(reds.observations(header + line + "tap-test/v1 " + json.dumps(other) + "\n::endgroup::"), [])

    def test_structured_diagnostics_do_not_become_raw_crashes_or_extra_error_lines(self):
        row = {"schema": "tap-test/v1", "file": "test/a.test.ts", "test": "test/a.test.ts > first",
               "outcome": "fail", "signature": "error: expected EXC_BAD_ACCESS; ✘ Test ghost() failed"}
        marker = "tap-test/v1 " + json.dumps(row)
        self.assertEqual(reds.read(marker).crashes, [])
        self.assertEqual(reds.read(marker).failed, set())
        self.assertEqual(base.placed_signature(base.failed_job(1, 10, base.HEAD), marker)[2], set())


class QuarantineEvidence(unittest.TestCase):
    def test_same_harness_before_after_replay(self):
        self.assertTrue(reds.classify(HEAD, SUMMARY, JOB).own)
        result = reds.classify(HEAD, SUMMARY, JOB, flake_state=state(), workflow=WORKFLOW)
        self.assertFalse(result.own, result.reasons)
        self.assertIn(ISSUE, result.shared[0])

    def test_changed_failure_never_matches(self):
        result = reds.classify(HEAD.replace("ready == true", "saved == true"), SUMMARY, JOB,
                               flake_state=state(), workflow=WORKFLOW)
        self.assertTrue(result.own)

    def test_historical_signature_cannot_authorize_a_new_diagnostic(self):
        old = FAIL
        new = FAIL.replace("ready == true", "saved == true")
        snapshot = state()
        row = snapshot["tests"][0]
        row["failure_signatures"] = [old, new]
        row["quarantine"]["signatures"] = [old]
        self.assertTrue(reds.classify(new + "\n" + SUMMARY, SUMMARY, JOB,
                                      flake_state=snapshot, workflow=WORKFLOW).own)
        row["quarantine"]["signatures"] = [old, new]
        self.assertFalse(reds.classify(new + "\n" + SUMMARY, SUMMARY, JOB,
                                       flake_state=snapshot, workflow=WORKFLOW).own)

    def test_timing_flake_quarantine_under_the_rate_bar_waives_only_a_numbers_only_change(self):
        # The reconciler's timing-flake rows (hq#14483): streaming-text-frames failed 3 of 32 base commits with
        # 3 flips (0.097), each time by a different frame time.
        timed = "✘ Test frames() recorded an issue at A.swift:1:2: Expectation failed: (gap → {}) < 16.7"
        seen = [timed.format(value) for value in ("23.26", "24.77", "27.9")]
        snapshot = state(seen[0] + "\n" + SUMMARY)
        row = snapshot["tests"][0]
        row.update(observations=32, passes=29, failures=3, flips=3, flip_rate=3 / 31, failure_signatures=seen)
        row["quarantine"]["signatures"] = list(seen)
        for value in ("23.26", "31.4"):
            head = timed.format(value) + "\n" + SUMMARY
            with self.subTest(value=value):
                result = reds.classify(head, SUMMARY, JOB, flake_state=snapshot, workflow=WORKFLOW)
                self.assertFalse(result.own, result.reasons)
        # Other words are a new diagnostic, and a row the reconciler never quarantined stays a red of the PR.
        self.assertTrue(reds.classify(timed.format("31.4").replace("gap", "lag") + "\n" + SUMMARY, SUMMARY, JOB,
                                      flake_state=snapshot, workflow=WORKFLOW).own)
        row["quarantine"]["signatures"] = [seen[0]]
        self.assertTrue(reds.classify(timed.format("31.4") + "\n" + SUMMARY, SUMMARY, JOB,
                                      flake_state=snapshot, workflow=WORKFLOW).own)
        row.update(observations=40, passes=37, flips=2)
        self.assertTrue(reds.classify(seen[0] + "\n" + SUMMARY, SUMMARY, JOB,
                                      flake_state=snapshot, workflow=WORKFLOW).own)

    def test_insufficient_stale_expired_malformed_or_ambiguous_evidence_is_ignored(self):
        changes = [lambda s: s.update(generated_at=(NOW - timedelta(days=3)).isoformat()),
                   lambda s: s.update(generated_at=(NOW + timedelta(days=1)).isoformat()),
                   lambda s: s.update(schema="other"), lambda s: s.update(tests={}),
                   lambda s: s["tests"].append(copy.deepcopy(s["tests"][0]))]
        row_changes = [{"observations": 4, "passes": 2, "failures": 2}, {"flips": 1},
                       {"flips": 2, "observations": 40, "passes": 36}, {"observations": True},
                       {"passes": 0}, {"failures": 0}, {"failure_signatures": FAIL},
                       {"failures": 1, "passes": 9}, {"last_observed_at": None},
                       {"last_observed_at": (NOW - timedelta(days=3)).isoformat()},
                       {"failure_signatures": [""]}, {"quarantine": None},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat()}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                                        "signatures": []}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                                        "signatures": [""]}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                                        "signatures": [1]}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                                        "signatures": ["x"] * (reds.TAP_MAX_QUARANTINE_SIGNATURES + 1)}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(),
                                        "signatures": ["x" * (reds.TAP_MAX_SIGNATURE_BYTES + 1)]}},
                       {"workflow": "another"}, {"job": "another"},
                       {"quarantine": {"issue": ISSUE, "until": (NOW - timedelta(seconds=1)).isoformat()}},
                       {"quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=8)).isoformat()}},
                       {"quarantine": {"issue": "https://example.com/123", "until": NOW.isoformat()}}]
        changes += [lambda s, change=change: s["tests"][0].update(change) for change in row_changes]
        for change in changes:
            snapshot = state()
            change(snapshot)
            with self.subTest(snapshot=snapshot):
                self.assertTrue(reds.classify(HEAD, SUMMARY, JOB, flake_state=snapshot, workflow=WORKFLOW).own)

    def test_rerun_flake_quarantine_waives_a_young_test_with_its_signature_only(self):
        # hq#48506: a test that failed, then passed on a rerun of the same commit, on 2+ commits in 7 days is
        # quarantined by the producer before it has TAP_MIN_OBSERVATIONS base samples.
        snapshot = state()
        row = snapshot["tests"][0]
        row.update(observations=1, passes=1, failures=0, flips=0, flip_rate=0, rerun_flips=2)
        result = reds.classify(HEAD, SUMMARY, JOB, flake_state=snapshot, workflow=WORKFLOW)
        self.assertFalse(result.own, result.reasons)
        self.assertIn("rerun flake on 2 commits", result.shared[0])
        self.assertIn(ISSUE, result.shared[0])
        self.assertTrue(reds.classify(HEAD.replace("ready == true", "saved == true"), SUMMARY, JOB,
                                      flake_state=snapshot, workflow=WORKFLOW).own)
        for change in [{"rerun_flips": 1}, {"rerun_flips": True}, {"rerun_flips": "2"},
                       {"rerun_flips": reds.TAP_MAX_RERUN_FLIPS + 1}, {"passes": 3}, {"quarantine": None},
                       {"failure_signatures": []},
                       {"last_observed_at": (NOW - timedelta(days=3)).isoformat()},
                       {"quarantine": {"issue": ISSUE, "until": (NOW - timedelta(seconds=1)).isoformat(),
                                       "signatures": row["quarantine"]["signatures"]}}]:
            changed = copy.deepcopy(snapshot)
            changed["tests"][0].update(change)
            with self.subTest(change=change):
                self.assertTrue(reds.classify(HEAD, SUMMARY, JOB, flake_state=changed, workflow=WORKFLOW).own)

    def test_crash_cut_short_or_missing_diagnostic_never_gets_quarantine(self):
        for head in [HEAD + "\nerror: exited with unexpected signal code 6",
                     HEAD + "\n##[error]The operation was canceled", "test crate::red ... FAILED"]:
            self.assertTrue(reds.classify(head, SUMMARY, JOB, flake_state=state(), workflow=WORKFLOW).own)

    def test_matrix_shards_share_history_only_within_the_same_workflow(self):
        snapshot = state(job="react-apps-check")
        self.assertTrue(reds.flaky_failures(HEAD, "web / react-apps-check (3)", WORKFLOW, snapshot))
        self.assertTrue(reds.flaky_failures(HEAD, "web / react-apps-check (3/6)", WORKFLOW, snapshot))
        self.assertFalse(reds.flaky_failures(HEAD, "react-apps-check (3)", "other", snapshot))

    def test_exact_base_evidence_still_works_without_usable_state(self):
        for snapshot in [None, {}, {"schema": "wrong"}]:
            self.assertFalse(reds.classify(HEAD, HEAD, JOB, flake_state=snapshot, workflow=WORKFLOW).own)

    def test_window_can_combine_a_quarantine_with_an_exact_base_failure(self):
        other = FAIL.replace("sometimes()", "other()")
        result = reds.classify_any(HEAD + "\n" + other,
                                   [("run 2", other + "\n" + SUMMARY), ("run 1", SUMMARY)], JOB,
                                   flake_state=state(), workflow=WORKFLOW)
        self.assertFalse(result.own, result.reasons)
        self.assertEqual(len(result.shared), 2)

    def test_loader_path_kill_switch_and_unavailable_public_mirror(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "state.json"
            path.write_text(json.dumps(state()))
            self.assertEqual(reds.load_flake_state(path)["schema"], "tap-tests/v1")
            path.write_text("[]")
            self.assertEqual(reds.load_flake_state(path), {})
        with patch.dict("os.environ", {"TAP_TESTS_STATE": "off"}), patch.object(reds, "urlopen") as fetch:
            self.assertEqual(reds.load_flake_state(fetch=True), {})
            fetch.assert_not_called()
        with patch.dict("os.environ", {}, clear=True), patch.object(reds, "urlopen", side_effect=OSError("offline")):
            self.assertEqual(reds.load_flake_state(fetch=True), {})


class RequiredWebVerdict(unittest.TestCase):
    def test_real_gate_waives_only_the_matching_signature_from_a_relocated_final_attempt(self):
        raw = "bun test v1.3.0\ntest/a.test.ts:\nerror: Expected ready\n(fail) first [1ms]\n0 pass\n1 fail\nRan 1 test across 1 file."
        snapshot = state(raw, job="react-apps-check", workflow="cmux-next web")
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            (directory / "summary").write_text("FAIL test/a.test.ts /old/runner/test_a.test.ts.log\n")
            (directory / "state.json").write_text(json.dumps(snapshot))
            (directory / "head.json").write_text(json.dumps({"test/a.test.ts > first": False}))
            (directory / "base.json").write_text(json.dumps({"test/a.test.ts": True}))
            for text, expected in [(raw, 0), (raw.replace("Expected ready", "new diagnostic"), 1),
                                   (raw + "\npanic(main thread): crash", 1),
                                   (raw + "\nbun test v1.3.0\n(fail) partial", 1)]:
                (directory / "test_a.test.ts.log").write_text(text)
                emitted = subprocess.run([sys.executable, str(ROOT / "scripts/ci/test_reds.py"), "tap-flaky",
                                          "--workflow", "cmux-next web", "--job", "react-apps-check",
                                          "--log-dir", str(directory), "--flake-state", str(directory / "state.json")],
                                         capture_output=True, text=True)
                self.assertEqual(emitted.returncode, 0, emitted.stderr)
                (directory / "flaky").write_text(emitted.stdout)
                checked = subprocess.run([sys.executable, str(ROOT / "scripts/ci/guards_new_reds.py"),
                                          "--label", "Webview test", "--flaky", str(directory / "flaky"),
                                          str(directory / "head.json"), str(directory / "base.json")],
                                         capture_output=True, text=True)
                with self.subTest(text=text):
                    self.assertEqual(checked.returncode, expected, checked.stdout + checked.stderr)


BUILD = "Build package and tests"


class BaseRedConsumer(unittest.TestCase):
    """The head job's log is framed like a real one (base.framed_steps and base.framed_log: "Set up job", a STEP_START
    line per step, "Complete job"): quarantined_only reads the failed step's lines by the log's step order
    (step_owners), never by a step's name or its whole-second times alone."""

    STEPS = [(BUILD, "success", 3, 9), (base.TEST_STEP, "failure", 10, 20)]

    def lines(self, test_lines, build_lines=(), extra=()):
        return [(BUILD, 3, "##[group]Run swift build --build-tests"), *((BUILD, 8, line) for line in build_lines),
                (base.TEST_STEP, 10, f"##[group]{base.TEST_STEP}"),
                *((base.TEST_STEP, 19, line) for line in test_lines),
                (base.TEST_STEP, 19.5, "##[error]Process completed with exit code 1."), *extra]

    def frame(self, github, lines, steps=None, columns=True):
        github.jobs[1]["steps"] = base.framed_steps(steps or self.STEPS)
        github.logs[1] = base.framed_log(lines, JOB, columns=columns)

    def fake(self, columns=True):
        github = base.FakeGitHub()
        self.frame(github, self.lines(HEAD.splitlines()), columns=columns)
        github.logs[2] = SUMMARY
        github.jobs[2]["conclusion"] = "success"
        original = github.json
        def read(route, **kwargs):
            result = original(route, **kwargs)
            if route.endswith("/actions/runs/10"):
                result["name"] = WORKFLOW
            return result
        github.json = read
        return github

    def test_quarantined_failure_can_bridge_a_green_base_run(self):
        audit = excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], self.fake(), flake_state=state())
        self.assertIn("quarantined base flakes", audit[0])
        self.assertIn(ISSUE, audit[0])

    def test_unrelated_failed_steps_and_error_lines_are_not_waived(self):
        for extra in ["step", "error"]:
            github = self.fake()
            if extra == "step":
                self.frame(github, self.lines(HEAD.splitlines(), extra=[
                    ("Compile", 21, "##[group]Run swift build"), ("Compile", 22, "error: missing symbol"),
                    ("Compile", 22, "##[error]Process completed with exit code 1.")]),
                    self.STEPS + [("Compile", "failure", 21, 23)])
            else:
                self.frame(github, self.lines(HEAD.splitlines() + ["##[error]unrelated compile error: missing symbol"]))
            with self.subTest(extra=extra), self.assertRaises(excuse.Refused):
                excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=state())

    def test_bun_diagnostic_is_covered_but_another_error_is_not(self):
        text = ["bun test v1.3.0", "test/a.test.ts:", "error: Expected ready", "(fail) first [1ms]", "0 pass", "1 fail"]
        snapshot = state("\n".join(text))
        github = self.fake()
        self.frame(github, self.lines(text))
        self.assertIn(ISSUE, excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github,
                                        flake_state=snapshot)[0])
        self.frame(github, self.lines(text + ["error: Failed to compile another package"]))
        with self.assertRaises(excuse.Refused):
            excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=snapshot)

    def test_every_failed_step_needs_its_own_named_quarantine_evidence(self):
        for other in ["second step", "passed step", "unframed"]:
            github = self.fake()
            if other == "second step":
                self.frame(github, self.lines(HEAD.splitlines(), extra=[
                    ("Other tests", 21, "##[group]Run swift test --filter Other"),
                    ("Other tests", 22, "##[error]Process completed with exit code 1.")]),
                    self.STEPS + [("Other tests", "failure", 21, 23)])
            elif other == "passed step":
                self.frame(github, self.lines([], build_lines=HEAD.splitlines()))
            else:
                github.logs[1] = HEAD
            with self.subTest(other=other), self.assertRaises(excuse.Refused):
                excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=state())

    def test_raw_actions_job_logs_place_lines_by_the_logs_step_order(self):
        # The job-log endpoint has stamps and no step column.
        self.assertIn(ISSUE, excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], self.fake(columns=False),
                                        flake_state=state())[0])
        tests = "Package tests"
        excused = {
            # The test step starts the second after the build step ends: its lines are its own.
            "next second": (self.lines(HEAD.splitlines()), [(BUILD, "success", 3, 9),
                                                            (base.TEST_STEP, "failure", 10, 20)]),
            # Two steps share a name; the failing one printed the quarantined failure.
            "duplicate name": ([(tests, 3, "##[group]Run swift test --filter Smoke"), (tests, 4, SUMMARY),
                                (tests, 10, "##[group]Run swift test"), *((tests, 19, line) for line in HEAD.splitlines()),
                                (tests, 19.5, "##[error]Process completed with exit code 1.")],
                               [(tests, "success", 3, 9), (tests, "failure", 10, 20)]),
            # The test step starts in the second the build step ends: each step has its one header, in order, so the
            # failing step's header there is its own (step_owners' exit_line_across_the_boundary case in
            # tests/test_base_red_excuse.py) and its lines name only the quarantined test.
            "boundary second": (self.lines(HEAD.splitlines()), [(BUILD, "success", 3, 10),
                                                                (base.TEST_STEP, "failure", 10, 20)]),
        }
        for change, (lines, steps) in excused.items():
            github = self.fake(columns=False)
            self.frame(github, lines, steps, columns=False)
            with self.subTest(change=change):
                self.assertIn(ISSUE, excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github,
                                                flake_state=state())[0])
        refused = {
            "other failed step": (self.lines(HEAD.splitlines(), extra=[
                ("Other tests", 21, "##[group]Run swift test --filter Other"),
                ("Other tests", 22, "##[error]Process completed with exit code 1.")]),
                self.STEPS + [("Other tests", "failure", 21, 23)]),
            "passed step": (self.lines([], build_lines=HEAD.splitlines()), self.STEPS),
            # The passing step printed the quarantined failure in the second the failing step starts.
            "passed step, boundary second": ([(BUILD, 3, "##[group]Run swift build --build-tests"),
                                              *((BUILD, 10.1, line) for line in HEAD.splitlines()),
                                              (base.TEST_STEP, 10.4, f"##[group]{base.TEST_STEP}"),
                                              (base.TEST_STEP, 19.5, "##[error]Process completed with exit code 1.")],
                                             [(BUILD, "success", 3, 10), (base.TEST_STEP, "failure", 10, 20)]),
            # Two steps share a name; the passing one printed it and the failing one names no test.
            "duplicate name, passing one": ([(tests, 3, "##[group]Run swift test --filter Smoke"),
                                             *((tests, 4, line) for line in HEAD.splitlines()),
                                             (tests, 10, "##[group]Run swift test"),
                                             (tests, 19.5, "##[error]Process completed with exit code 1.")],
                                            [(tests, "success", 3, 9), (tests, "failure", 10, 20)]),
            "missing time": (self.lines(HEAD.splitlines()), None),
        }
        for change, (lines, steps) in refused.items():
            github = self.fake(columns=False)
            self.frame(github, lines, steps, columns=False)
            if change == "missing time":
                del github.jobs[1]["steps"][2]["completed_at"]
            with self.subTest(change=change), self.assertRaises(excuse.Refused):
                excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=state())

    def test_red_base_window_combines_exact_and_quarantined_test_failures(self):
        github = self.fake()
        other = FAIL.replace("sometimes()", "other()")
        github.logs[1] += "\n" + other
        github.logs[2] = other + "\n" + SUMMARY
        github.jobs[2]["conclusion"] = "failure"
        audit = excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=state())
        self.assertIn(ISSUE, audit[0])



# Two real attempts of `rust workspaces / cmux-next-ios/rust` at one commit (cmux run 43865211609, head 518a78fa,
# 2026-11-16), trimmed to the run step's echo and its cargo test group: attempt 1 failed
# wireguard_bitrate_adapts_to_a_capped_link (its panic message is the ten measured bitrates, different every run);
# attempt 2 passed it and failed browser_video_rides_the_media_session_beside_wireguard. A Rust test seen both
# passing and failing at one commit is a flake the base-health reconciler can measure, and it can only quarantine
# one whose failure has a diagnostic: before cargo panic sites were signatures, it had none (hq#12066).
FIXTURES = ROOT / "tests/fixtures/test_reds"
RUST_FAIL = (FIXTURES / "rust-workspaces-media-fail-job-133292315169.log").read_text()
RUST_PASS = (FIXTURES / "rust-workspaces-media-pass-job-133344008558.log").read_text()
RUST_JOB, RUST_WORKFLOW = "cmux-next-ios/rust", "rust workspaces"
RUST_TEST = "wireguard_bitrate_adapts_to_a_capped_link"
RUST_SITE = "panicked at crates/cmux-mobile-link/tests/media.rs:307:5"
RUST_STEP = "cargo clippy --all-targets and cargo test"


def rust_state(signature=RUST_SITE):
    return {"schema": "tap-tests/v1", "generated_at": NOW.isoformat(), "tests": [
        {"workflow": RUST_WORKFLOW, "job": RUST_JOB, "test": RUST_TEST, "observations": 10,
         "last_observed_at": NOW.isoformat(), "passes": 6, "failures": 4, "flips": 4, "flip_rate": 4 / 9,
         "failure_signatures": [signature],
         "quarantine": {"issue": ISSUE, "until": (NOW + timedelta(days=1)).isoformat(), "signatures": [signature]}}]}


class RustWorkspaceFlakes(unittest.TestCase):
    def outcome(self, log, test=RUST_TEST):
        return next(row for row in reds.observations(log) if row["test"] == test)

    def test_one_commit_shows_the_test_passing_and_failing_with_its_panic_site(self):
        self.assertEqual(self.outcome(RUST_FAIL), {"test": RUST_TEST, "outcome": "fail", "signature": RUST_SITE})
        self.assertEqual(self.outcome(RUST_PASS), {"test": RUST_TEST, "outcome": "pass", "signature": ""})
        self.assertEqual(self.outcome(RUST_PASS, "browser_video_rides_the_media_session_beside_wireguard"),
                         {"test": "browser_video_rides_the_media_session_beside_wireguard", "outcome": "fail",
                          "signature": "panicked at crates/cmux-mobile-link-ffi/tests/browser.rs:43:9"})

    def test_the_site_not_the_run_time_message_or_thread_id_is_the_signature(self):
        other_run = RUST_FAIL.replace("1626101", "1700000").replace("(13073)", "(4242)")
        self.assertEqual(self.outcome(other_run)["signature"], RUST_SITE)
        older_rust = RUST_FAIL.replace(
            "thread 'wireguard_bitrate_adapts_to_a_capped_link' (13073) panicked at crates/cmux-mobile-link/tests/"
            "media.rs:307:5:",
            "thread 'wireguard_bitrate_adapts_to_a_capped_link' panicked at 'bitrates', "
            "crates/cmux-mobile-link/tests/media.rs:307:5")
        self.assertEqual(self.outcome(older_rust)["signature"], RUST_SITE)

    def test_a_quarantined_rust_flake_is_excused_by_name_and_site_only(self):
        known = reds.flaky_failures(RUST_FAIL, RUST_JOB, RUST_WORKFLOW, rust_state())
        self.assertEqual(list(known), [RUST_TEST])
        self.assertIn(ISSUE, known[RUST_TEST])
        self.assertFalse(reds.classify(RUST_FAIL, RUST_PASS, RUST_JOB, flake_state=rust_state(),
                                       workflow=RUST_WORKFLOW).own)
        # Another assertion of the same test, another workflow, or no quarantine: still the head's own red.
        moved = RUST_FAIL.replace("media.rs:307:5", "media.rs:280:5")
        self.assertTrue(reds.classify(moved, RUST_PASS, RUST_JOB, flake_state=rust_state(),
                                      workflow=RUST_WORKFLOW).own)
        self.assertFalse(reds.flaky_failures(RUST_FAIL, RUST_JOB, "cmux-next", rust_state()))
        self.assertTrue(reds.classify(RUST_FAIL, RUST_PASS, RUST_JOB).own)

    def test_base_red_excuse_bridges_a_green_base_run_for_a_quarantined_rust_flake(self):
        body = [line for line in reds.log_lines(RUST_FAIL) if line]
        start = next(n for n, line in enumerate(body) if line.startswith("##[group]") and "cargo test" in line)
        lines = [(RUST_STEP, 3, line) for line in body[:start]] + [(RUST_STEP, 19, line) for line in body[start:]]
        github = base.FakeGitHub()
        github.jobs[1]["name"] = RUST_JOB
        github.jobs[1]["steps"] = base.framed_steps([(RUST_STEP, "failure", 3, 20)])
        github.logs[1] = base.framed_log(lines, RUST_JOB)
        github.logs[2] = RUST_PASS
        github.jobs[2]["name"] = RUST_JOB
        github.jobs[2]["conclusion"] = "success"
        original = github.json

        def read(route, **kwargs):
            result = original(route, **kwargs)
            if route.endswith("/actions/runs/10"):
                result["name"] = RUST_WORKFLOW
            return result
        github.json = read
        audit = excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github, flake_state=rust_state())
        self.assertIn("quarantined base flakes", audit[0])
        self.assertIn(RUST_TEST, audit[0])
        with self.assertRaises(excuse.Refused):
            excuse.judge(base.REPO, "feat-cmux-next", base.HEAD, [10], github,
                         flake_state=rust_state("panicked at crates/cmux-mobile-link/tests/media.rs:1:1"))

if __name__ == "__main__":
    unittest.main()
