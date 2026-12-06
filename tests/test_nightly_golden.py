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

class GoldenRefWriteTest(unittest.TestCase):
    """2026-12-06: a 504 from the refs/golden/compile write was dropped; the next tick read the old golden commit."""

    OLD, NEW = "1" * 40, "2" * 40

    def fake_gh(self, answers):
        """subprocess.run for `gh api`: answers maps a path prefix (and method) to a list of (code, stdout, stderr)."""
        seen = []

        def run(cmd, **_):
            args = cmd[2:]
            key = ("PATCH " if "PATCH" in args else "") + args[0]
            seen.append(key)
            for prefix, queue in answers.items():
                if key.startswith(prefix) and queue:
                    code, out, err = queue.pop(0) if len(queue) > 1 else queue[0]
                    return golden.subprocess.CompletedProcess(cmd, code, out, err)
            raise AssertionError(f"unexpected gh api {key}")
        return run, seen

    def ref(self, sha):
        return (0, '{"object": {"sha": "%s"}}' % sha, "")

    def test_a_504_on_the_write_is_retried_and_read_back(self):
        run, seen = self.fake_gh({
            "repos/o/r/git/ref/": [self.ref(self.OLD), self.ref(self.NEW)],
            "repos/o/r/compare/": [(0, '{"status": "ahead"}', "")],
            "PATCH repos/o/r/git/refs/": [(1, "", "gh: HTTP 504: Gateway Timeout"), (0, "{}", "")],
        })
        with mock.patch.object(golden.subprocess, "run", side_effect=run), mock.patch.object(golden.time, "sleep"):
            self.assertTrue(golden.move_golden("o/r", self.NEW))
        self.assertEqual(seen.count("PATCH repos/o/r/git/refs/golden/compile"), 2)

    def test_a_write_that_never_lands_fails_the_record_loudly(self):
        run, _ = self.fake_gh({
            "repos/o/r/git/ref/": [self.ref(self.OLD)],
            "repos/o/r/compare/": [(0, '{"status": "ahead"}', "")],
            "PATCH repos/o/r/git/refs/": [(1, "", "gh: HTTP 504: Gateway Timeout")],
            "repos/o/r/statuses/": [(0, "{}", "")],
        })
        with mock.patch.object(golden.subprocess, "run", side_effect=run), mock.patch.object(golden.time, "sleep"):
            self.assertEqual(golden.record("o/r", self.NEW, "success", "", "https://run"), 1)

    def test_a_504_that_wrote_the_ref_counts_as_moved(self):
        run, _ = self.fake_gh({
            "repos/o/r/git/ref/": [self.ref(self.OLD), self.ref(self.NEW)],
            "repos/o/r/compare/": [(0, '{"status": "ahead"}', "")],
            "PATCH repos/o/r/git/refs/": [(1, "", "gh: HTTP 504: Gateway Timeout")],
        })
        with mock.patch.object(golden.subprocess, "run", side_effect=run), mock.patch.object(golden.time, "sleep"):
            self.assertTrue(golden.move_golden("o/r", self.NEW))

    def test_an_unreadable_ref_is_not_taken_for_a_missing_one(self):
        run, seen = self.fake_gh({"repos/o/r/git/ref/": [(1, "", "gh: HTTP 502: Bad Gateway")]})
        with mock.patch.object(golden.subprocess, "run", side_effect=run), mock.patch.object(golden.time, "sleep"):
            self.assertFalse(golden.move_golden("o/r", self.NEW))
        self.assertNotIn("repos/o/r/git/refs", seen)


if __name__ == "__main__":
    unittest.main()
