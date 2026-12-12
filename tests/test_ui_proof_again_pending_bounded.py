"""A cmux/ui-proof pending that waits on a second look is bounded by the stale sweep like every other look pending.

cmux#77485 (2026-12-12): the look failed at 15:01Z ("invalid ci-step: manaflow-ai/cmuxterm-hq has no commit
 e981f477...", a controller built from an unpushed HQ commit). The result run started one more look and posted
look_failed(..., again=True) as pending. That look then sat queued with no display worker free, and the sweep read
only "Visual change, " pendings, so nothing ever ended the pending and the land waited on it.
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


def node(n: int, state: str, created: str, desc: str) -> dict:
    return {"number": n, "headRefOid": f"{n:040d}", "commits": {"nodes": [{"commit": {"status": {"context": (
        {"state": state, "createdAt": created, "description": desc})}}}]}}


class AgainPendingTest(unittest.TestCase):
    NOW = dt.datetime(2026, 12, 12, 21, 30, tzinfo=dt.timezone.utc)

    def again(self) -> str:
        state, desc = v.look_failed("step 3e4a10f3 failed: invalid ci-step: manaflow-ai/cmuxterm-hq has no commit "
                                    "e981f4779e883a12b6e4835c", 77485, again=True)
        self.assertEqual(state, "pending")
        return desc

    def test_stale_pending_takes_a_second_look_pending_past_the_bound(self) -> None:
        prs = [node(77485, "PENDING", "2026-12-12T15:01:39Z", self.again()),
               node(8, "PENDING", "2026-12-12T20:00:00Z", self.again())]
        self.assertEqual([s["pr"] for s in v.stale_pending(prs, self.NOW, 6)], [77485])

    def test_the_sweep_fails_it_with_the_next_step(self) -> None:
        prs = [node(77485, "PENDING", "2026-12-12T15:01:39Z", self.again())]
        posts = []
        with mock.patch.object(v, "open_prs", return_value=prs):
            v.sweep("manaflow-ai/cmux", ["t"], 6, now=self.NOW, post=lambda *a: posts.append(a) or True,
                    answered=lambda pr, sha: "", rerun=lambda sha, *a: self.fail("no record, no rerun"), rules_at="")
        self.assertEqual([(p[0], p[3]) for p in posts], [("failure", f"{77485:040d}")])
        self.assertTrue(posts[0][1].startswith(v.LOOK_FAILED + ": no look result within 6 h"))
        self.assertIn("hot-verify 77485 --look --record", posts[0][1])

    def test_a_record_after_it_regates_instead(self) -> None:
        prs = [node(77485, "PENDING", "2026-12-12T15:01:39Z", self.again())]
        posts, reruns = [], []
        with mock.patch.object(v, "open_prs", return_value=prs):
            v.sweep("manaflow-ai/cmux", ["t"], 6, now=self.NOW, post=lambda *a: posts.append(a) or True,
                    answered=lambda pr, sha: "2026-12-12T20:00:00Z",
                    rerun=lambda sha, *a: reruns.append(sha) or "reran", rules_at="")
        self.assertEqual((posts, reruns), ([], [f"{77485:040d}"]))

    def test_a_failed_look_or_an_author_wait_is_not_taken(self) -> None:
        prs = [node(1, "FAILURE", "2026-12-12T01:00:00Z", self.again()),
               node(2, "PENDING", "2026-12-12T01:00:00Z", "New visible UI (2 files) ships whole")]
        self.assertEqual(v.stale_pending(prs, self.NOW, 6), [])


if __name__ == "__main__":
    unittest.main()
