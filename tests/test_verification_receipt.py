import copy
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import importlib.util
import git_fixture_env  # noqa: F401  (disables git auto maintenance)

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verification_receipt", REPO / "scripts/verification_receipt.py")
a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(a)
ROOT = REPO / "tests/fixtures/verification_receipt"


class AdapterTests(unittest.TestCase):
    def test_failure_fixtures(self):
        for path in sorted((ROOT / "fixtures").glob("*.json")):
            with self.subTest(path=path.name):
                fixture = json.loads(path.read_text())
                result = a.assess(fixture["receipt"])
                self.assertFalse(result["assessment"]["exact_verification"])
                self.assertIn(fixture["expected_qualification"], result["assessment"]["qualifications"])
                if path.stem == "stale-review":
                    self.assertFalse(result["assessment"]["review_current"])
                if path.stem == "wrong-artifact":
                    self.assertFalse(result["assessment"]["launched_matches_produced"])

    def test_summary_counts_exclude_skipped(self):
        counts, ok = a.unittest_summary("Ran 4 tests in 0.01s\nOK (skipped=2)\n")
        self.assertTrue(ok)
        self.assertEqual(counts, {"runner_reported": 4, "executed": 2, "skipped": 2})

    def test_summary_with_windows_line_endings_is_parsed(self):
        # A child process on Windows writes CRLF; the counts must still be read.
        counts, ok = a.unittest_summary("Ran 4 tests in 0.01s\r\nOK (skipped=2)\r\n")
        self.assertTrue(ok)
        self.assertEqual(counts, {"runner_reported": 4, "executed": 2, "skipped": 2})

    def test_unknown_or_ambiguous_summary_is_not_pass(self):
        for output in ("OK", "Ran 2 tests in 0s\nOK\nRan 2 tests in 0s\nOK",
                       "Ran 1 test in 0s\nOK (skipped=2)"):
            counts, ok = a.unittest_summary(output)
            self.assertFalse(ok)
            self.assertIsNone(counts["executed"])

    def test_failed_tests_keep_count(self):
        counts, ok = a.unittest_summary("Ran 2 tests in 0.01s\nFAILED (failures=1)\n")
        self.assertEqual(counts["executed"], 2)
        self.assertFalse(ok)

    def test_local_real_execution_and_drift(self):
        # Deterministic temp Git fixture exercises the adapter across the actual subprocess.
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "tests").mkdir()
            (repo / "tracked").write_text("before")
            (repo / a.RECIPE).write_text(
                "import unittest\nfrom pathlib import Path\n"
                "class T(unittest.TestCase):\n"
                " def test_drift(self):\n  Path('tracked').write_text('after')\n"
                "unittest.main()\n")
            for argv in (["init", "-q"], ["add", "."],
                         ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                          "commit", "-qm", "fixture"]):
                subprocess.run(["git", "-C", tmp, *argv], check=True, capture_output=True)
            result = a.local(repo)
            self.assertEqual(a.check(result, "tests")["status"], "passed")
            self.assertEqual(result["tests"]["executed"], 1)
            self.assertEqual(result["source"]["before"]["commit"], result["source"]["after"]["commit"])
            self.assertIn("source_drift_observed", result["assessment"]["qualifications"])
            self.assertFalse(result["assessment"]["exact_verification"])
            self.assertIsNone(result["artifacts"]["produced"])

    def test_cli_defaults_to_its_repository_from_another_cwd(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "scripts").mkdir()
            (repo / "tests").mkdir()
            script = repo / "scripts/verification_receipt.py"
            script.write_text((REPO / "scripts/verification_receipt.py").read_text())
            (repo / a.RECIPE).write_text(
                "import unittest\nclass T(unittest.TestCase):\n"
                " def test_ok(self): self.assertTrue(True)\nunittest.main()\n")
            for argv in (["init", "-q"], ["add", "."],
                         ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                          "commit", "-qm", "fixture"]):
                subprocess.run(["git", "-C", tmp, *argv], check=True, capture_output=True)
            completed = subprocess.run(["python3", str(script), "local"], cwd=repo.parent,
                                       check=True, capture_output=True, text=True)
            result = json.loads(completed.stdout)
            self.assertEqual(result["tests"]["executed"], 1)
            self.assertEqual(a.check(result, "tests")["status"], "passed")
            self.assertIsNone(result["tests"]["discovered"])
            self.assertFalse(result["assessment"]["exact_verification"])

    def test_ci_real_receipt_preserves_failed_workflow_and_merge_source(self):
        data = json.loads((ROOT / "examples/ci-input.json").read_text())
        result = a.ci(data["run"], data["job"], data["log"])
        self.assertEqual(result, json.loads((ROOT / "examples/ci.json").read_text()))
        self.assertEqual(result["evidence"]["run_conclusion"], "failure")
        self.assertEqual(a.check(result, "tests")["status"], "passed")
        self.assertNotEqual(result["source"]["merge_sha"], result["source"]["head_sha"])
        self.assertIsNone(result["source"]["after"])
        self.assertIsNone(result["tests"]["discovered"])
        self.assertEqual(result["tests"]["executed"], 3)

    def ci_data(self):
        return json.loads((ROOT / "examples/ci-input.json").read_text())

    def test_assess_cli_rejects_zero_executed_tests(self):
        completed = subprocess.run(
            ["python3", str(REPO / "scripts/verification_receipt.py"), "assess",
             str(ROOT / "fixtures/zero-tests.json")], capture_output=True, text=True)
        self.assertEqual(completed.returncode, 1)
        self.assertEqual(a.check(json.loads(completed.stdout), "tests")["status"], "failed")

    def test_rejects_missing_or_unsupported_schema(self):
        for version in (None, "cmux-verification/v2", 1):
            value = a.envelope()
            if version is None:
                del value["schema_version"]
            else:
                value["schema_version"] = version
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, "schema"):
                a.assess(value)

    def test_observe_hashes_binary_diff_without_buffering_it_in_check_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            target = repo / "binary"
            target.write_bytes(b"\0" + bytes(range(256)) * 1024)
            for argv in (["init", "-q"], ["add", "."],
                         ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                          "commit", "-qm", "fixture"]):
                subprocess.run(["git", "-C", tmp, *argv], check=True, capture_output=True)
            target.write_bytes(b"\0" + bytes(reversed(range(256))) * 1024)
            command = ["git", "-C", tmp, "diff", "HEAD", "--binary"]
            expected = a.digest(subprocess.check_output(command))
            with patch.object(a.subprocess, "check_output", wraps=subprocess.check_output) as buffered:
                result = a.observe(repo)
            self.assertEqual(result["tracked_diff_sha256"], expected)
            self.assertFalse(result["clean"])
            self.assertNotIn(command, [call.args[0] for call in buffered.call_args_list])
            revisions = [call.args[0] for call in buffered.call_args_list if "rev-parse" in call.args[0]]
            self.assertEqual(len(revisions), 1)
            self.assertEqual(result["commit"], subprocess.check_output(
                ["git", "-C", tmp, "rev-parse", "HEAD"], text=True).strip())
            self.assertEqual(result["tree"], subprocess.check_output(
                ["git", "-C", tmp, "rev-parse", "HEAD^{tree}"], text=True).strip())

    def test_observe_rejects_partial_diff_from_failed_git_process(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            subprocess.run(["git", "-C", tmp, "-c", "user.name=fixture",
                            "-c", "user.email=fixture@example.invalid", "commit",
                            "--allow-empty", "-qm", "fixture"], check=True)
            original = subprocess.Popen

            def fail_diff(argv, *args, **kwargs):
                if "diff" in argv and "--binary" in argv:
                    argv = ["python3", "-c", "print('partial diff'); raise SystemExit(2)"]
                return original(argv, *args, **kwargs)

            with patch.object(a.subprocess, "Popen", side_effect=fail_diff):
                result = a.observe(repo)
            self.assertEqual(result, {"commit": None, "tree": None, "clean": None})

    def test_git_startup_failure_is_unknown_source(self):
        with patch.object(a.subprocess, "check_output", side_effect=FileNotFoundError("git")):
            self.assertEqual(a.observe(Path(".")), {"commit": None, "tree": None, "clean": None})

    def test_assessment_is_idempotent(self):
        for path in sorted((ROOT / "fixtures").glob("*.json")):
            with self.subTest(path=path.name):
                original = json.loads(path.read_text())["receipt"]
                once = copy.deepcopy(a.assess(original))
                self.assertEqual(a.assess(copy.deepcopy(once)), once)

    def test_ci_zero_tests_does_not_inherit_provider_green(self):
        data = self.ci_data()
        data["log"] = data["log"].replace("Ran 3 tests", "Ran 0 tests")
        result = a.ci(data["run"], data["job"], data["log"])
        self.assertEqual(a.check(result, "tests")["status"], "failed")
        self.assertEqual(result["evidence"]["step_conclusion"], "success")
        self.assertFalse(result["assessment"]["exact_verification"])

    def test_ci_missing_summary_and_wrong_job_fail_closed(self):
        data = self.ci_data()
        r = a.ci(data["run"], data["job"], "")
        self.assertEqual(a.check(r, "tests")["status"], "failed")
        data["job"]["run_id"] += 1
        with self.assertRaises(ValueError):
            a.ci(data["run"], data["job"], data["log"])

    def test_all_provider_terminal_states_remain_distinct(self):
        for conclusion, expected in (("failure", "failed"), ("skipped", "skipped"),
                                     ("neutral", "unsupported"), ("cancelled", "interrupted"),
                                     ("timed_out", "interrupted")):
            data = self.ci_data()
            data["job"]["steps"][0]["conclusion"] = conclusion
            r = a.ci(data["run"], data["job"], "")
            self.assertEqual(a.check(r, "tests")["status"], expected)

    def test_prep_or_parse_success_does_not_imply_typecheck(self):
        r = a.envelope()
        for phase in ("preparation", "parsing"):
            a.check(r, phase).update(status="passed", executed=True, evidence="fixture")
        a.check(r, "typechecking").update(status="failed", executed=True, evidence="fixture")
        r = a.assess(r)
        self.assertFalse(r["assessment"]["exact_verification"])
        self.assertEqual(a.check(r, "typechecking")["status"], "failed")
        self.assertEqual(a.check(r, "packaging")["status"], "skipped")

    def test_clean_equal_heads_still_not_exact(self):
        r = a.envelope()
        r["source"]["before"] = r["source"]["after"] = {"commit": "a" * 40, "clean": True}
        self.assertEqual(a.assess(r)["assessment"]["qualifications"], ["exact_snapshot_not_established"])

    def test_matching_artifact_and_review_are_separate_from_exact_source(self):
        r = json.loads((ROOT / "fixtures/wrong-artifact.json").read_text())["receipt"]
        r["artifacts"]["launched"] = copy.deepcopy(r["artifacts"]["produced"])
        r["review"] = {"status": "passed", "reviewed_head": "a" * 40,
                       "current_head": "a" * 40, "evidence": "fixture"}
        assessment = a.assess(r)["assessment"]
        self.assertTrue(assessment["launched_matches_produced"])
        self.assertTrue(assessment["review_current"])
        self.assertFalse(assessment["exact_verification"])

    def test_missing_python_returns_unsupported_without_execution(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "tests").mkdir()
            (repo / a.RECIPE).write_text("raise AssertionError('must not run')")
            with patch.object(a, "observe", return_value={"commit": None, "clean": None}), \
                 patch.object(a.subprocess, "check_output", side_effect=FileNotFoundError("python3")), \
                 patch.object(a.subprocess, "run", side_effect=FileNotFoundError("python3")):
                result = a.local(repo)
            self.assertEqual(a.check(result, "tests")["status"], "unsupported")
            self.assertFalse(a.check(result, "tests")["executed"])
            self.assertIsNone(result["environment"]["toolchain"])
            self.assertIsNone(result["tests"]["executed"])

    def test_python_version_failure_does_not_hide_test_execution(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "tests").mkdir()
            (repo / a.RECIPE).write_text("# fixture")
            completed = subprocess.CompletedProcess([], 0, "Ran 1 test in 0.01s\nOK\n", "")
            with patch.object(a, "observe", return_value={"commit": None, "clean": None}), \
                 patch.object(a.subprocess, "check_output", side_effect=subprocess.CalledProcessError(1, "python3")), \
                 patch.object(a.subprocess, "run", return_value=completed):
                result = a.local(repo)
            self.assertEqual(a.check(result, "tests")["status"], "passed")
            self.assertTrue(a.check(result, "tests")["executed"])
            self.assertIsNone(result["environment"]["toolchain"])

    def test_interrupted_local_stays_interrupted(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "tests").mkdir()
            (repo / a.RECIPE).write_text("unused")
            with patch.object(a, "observe", return_value={"commit": None, "clean": None}), \
                 patch.object(a.subprocess, "check_output", return_value="Python fixture"), \
                 patch.object(a.subprocess, "run", side_effect=subprocess.TimeoutExpired("fixture", 60)):
                result = a.local(repo)
            self.assertEqual(a.check(result, "tests")["status"], "interrupted")
            self.assertIsNone(result["evidence"]["exit_code"])


class PreflightComparisonTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.script = REPO / "scripts/compare-preflight-receipts.py"
        spec = importlib.util.spec_from_file_location("compare_preflight", cls.script)
        cls.comparator = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.comparator)

    def sample(self, wall=12., commit="a", status="passed"):
        before = {"commit": commit * 40, "tree": commit * 40, "clean": True,
                  "tracked_diff_sha256": "b" * 64, "status_sha256": "c" * 64}
        return {"schema_version": "cmux-verification/v1",
                "recipe": {"id": "cmux-fast-static-checks/v1", "revision": "d" * 64,
                           "argv": ["python3", "scripts/verify-local.py", "--only", "xcstrings"]},
                "source": {"before": before, "after": dict(before)},
                "environment": {"platform": "Linux", "architecture": "x86_64", "toolchain": None},
                "outcome": {"status": status, "scope": "selected preflight checks"},
                "assessment": {"qualifications": ["exact_snapshot_not_established"]},
                "evidence": {"kind": "local_static_preflight", "executions": [
                    {"id": "xcstrings", "phase": "static_analysis", "argv": ["python3", "scripts/lint-xcstrings.py"],
                     "status": status, "executed": True, "tests": None, "script_sha256": "e" * 64}],
                    "timings": {"stage_seconds": dict.fromkeys(self.comparator.STAGES, wall / 6),
                                "total_seconds": wall, "first_check_report_seconds": wall / 2,
                                "first_actionable_report_seconds": None if status == "passed" else wall / 2}}}

    def test_repeated_samples_use_wall_medians_and_ranges(self):
        result = self.comparator.compare([self.sample(18.), self.sample(12.), self.sample(6.)],
                                         [self.sample(6.), self.sample(12.)])
        total = result["metrics"]["total_seconds"]
        self.assertEqual(total["baseline_median_seconds"], 12.)
        self.assertEqual(total["candidate_median_seconds"], 9.)
        self.assertEqual(total["delta_seconds"], -3.)
        self.assertAlmostEqual(total["speedup"], 4 / 3)
        self.assertEqual(total["baseline_range_seconds"], [6., 18.])
        self.assertEqual(result["baseline_samples"], 3)
        self.assertIsNone(result["metrics"]["first_actionable_report_seconds"])
        self.assertEqual(result["comparison"], "matched_observations")

    def test_revision_change_needs_opt_in_and_cohorts_stay_homogeneous(self):
        a, b = self.sample(), self.sample(6., commit="f")
        with self.assertRaisesRegex(ValueError, "across-revisions"):
            self.comparator.compare([a], [b])
        result = self.comparator.compare([a], [b], across_revisions=True)
        self.assertEqual(result["comparison"], "caller_controlled_revision_change")
        with self.assertRaisesRegex(ValueError, "within a cohort"):
            self.comparator.compare([a, b], [b], across_revisions=True)

    def test_changed_jobs_toolchain_checks_and_outcomes_are_rejected(self):
        a = self.sample()
        for change in (lambda b: b["recipe"]["argv"].extend(["--jobs", "2"]),
                       lambda b: b["environment"].update(toolchain="Swift 6"),
                       lambda b: b["evidence"]["executions"][0].update(tests={"executed": 4}),
                       lambda b: b["outcome"].update(status="failed")):
            b = copy.deepcopy(a)
            change(b)
            with self.assertRaisesRegex(ValueError, "differs between cohorts"):
                self.comparator.compare([a], [b], across_revisions=True)

    def test_drift_and_missing_or_invalid_timing_are_rejected(self):
        a = self.sample()
        for change, message in ((lambda b: b["source"]["after"].update(clean=False), "source observations"),
                                (lambda b: b["evidence"].pop("timings"), "lacks local preflight timings"),
                                (lambda b: b["evidence"]["timings"].update(total_seconds=float("nan")), "finite"),
                                (lambda b: b["evidence"]["timings"]["stage_seconds"].update(checks=20), "partition"),
                                (lambda b: b["evidence"]["timings"].update(first_check_report_seconds=99), "exceeds")):
            b = copy.deepcopy(a)
            change(b)
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                self.comparator.compare([a], [b])

    def test_failure_feedback_and_zero_duration_have_distinct_values(self):
        result = self.comparator.compare([self.sample(12., status="failed")], [self.sample(0., status="failed")])
        self.assertEqual(result["outcome"], "failed")
        first = result["metrics"]["first_actionable_report_seconds"]
        self.assertEqual(first["candidate_median_seconds"], 0.)
        self.assertIsNone(first["speedup"])

    def test_cli_outputs_json_and_rejects_incompatible_receipts(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "a.json", Path(tmp) / "b.json"
            a.write_text(json.dumps(self.sample()))
            b.write_text(json.dumps(self.sample(6., commit="f")))
            cmd = ["python3", str(self.script), "--baseline", str(a), "--candidate", str(b)]
            failed = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(failed.returncode, 2, failed.stderr)
            self.assertIn("across-revisions", failed.stderr)
            passed = subprocess.run(cmd + ["--across-revisions"], capture_output=True, text=True)
            self.assertEqual(passed.returncode, 0, passed.stderr)
            self.assertEqual(json.loads(passed.stdout)["metrics"]["total_seconds"]["speedup"], 2.)


    def test_profile_ranks_accumulated_wall_time_and_separates_outcomes(self):
        passed = self.sample(12.)
        passed["evidence"]["timings"]["stage_seconds"] = dict(zip(
            self.comparator.STAGES, [1., 1., 1., 6., 2., 1.]))
        failed = self.sample(18., commit="f", status="failed")
        failed["recipe"]["argv"].extend(["--jobs", "2"])
        failed["evidence"]["timings"]["stage_seconds"] = dict(zip(
            self.comparator.STAGES, [1., 10., 1., 4., 1., 1.]))
        result = self.comparator.profile([passed, failed])
        self.assertEqual(result["authority"], "evidence_only")
        all_runs = result["all"]
        self.assertEqual(all_runs["samples"], 2)
        self.assertEqual(all_runs["accumulated_run_seconds"], 30.)
        self.assertEqual(all_runs["accounted_stage_seconds"], 30.)
        top = all_runs["stages"][0]
        self.assertEqual(top["stage"], "selection")
        self.assertEqual(top["accumulated_seconds"], 11.)
        self.assertEqual(top["median_seconds"], 5.5)
        self.assertEqual(top["share_of_accounted_wall_time"], 11. / 30.)
        self.assertEqual(top["illustrative_savings_if_halved_seconds"], 5.5)
        self.assertEqual(result["by_outcome"]["passed"]["stages"][0]["stage"], "checks")
        self.assertEqual(result["by_outcome"]["failed"]["stages"][0]["stage"], "selection")
        self.assertEqual(all_runs["feedback"]["first_actionable_report_seconds"],
                         {"observed_samples": 1, "median_seconds": 9.})
        self.assertEqual(result["by_outcome"]["passed"]["feedback"]["first_actionable_report_seconds"],
                         {"observed_samples": 0, "median_seconds": None})

    def test_profile_zero_time_and_rounding_have_honest_shares(self):
        result = self.comparator.profile([self.sample(0.)])["all"]
        self.assertEqual([row["stage"] for row in result["stages"]], list(self.comparator.STAGES))
        self.assertTrue(all(row["share_of_accounted_wall_time"] is None for row in result["stages"]))
        rounded = self.sample(0.000001)
        rounded["evidence"]["timings"]["stage_seconds"] = dict.fromkeys(self.comparator.STAGES, 0.)
        result = self.comparator.profile([rounded])["all"]
        self.assertEqual(result["accumulated_run_seconds"], 0.000001)
        self.assertEqual(result["accounted_stage_seconds"], 0.)
        self.assertTrue(all(row["share_of_accounted_wall_time"] is None for row in result["stages"]))

    def test_profile_rejects_invalid_receipts_without_silent_exclusion(self):
        with self.assertRaisesRegex(ValueError, "at least one"):
            self.comparator.profile([])
        good = self.sample()
        for change in (lambda r: r["evidence"].pop("timings"),
                       lambda r: r["source"]["after"].update(clean=False),
                       lambda r: r["outcome"].update(status="unknown")):
            bad = copy.deepcopy(good)
            change(bad)
            with self.assertRaisesRegex(ValueError, "profile receipt 2"):
                self.comparator.profile([good, bad])

    def test_profile_cli_and_duplicate_path_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "a.json", Path(tmp) / "b.json"
            a.write_text(json.dumps(self.sample()))
            b.write_text(json.dumps(self.sample(6., commit="f")))
            cmd = ["python3", str(self.script), "--profile", str(a), str(b)]
            passed = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(passed.returncode, 0, passed.stderr)
            self.assertEqual(json.loads(passed.stdout)["all"]["samples"], 2)
            for args, message in ((cmd + [str(a)], "duplicate profile receipt path"),
                                  (cmd + ["--across-revisions"], "cannot be combined"),
                                  (cmd + ["--candidate", str(b)], "cannot be combined"),
                                  (["python3", str(self.script), "--baseline", str(a)], "requires --candidate")):
                failed = subprocess.run(args, capture_output=True, text=True)
                self.assertEqual(failed.returncode, 2, failed.stderr)
                self.assertIn(message, failed.stderr)


if __name__ == "__main__":
    unittest.main()
