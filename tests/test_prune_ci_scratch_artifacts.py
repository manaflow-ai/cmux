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


def make_art(aid, name, days, *, wf_id=227933670, branch="main", size=700 * 1024 * 1024, expired=False):
    return {
        "id": aid,
        "name": name,
        "created_at": (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "size_in_bytes": size,
        "expired": expired,
        "workflow_run": {"id": aid * 10, "workflow_id": wf_id, "head_branch": branch},
    }


class FakeAPI:
    def __init__(self, artifacts, *, page_size=4):
        self.artifacts = sorted(artifacts, key=lambda a: mod.parse_ts(a["created_at"]), reverse=True)
        self.page_size = page_size
        self.deleted = []
        self.pages_read = 0
        self.remaining = None

    def artifact_page(self, page):
        start = (page - 1) * self.page_size
        batch = self.artifacts[start : start + self.page_size]
        if batch:
            self.pages_read += 1
        return batch

    def delete(self, aid):
        self.deleted.append(aid)


class ScratchPruneTests(unittest.TestCase):
    def test_deletes_older_than_1d_keeps_newest_per_workflow_and_skips_release_tags(self):
        api = FakeAPI([
            make_art(101, "app-host-products-v1-aaa-1", 0.2, wf_id=1),  # fresh <1d
            make_art(102, "app-host-products-v1-bbb-1", 1.5, wf_id=1, size=700 * 1024 * 1024),
            make_art(103, "app-host-products-v1-ccc-1", 2.5, wf_id=1, size=800 * 1024 * 1024),
            make_art(104, "app-host-products-v1-tag-1", 2.0, wf_id=1, branch="v1.2.3"),  # tag -> skip
            make_art(105, "app-host-products-v1-rel-1", 2.0, wf_id=1, branch="release/1.2"),  # release -> skip
            make_art(199, "unrelated-log", 2.0, wf_id=1),  # unrelated -> ignore
            make_art(201, "cmux-continuation-tools-aaa", 1.2, wf_id=2, size=150 * 1024 * 1024),  # newest in wf 2 -> keep!
            make_art(202, "cmux-continuation-tools-bbb", 2.2, wf_id=2, size=150 * 1024 * 1024),  # older -> delete
        ])
        summary = mod.prune_scratch(api, NOW, delete=True)
        # 103 (800 MiB) first, then 102 (700 MiB), then 202 (150 MiB).
        self.assertEqual(api.deleted, [103, 102, 202])
        self.assertEqual(summary["kept_newest"], 1)
        self.assertEqual(summary["skipped_release"], 2)

    def test_stops_scanning_past_lookback_horizon(self):
        api = FakeAPI(
            [
                make_art(1, "app-host-products-v1-a-1", 0.5),
                make_art(2, "app-host-products-v1-b-1", 5.0),
                make_art(3, "app-host-products-v1-c-1", 6.0),
            ],
            page_size=2,
        )
        summary = mod.prune_scratch(api, NOW, delete=False, lookback_days=4.0)
        self.assertEqual(api.pages_read, 1)
        self.assertEqual(summary["candidates"], 1)

    def test_dry_run_deletes_nothing(self):
        api = FakeAPI([
            make_art(101, "app-host-products-v1-a-1", 0.1),
            make_art(102, "app-host-products-v1-b-1", 2.0),
        ])
        summary = mod.prune_scratch(api, NOW, delete=False)
        self.assertEqual(summary["candidates"], 1)
        self.assertEqual(summary["deleted"], 0)
        self.assertEqual(api.deleted, [])


if __name__ == "__main__":
    unittest.main()
