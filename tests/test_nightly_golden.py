#!/usr/bin/env python3
"""scripts/ci/nightly_golden.py: the golden compile record and the fail-fast alert (Leo, 2026-12-04)."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("nightly_golden", ROOT / "scripts/ci/nightly_golden.py")
golden = importlib.util.module_from_spec(spec)
sys.modules["nightly_golden"] = golden
spec.loader.exec_module(golden)

SWIFT_ERROR = (
    "2026-12-04T03:33:30.1039050Z /Users/cmux/Library/Caches/cmux-nightly-next/one-job/host/src/Packages/macOS/"
    "CmuxNext/Sources/CmuxNextTerminal/TerminalComputerUsePreview.swift:352:13: error: expression is 'async' but "
    "is not marked with 'await'\n"
)
NOISE = (
    "2026-12-04T03:31:43.5Z echo \\\"error: WindowRulesWireTypesPlugin needs Python 3.10+\\\" >&2\n"
    "2026-12-04T03:31:47.4Z         ➜ Explicit dependency on target 'CmuxNextErrorJournal' in project 'CmuxNext'\n"
    "error: Build input file cannot be found\n"
)


class ErrorLineTest(unittest.TestCase):
    def test_swift_error_loses_the_runner_prefix_and_timestamp(self):
        self.assertEqual(
            golden.error_line(NOISE + SWIFT_ERROR),
            "Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalComputerUsePreview.swift:352:13: error: "
            "expression is 'async' but is not marked with 'await'",
        )

    def test_noise_alone_is_not_a_compile_error(self):
        self.assertEqual(golden.error_line(NOISE), "")
        self.assertFalse(golden.has_compile_error("Build failed: the cache was corrupt\n"))

    def test_rustc_error_with_a_code(self):
        self.assertEqual(golden.error_line("error[E0425]: cannot find value `x`\n"), "error[E0425]: cannot find value `x`")


class RecordTest(unittest.TestCase):
    def run_record(self, result, log):
        calls = []
        with mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: calls.append(a) or True), \
                mock.patch.object(golden, "move_golden") as move, \
                mock.patch.object(golden, "alert", return_value=0) as alert:
            golden.record("o/r", "a" * 40, result, log, "https://run")
        return calls, move, alert

    def test_success_sets_the_status_and_moves_the_ref(self):
        calls, move, alert = self.run_record("success", "")
        self.assertIn("state=success", calls[0])
        move.assert_called_once()
        alert.assert_not_called()

    def test_compile_error_is_red_and_alerts(self):
        calls, move, alert = self.run_record("failure", SWIFT_ERROR)
        self.assertIn("state=failure", calls[0])
        move.assert_not_called()
        alert.assert_called_once()

    def test_failure_without_a_compiler_error_is_not_red(self):
        calls, move, alert = self.run_record("failure", NOISE)
        self.assertIn("state=pending", calls[0])
        alert.assert_not_called()

    def test_a_lost_status_write_fails_the_step(self):
        # 12-06: aeeaaea978's green verdict hit the rate limit and the step exited 0; the promote never saw it.
        with mock.patch.object(golden, "gh_call", return_value=False), \
                mock.patch.object(golden, "move_golden"), mock.patch.object(golden, "alert", return_value=0):
            self.assertEqual(golden.record("o/r", "a" * 40, "success", "", "https://run"), 1)
            self.assertEqual(golden.record("o/r", "a" * 40, "failure", NOISE, "https://run"), 1)


class GhCallTest(unittest.TestCase):
    def proc(self, rc, err=""):
        return mock.Mock(returncode=rc, stdout="", stderr=err)

    def test_a_rate_limited_write_waits_and_tries_again(self):
        runs = [self.proc(1, "gh: API rate limit exceeded for installation ID 1. (HTTP 403)"), self.proc(0)]
        with mock.patch.object(golden.subprocess, "run", side_effect=runs), \
                mock.patch.object(golden, "rate_reset_in", return_value=7), \
                mock.patch.object(golden.time, "sleep") as nap:
            self.assertTrue(golden.gh_call("repos/o/r/statuses/x", wait_s=60))
        nap.assert_called_once_with(7)

    def test_another_failure_is_not_retried(self):
        with mock.patch.object(golden.subprocess, "run", return_value=self.proc(1, "HTTP 422 Validation Failed")) as run, \
                mock.patch.object(golden.time, "sleep") as nap:
            self.assertFalse(golden.gh_call("repos/o/r/statuses/x", wait_s=60))
        self.assertEqual(run.call_count, 1)
        nap.assert_not_called()

    def test_the_wait_is_bounded(self):
        with mock.patch.object(golden.subprocess, "run", return_value=self.proc(1, "API rate limit exceeded")), \
                mock.patch.object(golden, "rate_reset_in", return_value=3600), \
                mock.patch.object(golden.time, "sleep"):
            self.assertFalse(golden.gh_call("repos/o/r/statuses/x", wait_s=0))


class AlertTest(unittest.TestCase):
    def test_alert_names_the_error_and_the_likeliest_pr(self):
        commits = [
            {"sha": "1" * 40, "commit": {"message": "older change (#100)"}},
            {"sha": "2" * 40, "commit": {"message": "Computer Use preview in a terminal (#74123)"}},
        ]
        posted = []
        with mock.patch.object(golden, "last_golden", return_value="9" * 40), \
                mock.patch.object(golden, "gh_json", side_effect=[{"commits": commits}, {"total_count": 0}]), \
                mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: posted.append(a) or True):
            golden.alert("o/r", "2" * 40, SWIFT_ERROR, "golden compile", "https://run")
        body = next(a for a in posted if "issues" in a[0])
        text = " ".join(body)
        self.assertIn("#74123", text)
        self.assertLess(text.index("#74123"), text.index("#100"))
        self.assertIn("TerminalComputerUsePreview.swift:352:13", text)
        self.assertIn("labels[]=nightly-fail-fast", text)


class WatchPrimaryTest(unittest.TestCase):
    def jobs(self, conclusion):
        return {"jobs": [{"id": 7, "name": "nightly-next-one", "status": "in_progress",
                          "steps": [{"name": "Build nightly app (Release)", "conclusion": conclusion}]}]}

    def test_primary_compile_failure_ends_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs("failure"), [{"title": golden.ANNOTATION_TITLE}]]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 0)

    def test_primary_failure_without_the_annotation_leaves_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs("failure"), []]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 1)

    def test_primary_still_building_leaves_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs(None)]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 1)


class CarryTest(unittest.TestCase):
    def reason(self, compare, base="b" * 40):
        with mock.patch.object(golden, "last_golden", return_value=base), \
                mock.patch.object(golden, "gh_json", return_value=compare):
            return golden.carry_reason("o/r", "a" * 40)

    @staticmethod
    def cmp(*paths, status="ahead"):
        return {"status": status, "files": [{"filename": p} for p in paths]}

    def test_only_inert_paths_carry(self):
        base, why = self.reason(self.cmp("docs/x.md", "workers/a.ts", "cmux-next-ios/App/A.swift", "README.md",
                                         ".github/workflows/ci.yml", "tests/test_a.py"))
        self.assertEqual((base, why), ("b" * 40, ""))

    def test_a_compile_input_compiles(self):
        for path in ("Sources/A.swift", "Packages/macOS/Package.swift", "webviews/src/a.ts", "cmux-tui/src/a.rs",
                     "scripts/cmux-next/bundle-cmux-tui.sh", "cmux.xcodeproj/project.pbxproj",
                     ".github/workflows/nightly-golden-compile.yml", "App/a.swift",
                     "Resources/x.json", "schemas/settings/a.json"):
            base, why = self.reason(self.cmp("docs/x.md", path))
            self.assertEqual(base, "", path)
            self.assertIn(path, why)

    def test_a_rename_from_an_input_compiles(self):
        base, _ = self.reason({"status": "ahead", "files": [{"filename": "docs/a.swift", "previous_filename": "App/a.swift"}]})
        self.assertEqual(base, "")

    def test_not_ahead_or_unlisted_compiles(self):
        self.assertEqual(self.reason(self.cmp("docs/x.md", status="diverged"))[0], "")
        self.assertEqual(self.reason(self.cmp())[0], "")
        self.assertEqual(self.reason(self.cmp(*[f"docs/{i}.md" for i in range(300)]))[0], "")
        self.assertEqual(self.reason(self.cmp("docs/x.md"), base="")[0], "")

    def test_carry_posts_green_and_moves_the_ref(self):
        calls = []
        with mock.patch.object(golden, "carry_reason", return_value=("b" * 40, "")), \
                mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: calls.append(a) or True), \
                mock.patch.object(golden, "move_golden") as move:
            golden.carry("o/r", "a" * 40, "https://run")
        self.assertIn("state=success", calls[0])
        move.assert_called_once_with("o/r", "a" * 40)

    def test_no_carry_posts_nothing(self):
        with mock.patch.object(golden, "carry_reason", return_value=("", "App/a.swift is a compile input")), \
                mock.patch.object(golden, "gh_call") as call, mock.patch.object(golden, "move_golden") as move:
            golden.carry("o/r", "a" * 40, "")
        call.assert_not_called()
        move.assert_not_called()

    def test_the_compile_job_skips_only_a_carried_verdict(self):
        workflow = (ROOT / ".github/workflows/nightly-golden-compile.yml").read_text()
        self.assertIn("needs.carry.outputs.carried != 'true'", workflow)
        self.assertIn("nightly_golden.py carry", workflow)


class WorkflowWiringTest(unittest.TestCase):
    def test_promote_reads_the_golden_status_the_workflow_records(self):
        request = (ROOT / "scripts/cmux-next/request-nightly-next.sh").read_text()
        self.assertIn(f'"{golden.STATUS_CONTEXT}"', request)
        self.assertIn("golden_compiled", request)
        workflow = (ROOT / ".github/workflows/nightly-golden-compile.yml").read_text()
        self.assertIn("branches: [feat-cmux-next]", workflow)
        self.assertIn("statuses: write", workflow)

    def test_the_green_golden_commit_asks_for_its_own_tree(self):
        # 2026-12-06: the tree build and this compile each kept one run and one pending, so they settled on
        # different commits and the tick, which needs both on one commit, promoted nothing for 8 h.
        import yaml  # noqa: PLC0415

        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly-golden-compile.yml").read_text())
        job = workflow["jobs"]["compile"]
        self.assertEqual(job["permissions"].get("actions"), "write")
        names = [step.get("name", "") for step in job["steps"]]
        asks = [i for i, step in enumerate(job["steps"]) if "cmux-tui-tree-request.yml" in step.get("run", "")]
        self.assertEqual(len(asks), 1, names)
        self.assertGreater(asks[0], names.index("Release compile (the nightly's Xcode, defines and settings)"))
        step = job["steps"][asks[0]]
        self.assertIn('-f commit="$BUILD_SHA"', step["run"])
        self.assertIn("--ref feat-cmux-next", step["run"])
        self.assertIn("steps.compile.outcome == 'success'", step["if"])
        self.assertIn("refs/heads/feat-cmux-next", step["if"])  # never from a PR branch's proof dispatch
        self.assertTrue(step.get("continue-on-error"))  # a refused request never reds the compile
        request = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-tree-request.yml").read_text())
        # One group per commit that never cancels the running request: a later ask waits behind it.
        self.assertIn("inputs.commit", request["concurrency"]["group"])
        self.assertIs(request["concurrency"]["cancel-in-progress"], False)

if __name__ == "__main__":
    unittest.main()
