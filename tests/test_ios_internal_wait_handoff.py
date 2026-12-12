#!/usr/bin/env python3
"""scripts/ci/ios_internal_wait_handoff.py: the signer starts after the archive job and waits for the
archive job's hand-off artifact and the note's, reading only this run's artifact list, never the
REST job list (run 46284261962, 2026-11-29: 20 min of HTTP 403 after the hand-off). It fails fast on the
archive's failure marker and gives the What to Test note a bounded grace (runs 46232340084, 46233472511)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ios_internal_wait_handoff as w  # noqa: E402

N = w.names("7")
WORKFLOW = ROOT / ".github" / "workflows" / "ios-internal-nightly.yml"


class Clock:
    def __init__(self):
        self.t = 0.0
        self.sleeps: list[float] = []

    def __call__(self):
        return self.t

    def sleep(self, s):
        self.sleeps.append(s)
        self.t += s


def run(seq, deadline=600.0, grace=90.0, found=None):
    """wait() over a sequence of artifact lists (short keys: archive, archive_failed, notes, notes_failed);
    the last item repeats."""
    clock, logs, it, last = Clock(), [], iter(seq), [None]

    def listed():
        item = next(it, last[0])
        last[0] = item
        if isinstance(item, Exception):
            raise item
        return {N[k]: v for k, v in item.items()}

    code = w.wait(listed, N, deadline_s=deadline, clock=clock, sleep=clock.sleep, log=logs.append,
                  notes_grace_s=grace, found=found)
    return code, clock, logs


class WaitHandoff(unittest.TestCase):

    def test_returns_the_poll_after_the_archive_is_finalized(self):
        # Run 46284261962's shape: the note is up early, the archive is listed unfinalized, then finalized.
        code, clock, logs = run([{}] * 12 + [{"notes": 900, "archive": 0}, {"notes": 900, "archive": 250 << 20}])
        self.assertEqual(code, 0, logs)
        self.assertEqual(clock.t, 13 * w.POLL_S)

    def test_an_unfinalized_archive_is_not_ready(self):
        code, _, logs = run([{"archive": 0}], deadline=60)
        self.assertEqual(code, 1)
        self.assertIn("no archive hand-off", logs[-1])

    def test_the_archive_failure_marker_stops_the_wait(self):
        code, clock, logs = run([{}, {"archive_failed": 7}])
        self.assertEqual(code, 1)
        self.assertEqual(clock.t, w.POLL_S)
        self.assertIn("::error::the archive job failed", logs[-1])

    def test_the_note_gets_a_grace_then_the_signer_goes_on(self):
        code, clock, logs = run([{"archive": 5}], grace=90)
        self.assertEqual(code, 0)
        self.assertEqual(clock.t, 90)
        self.assertIn("first line only", logs[-1])

    def test_the_notes_failure_marker_ends_the_grace(self):
        code, clock, logs = run([{"archive": 5}, {"archive": 5, "notes_failed": 7}])
        self.assertEqual(code, 0)
        self.assertEqual(clock.t, w.POLL_S)
        self.assertIn("notes job failed", logs[-1])

    def test_a_failed_list_read_is_retried(self):
        code, _, logs = run([OSError("reset"), ValueError("bad json"), {"archive": 5, "notes": 3}])
        self.assertEqual(code, 0, logs)

    def test_a_broken_artifact_service_is_bounded(self):
        code, clock, logs = run([OSError("reset")], deadline=10_000)
        self.assertEqual(code, 1)
        self.assertEqual(clock.t, (w.MAX_ERRORS - 1) * w.POLL_S)
        self.assertIn("giving up", logs[-1])

    def test_the_archive_waits_for_the_by_name_lookup_download_artifact_makes(self):
        # Run 48125247813 (2026-12-08): listed and finalized at 18:17:57.7, yet download-artifact's
        # name-filtered ListArtifacts answered "Artifact not found" 0.5 s later.
        import fetch_run_artifact as f
        lookups = []

        def found(name):
            lookups.append(name)
            if len(lookups) < 3:
                raise f.Failed(f"this run has no artifact named {name}")
            return {"id": 1}

        code, clock, logs = run([{"archive": 5, "notes": 3}], found=found)
        self.assertEqual(code, 0, logs)
        self.assertEqual(lookups, [N["archive"]] * 3)
        self.assertEqual(clock.t, 2 * w.POLL_S)
        self.assertIn("by-name lookup", logs[0])

    def test_an_archive_the_lookup_never_finds_is_bounded_by_the_deadline(self):
        import fetch_run_artifact as f

        def found(name):
            raise f.Failed("missing")

        code, _, logs = run([{"archive": 5, "notes": 3}], deadline=30, found=found)
        self.assertEqual(code, 1)
        self.assertIn("no archive hand-off", logs[-1])

    def test_main_confirms_with_the_lookup_download_artifact_makes(self):
        src = (ROOT / "scripts" / "ci" / "ios_internal_wait_handoff.py").read_text()
        self.assertIn("found=api.artifact", src)

    def test_main_needs_the_runtime_token(self):
        import os
        saved = dict(os.environ)
        try:
            for k in ("ACTIONS_RUNTIME_TOKEN", "ACTIONS_RESULTS_URL"):
                os.environ.pop(k, None)
            os.environ["GITHUB_RUN_ID"] = "7"
            self.assertEqual(w.main(["--deadline-minutes", "1"]), 1)
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def test_the_workflow_runs_the_wait_from_a_javascript_step_with_no_rest_token(self):
        text = WORKFLOW.read_text()
        step = text[text.index("      - name: Wait for the archive"):text.index("      - name: Download the archive")]
        self.assertIn("uses: actions/github-script@", step)
        self.assertIn("ios_internal_wait_handoff.py", step)
        self.assertNotIn("GITHUB_ENV", step)
        self.assertNotIn("exportVariable", step)
        self.assertNotIn("github.token", step)

    def test_the_workflow_uploads_the_names_the_wait_reads(self):
        text = WORKFLOW.read_text()
        for name in w.names("${{ github.run_id }}").values():
            self.assertIn(f"name: {name}\n", text)
        self.assertEqual(text.count("        if: failure() || cancelled()\n        uses: actions/upload-artifact@"), 2)

    def test_the_script_reads_no_rest_endpoint(self):
        src = (ROOT / "scripts" / "ci" / "ios_internal_wait_handoff.py").read_text()
        for needle in ("GITHUB_TOKEN", "actions/runs", "gh_http", "urllib.request"):
            self.assertNotIn(needle, src)

    def test_api_listed_reads_sizes(self):
        import fetch_run_artifact as f
        api = f.Api.__new__(f.Api)
        api.run_id, api.job_id = "r", "j"
        api._call = lambda method, body: {"artifacts": [
            {"name": "archive", "size": "262144000"}, {"name": "note", "size": {"value": "12"}},
            {"name": "note", "size": "0"}, {"name": "empty"}]}
        self.assertEqual(api.listed(), {"archive": 262144000, "note": 12, "empty": 0})


class SignersStartAfterTheArchive(unittest.TestCase):
    """A signer that started with the run held a paid Mac idle through the archive build (528 s and 656 s,
    jobs 146323554333, 146342343518): every workflow that runs this wait needs the archive job, and the
    wait's bound covers the note's grace, not the archive build."""

    def test_every_waiting_signer_needs_the_archive(self):
        import re
        flows = [p for p in sorted((ROOT / ".github" / "workflows").glob("*.yml"))
                 if "scripts/ci/ios_internal_wait_handoff.py', '--deadline-minutes" in p.read_text()]
        self.assertGreaterEqual(len(flows), 3)
        for flow in flows:
            body = flow.read_text().split("\njobs:\n", 1)[1]
            parts = re.split(r"(?m)^  ([A-Za-z][\w-]*):\n", body)
            jobs = dict(zip(parts[1::2], parts[2::2]))
            for name, job in jobs.items():
                if "scripts/ci/ios_internal_wait_handoff.py', '--deadline-minutes" not in job:
                    continue
                head = job.split("\n    steps:\n", 1)[0]
                needs = re.search(r"(?m)^    needs: (.+)$", head)
                with self.subTest(flow=flow.name, job=name):
                    self.assertIsNotNone(needs)
                    self.assertIn("archive", re.findall(r"[\w-]+", needs.group(1)))
                    self.assertIn("needs.archive.result == 'success'", head)
                    self.assertNotIn("'--deadline-minutes', '88'", job)


if __name__ == "__main__":
    unittest.main()
