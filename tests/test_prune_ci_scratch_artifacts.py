#!/usr/bin/env python3
"""Unit tests for scripts/ci/prune_ci_scratch_artifacts.py."""
import datetime as dt
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import prune_ci_scratch_artifacts as mod  # noqa: E402

NOW = dt.datetime(2026, 12, 4, 3, 0, tzinfo=dt.timezone.utc)


def make_run(run_id, days, *, branch="main", event="workflow_dispatch", name="v1;sha=abc;release=arm64"):
    return {
        "id": run_id,
        "created_at": (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "head_branch": branch,
        "event": event,
        "name": name,
    }


def make_art(aid, name, days, *, size=700 * 1024 * 1024, expired=False):
    return {
        "id": aid,
        "name": name,
        "created_at": (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "size_in_bytes": size,
        "expired": expired,
    }


class FakeAPI:
    def __init__(self, runs_by_wf, arts_by_run):
        self.runs_by_wf = runs_by_wf
        self.arts_by_run = arts_by_run
        self.deleted = []
        self.queries = []
        self.remaining = None

    def workflow_runs(self, workflow, since, until=None, *, max_pages=4):
        self.queries.append((workflow, since, until, max_pages))
        out = []
        for run in self.runs_by_wf.get(workflow, []):
            ts = mod.parse_ts(run["created_at"])
            if ts < since:
                continue
            if until is not None and ts > until:
                continue
            out.append(run)
        return out

    def run_artifacts(self, run_id):
        return list(self.arts_by_run.get(run_id, []))

    def delete(self, aid):
        self.deleted.append(aid)


class ScratchPruneTests(unittest.TestCase):
    def test_deletes_older_than_1d_and_keeps_newest_per_workflow_and_skips_release_tags(self):
        api = FakeAPI(
            {
                "ci.yml": [
                    make_run(1, 0.2),  # fresh <1d
                    make_run(2, 1.5),  # >1d eligible
                    make_run(3, 2.5),  # >1d eligible
                    make_run(4, 2.0, branch="v1.2.3", event="push"),  # tag/release branch -> skip
                    make_run(5, 2.0, event="release"),  # release event -> skip
                ],
                "auto-resume-nightly-notarization.yml": [
                    make_run(10, 1.2),  # newest in workflow (even though >1d) -> keep!
                    make_run(11, 2.2),  # older -> delete
                ],
            },
            {
                1: [make_art(101, "app-host-products-v1-aaa-1", 0.2)],
                2: [make_art(102, "app-host-products-v1-bbb-1", 1.5), make_art(199, "unrelated-log", 1.5)],
                3: [make_art(103, "app-host-products-v1-ccc-1", 2.5, size=800 * 1024 * 1024)],
                4: [make_art(104, "app-host-products-v1-tag-1", 2.0)],
                5: [make_art(105, "app-host-products-v1-rel-1", 2.0)],
                10: [make_art(201, "cmux-continuation-tools-aaa", 1.2, size=150 * 1024 * 1024)],
                11: [make_art(202, "cmux-continuation-tools-bbb", 2.2, size=150 * 1024 * 1024)],
            },
        )
        summary = mod.prune_scratch(api, NOW, delete=True)
        # 103 (800 MiB) deleted first, then 102 (700 MiB), then 202 (150 MiB); 101 fresh, 201 newest in wf, 104/105 release/tag, 199 unrelated.
        self.assertEqual(api.deleted, [103, 102, 202])
        self.assertEqual(summary["kept_newest"], 1)
        self.assertEqual(summary["skipped_release"], 2)
        # Verify bounded old-runs query passed until=cutoff
        self.assertTrue(any(wf == "ci.yml" and until is not None for wf, _, until, _ in api.queries))

    def test_dry_run_deletes_nothing(self):
        api = FakeAPI(
            {"ci.yml": [make_run(1, 0.1), make_run(2, 2.0)]},
            {
                1: [make_art(101, "app-host-products-v1-a-1", 0.1)],
                2: [make_art(102, "app-host-products-v1-b-1", 2.0)],
            },
        )
        summary = mod.prune_scratch(api, NOW, delete=False)
        self.assertEqual(summary["candidates"], 1)
        self.assertEqual(summary["deleted"], 0)
        self.assertEqual(api.deleted, [])


if __name__ == "__main__":
    unittest.main()
