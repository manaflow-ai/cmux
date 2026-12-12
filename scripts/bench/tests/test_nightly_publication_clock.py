"""The publication clock requires a real write and read-back of the same build."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import Context
from benchlib.registry import load_all


HARNESS = BENCH_DIR.parent / "measure" / "nightly-publication-clock.py"
SOURCE = "a" * 40
WORKFLOW = "b" * 40
RUN_URL = "https://github.com/manaflow-ai/cmux/actions/runs/123"
FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
WRITE_PREFIX = "publish-nightly-next\tUpload nightly-next appcasts to R2\t"
READ_PREFIX = "publish-nightly-next\tRead the live nightly-next feed back\t"
SOURCE_LINE = f"2026-01-01T12:02:00.2300000Z   SOURCE_SHA: {SOURCE}"
WRITE_LINE = f"2026-01-01T12:02:01.2500020Z appcast-arm64.xml: build 12302 is live at {FEED}"
READ_LINE = (
    f"2026-01-01T12:02:12.7710000Z {FEED}: newest build 12302 (cmux-next) is live and downloadable; "
    "the default Nightly app is offered build 12302"
)


class NightlyPublicationClockTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.receipt = Path(scratch.name) / "status.json"
        self.log = Path(scratch.name) / "publisher.log"
        self.report = Path(scratch.name) / "report.json"
        self.status = {
            "ok": True,
            "data": {
                "id": 123,
                "run_attempt": 2,
                "head_branch": "nightly-next",
                "html_url": RUN_URL,
                "head_sha": WORKFLOW,
                "created_at": "2026-01-01T12:00:00Z",
            },
            "jobs": [{
                "id": 456,
                "run_attempt": 2,
                "name": "publish-nightly-next",
                "html_url": RUN_URL + "/job/456",
                "started_at": "2026-01-01T12:01:00Z",
                "completed_at": "2026-01-01T12:02:15Z",
                "conclusion": "failure",  # Later work can fail after the appcast went live.
            }],
        }

    def invoke(self, lines, *extra):
        self.receipt.write_text(json.dumps(self.status), encoding="utf-8")
        self.log.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return subprocess.run(
            [sys.executable, str(HARNESS), SOURCE, str(self.receipt), "456", str(self.log), *extra],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_supported_log_formats_and_bench_registration(self):
        for prefixes in (("", "", ""), (WRITE_PREFIX, WRITE_PREFIX, READ_PREFIX)):
            with self.subTest(prefixed=bool(prefixes[0])):
                result = self.invoke([prefix + line for prefix, line in zip(prefixes, (
                    SOURCE_LINE, WRITE_LINE, READ_LINE,
                ))])
                self.assertEqual(result.returncode, 0, result.stderr)
                report = json.loads(result.stdout)
                self.assertEqual(report["build"], "12302")
                self.assertEqual(report["source_sha"], SOURCE)
                self.assertEqual(report["workflow_sha"], WORKFLOW)
                self.assertEqual(report["published_at"], "2026-01-01T12:02:01.2500020Z")
                self.assertEqual(report["read_back_at"], "2026-01-01T12:02:12.7710000Z")
                self.assertEqual(report["workflow_to_feed_seconds"], 121.250002)
        self.report.write_text(result.stdout, encoding="utf-8")
        bench = load_all()["nightly-publication-clock"]
        ctx = Context(bench=bench, build={}, host_role="anywhere", args={})
        bench.ingest(ctx, self.report)
        self.assertEqual(ctx.build, {"channel": "nightly", "version": "12302", "sha": SOURCE})
        self.assertEqual(ctx.rows[0]["value"], 121.250002)

    def test_missing_wrong_or_reused_publication(self):
        for lines in [
            [SOURCE_LINE, WRITE_LINE],
            [SOURCE_LINE, READ_LINE, WRITE_LINE],
            [SOURCE_LINE, WRITE_LINE, READ_LINE.replace("12302", "12301")],
            [SOURCE_LINE, WRITE_LINE.replace("12302", "12301"), READ_LINE],
            [SOURCE_LINE.replace(SOURCE, WORKFLOW), WRITE_LINE, READ_LINE],
            [WRITE_LINE, READ_LINE],
            [SOURCE_LINE, "2026-01-01T12:02:01Z appcast-arm64.xml: this exact build and source "
                          "are already live; reusing the live feed", READ_LINE],
            [SOURCE_LINE, WRITE_LINE, READ_LINE.replace("12:02:12.", "12:02:16.")],
            [SOURCE_LINE, WRITE_LINE, WRITE_LINE, READ_LINE],
            [WRITE_PREFIX + SOURCE_LINE, WRITE_PREFIX + WRITE_LINE,
             READ_PREFIX.replace("publish-nightly-next", "different-job") + READ_LINE],
        ]:
            with self.subTest(lines=lines):
                result = self.invoke(lines)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(result.stdout)

    def test_job_must_belong_to_attempt(self):
        self.status["jobs"][0]["run_attempt"] = 1
        result = self.invoke([SOURCE_LINE, WRITE_LINE, READ_LINE])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not belong", result.stderr)

    def test_distinct_build_comparison(self):
        other_receipt = self.receipt.with_name("later.json")
        other_log = self.log.with_name("later.log")
        later = json.loads(json.dumps(self.status).replace("/123", "/124"))
        later["data"]["id"] = 124
        other_receipt.write_text(json.dumps(later), encoding="utf-8")
        other_log.write_text("\n".join(
            line.replace("12302", "12402").replace("12:02:01.", "12:02:11.")
            for line in (SOURCE_LINE, WRITE_LINE, READ_LINE)
        ), encoding="utf-8")
        result = self.invoke([SOURCE_LINE, WRITE_LINE, READ_LINE], "--compare",
                             SOURCE, str(other_receipt), "456", str(other_log))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["change_seconds"], 10.0)


if __name__ == "__main__":
    unittest.main()
