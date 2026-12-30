"""A cmux/ui-proof failure from a record is answered by a newer trusted record at the same head.

cmux#81988 (2026-12-14, head fde3a4199f): the gate posted "UI proof at this head failed: look" at 22:45Z over a
failing web-flows record. A hot-verify look then passed and its trusted record was posted at 23:38Z, but the stale
sweep reread only look failures ("UI look could not run"), so no gate rerun read the pass and the failure stood.
The newest record at the head decides: the sweep reruns the gate once over a record posted after the failure.
"""

from __future__ import annotations

import datetime as dt
import pathlib
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_proof_verdict as v  # noqa: E402

SHA = "fde3a4199fb3e4f95e4d0f2071bb972c7b3a3dfb"
FAILED_AT = "2026-12-14T22:45:48Z"


def node(n: int, state: str, created: str, desc: str, sha: str = SHA, updated: str = "2026-12-14T23:38:03Z") -> dict:
    return {"number": n, "headRefOid": sha, "updatedAt": updated, "commits": {"nodes": [{"commit": {"status": {"context": (
        {"state": state, "createdAt": created, "description": desc})}}}]}}


def record(verdict: str) -> dict:
    run = {"name": "look", "result": "pass" if verdict == "pass" else "fail"}
    return {"suite": "web-flows", "verdict": verdict, "runs": [run], "captures": [],
            "visual": {"diffed": True, "screens": 3, "changed": 1, "video": True}}


class RecordFailureAnsweredTest(unittest.TestCase):
    NOW = dt.datetime(2026, 12, 15, 0, 0, tzinfo=dt.timezone.utc)

    def failure_desc(self) -> str:
        state, desc = v.verdict("web", "", {"web-flows": record("fail")}, [], 81988)
        self.assertEqual((state, desc), ("failure", "UI proof at this head failed: look"))
        return desc

    def sweep(self, prs, at):
        reruns = []
        with mock.patch.object(v, "open_prs", return_value=prs):
            v.sweep("manaflow-ai/cmux", ["t"], 6, now=self.NOW, post=lambda *a: self.fail("no post"),
                    answered=lambda pr, sha: at,
                    rerun=lambda sha, after="": reruns.append((sha, after)) or "reran", rules_at="")
        return reruns

    def test_a_newer_passing_record_reruns_the_gate(self) -> None:
        prs = [node(81988, "FAILURE", FAILED_AT, self.failure_desc())]
        self.assertEqual(self.sweep(prs, "2026-12-14T23:38:03Z"), [(SHA, "2026-12-14T23:38:03Z")])

    def test_the_rerun_gate_reads_the_newest_record_and_passes(self) -> None:
        state, _ = v.verdict("web", "", {"web-flows": record("pass")}, [], 81988)
        self.assertEqual(state, "success")

    def test_a_frame_failure_is_answered_too(self) -> None:
        prs = [node(1, "FAILURE", FAILED_AT, "UI proof failed: shot 2 is blank")]
        self.assertEqual(len(self.sweep(prs, "2026-12-14T23:38:03Z")), 1)

    def test_the_record_the_failure_was_judged_on_reruns_nothing(self) -> None:
        prs = [node(81988, "FAILURE", FAILED_AT, self.failure_desc())]
        self.assertEqual(self.sweep(prs, "2026-12-14T22:22:24Z"), [])

    def test_a_pr_not_updated_since_its_failure_is_not_read(self) -> None:
        prs = [node(81988, "FAILURE", FAILED_AT, self.failure_desc(), updated=FAILED_AT)]
        self.assertEqual(v.answered_failures(prs), [])

    def test_a_node_without_updated_at_is_still_read(self) -> None:
        prs = [node(81988, "FAILURE", FAILED_AT, self.failure_desc())]
        del prs[0]["updatedAt"]
        self.assertEqual(len(v.answered_failures(prs)), 1)

    def test_the_sweep_query_reads_updated_at(self) -> None:
        self.assertIn("updatedAt", v.SWEEP_QUERY)

    def test_another_check_failure_is_not_taken(self) -> None:
        prs = [node(2, "FAILURE", FAILED_AT, "Build failed")]
        self.assertEqual(v.answered_failures(prs), [])

    def test_sweep_checks_answered_failures_and_blobs_concurrently(self) -> None:
        import threading
        from unittest import mock

        prs = [
            node(10, "FAILURE", FAILED_AT, "UI proof at this head failed: look", updated="2026-12-14T23:38:00Z"),
            node(11, "FAILURE", FAILED_AT, "UI proof at this head failed: look", updated="2026-12-14T23:39:00Z"),
        ]
        barrier = threading.Barrier(2, timeout=5.0)

        def answered(pr_num, sha):
            barrier.wait()
            return "2026-12-14T23:38:30Z"

        with mock.patch.object(v, "open_prs", return_value=prs):
            out = v.sweep("o/r", ["tok"], 6, answered=answered, rerun=lambda sha, after="": f"reran {sha[:4]}")
        self.assertEqual([item["pr"] for item in out], [10, 11])

        blob_barrier = threading.Barrier(2, timeout=5.0)

        def fake_call(path, token):
            blob_barrier.wait()
            d = path.split("/contents/")[1].split("?")[0]
            return [{"path": f"{d}/a.swift", "sha": "abc"}]

        got = v._blobs("o/r", "a" * 40, ["dir1/a.swift", "dir2/a.swift"], "tok", fake_call)
        self.assertEqual(got, {"dir1/a.swift": "abc", "dir2/a.swift": "abc"})


if __name__ == "__main__":
    unittest.main()
