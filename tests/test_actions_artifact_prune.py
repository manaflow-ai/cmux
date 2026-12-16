#!/usr/bin/env python3
"""The Actions artifact pruner deletes only expired-by-rule build artifacts, never a release run's."""
import datetime as dt
from pathlib import Path
import sys
import unittest
from unittest import mock
import urllib.error

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import actions_artifact_prune as prune  # noqa: E402

NOW = dt.datetime(2026, 10, 11, 12, tzinfo=dt.timezone.utc)


def art(artifact_id, name, days, run=1, size=100, expired=False):
    stamp = (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"id": artifact_id, "name": name, "created_at": stamp, "size_in_bytes": size,
            "expired": expired, "workflow_run": {"id": run}}


class FakeAPI:
    def __init__(self, artifacts, release_runs=()):
        self.by_name = {}
        for artifact in artifacts:
            self.by_name.setdefault(artifact["name"], []).append(artifact)
        self.release_runs = list(release_runs)
        self.deleted = []
        self.listed = []
        self.pages_read = {}
        self.remaining = None

    def artifact_pages(self, name, size=2):
        """Like the API: newest first in pages of `size`, yielded from the last page back (None: every name)."""
        self.listed.append(name)
        listed = [a for arts in self.by_name.values() for a in arts] if name is None else self.by_name.get(name, [])
        newest = sorted(listed, key=prune.created, reverse=True)
        pages = [newest[i:i + size] for i in range(0, len(newest), size)] or [[]]
        for page in reversed(pages):
            self.pages_read[name] = self.pages_read.get(name, 0) + 1
            yield page

    def runs_since(self, workflow, since):
        return self.release_runs if workflow == "cmux-tui-release.yml" else []

    def delete(self, artifact_id):
        self.deleted.append(artifact_id)
        for arts in self.by_name.values():
            arts[:] = [a for a in arts if a["id"] != artifact_id]
        if self.remaining is not None:
            self.remaining -= 1


class Prune(unittest.TestCase):
    def test_dry_run_reports_and_deletes_nothing(self):
        api = FakeAPI([art(1, "npm-packages", 10), art(2, "npm-packages", 1)])
        summary = prune.prune(api, NOW, delete=False, max_deletes=10)
        self.assertEqual((summary["candidates"], summary["candidate_bytes"]), (1, 100))
        self.assertEqual(api.deleted, [])

    def test_build_artifacts_live_3_days_and_gallery_stages_1(self):
        api = FakeAPI([
            art(1, "cmux-tui-x86_64-unknown-linux-musl", 4), art(2, "cmux-tui-x86_64-unknown-linux-musl", 2),
            art(3, "chatmux-relay-aarch64-apple-darwin", 3.5), art(4, "pypi-wheels", 2.9),
            art(5, "gallery-stage-head-2", 1.5), art(6, "gallery-stage-base-0", 0.5),
        ])
        prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(sorted(api.deleted), [1, 3, 5])

    def test_a_release_run_keeps_its_artifacts_30_days(self):
        api = FakeAPI([art(1, "npm-packages", 20, run=77), art(2, "npm-packages", 40, run=77),
                       art(3, "npm-packages", 20, run=78)], release_runs=[77])
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(sorted(api.deleted), [2, 3])
        self.assertEqual(summary["kept_release"], 1)

    def test_expired_artifacts_are_never_touched(self):
        api = FakeAPI([art(2, "npm-packages", 50, expired=True)])
        prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [])

    def test_any_other_artifact_lives_7_days(self):
        # The org's artifact storage quota (2026-12-04): 234 GiB of artifacts older than 7 days.
        api = FakeAPI([art(1, "app-host-products-v1-abc", 50), art(2, "nightly-next-dsyms-abc", 8),
                       art(3, "gallery-health-1", 6), art(4, "cmux-classic-testflight-upload", 40),
                       art(5, "cmux-nightly-notarization-recovery-arm64-abc", 9, run=77)], release_runs=[77])
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(sorted(api.deleted), [1, 2])
        self.assertEqual(summary["kept_release"], 1)
        self.assertNotIn("app-host-products-v1-abc", api.listed)
        self.assertIn(None, api.listed)

    def test_the_cap_deletes_the_oldest_first_and_says_it_stopped(self):
        api = FakeAPI([art(i, "npm-packages", 4 + i) for i in range(1, 6)])
        summary = prune.prune(api, NOW, delete=True, max_deletes=2)
        self.assertEqual(api.deleted, [5, 4])
        self.assertTrue(summary["capped"])
        self.assertIn("capped", prune.render(summary, True))

    def test_reading_stops_at_the_first_page_inside_the_window(self):
        api = FakeAPI([art(i, "npm-packages", d) for i, d in enumerate((10, 9, 2, 1.5, 1, 0.5), 1)])
        summary = prune.prune(api, NOW, delete=False, max_deletes=10)
        self.assertEqual(summary["candidates"], 2)
        # Of three pages, the third (newest) is never read: the second was already all fresh.
        self.assertEqual(api.pages_read["npm-packages"], 2)

    def test_deletes_stop_when_the_hourly_api_quota_runs_low(self):
        api = FakeAPI([art(i, "npm-packages", 4 + i) for i in range(1, 6)])
        api.remaining = prune.QUOTA_FLOOR + 1
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [5, 4])
        self.assertTrue(summary["capped"])

    def test_artifacts_github_is_already_expiring_are_left_to_it(self):
        old = art(1, "npm-packages", 10)
        old["expires_at"] = (NOW - dt.timedelta(minutes=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
        api = FakeAPI([old, art(2, "npm-packages", 10)])
        prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [2])

    def test_a_secondary_rate_limit_stops_the_run_cleanly(self):
        api = FakeAPI([art(i, "npm-packages", 4 + i) for i in range(1, 4)])
        real_delete = api.delete

        def delete(artifact_id):
            if api.deleted:
                raise prune.SlowDown("DELETE: HTTP 403")
            real_delete(artifact_id)

        api.delete = delete
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [3])
        self.assertTrue(summary["capped"])

    def test_an_already_deleted_artifact_counts_as_done_but_a_missing_release_workflow_stops(self):
        github = prune.GitHub("o/r", "t")
        gone = urllib.error.HTTPError("u", 404, "Not Found", {}, None)
        with mock.patch.object(github, "request", side_effect=gone), mock.patch.object(prune.time, "sleep"):
            github.delete(1)
            self.assertEqual(github.runs_since("relay-publish-npm.yml", NOW), [])
            with self.assertRaises(urllib.error.HTTPError):
                github.runs_since("cmux-tui-release.yml", NOW)

    def test_a_failed_release_lookup_stops_before_any_delete(self):
        api = FakeAPI([art(1, "npm-packages", 10)])
        api.runs_since = lambda workflow, since: (_ for _ in ()).throw(RuntimeError("API down"))
        with self.assertRaises(RuntimeError):
            prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [])

    def test_a_github_server_error_on_one_name_skips_it_and_prunes_the_rest(self):
        api = FakeAPI([art(1, "npm-packages", 10), art(2, "pypi-wheels", 10)])
        real_pages = api.artifact_pages

        def pages(name, size=2):
            if name == "npm-packages":
                raise prune.Unavailable("GET /actions/artifacts: HTTP 500")
            return real_pages(name, size)

        api.artifact_pages = pages
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [2])
        self.assertEqual(summary["skipped"], ["npm-packages: GET /actions/artifacts: HTTP 500"])

    def test_an_unreadable_release_list_from_github_degrades_to_no_deletes(self):
        api = FakeAPI([art(1, "npm-packages", 10)])

        def runs_since(workflow, since):
            raise prune.SlowDown("GET /actions/workflows/cmux-tui-release.yml/runs: HTTP 403")

        api.runs_since = runs_since
        summary = prune.prune(api, NOW, delete=True, max_deletes=10)
        self.assertEqual(api.deleted, [])
        self.assertTrue(summary["skipped"])

    def test_a_5xx_is_unavailable_and_a_degraded_run_exits_0_with_a_warning(self):
        github = prune.GitHub("o/r", "t")
        down = urllib.error.HTTPError("u", 502, "Bad Gateway", {}, None)
        with mock.patch.object(prune.urllib.request, "urlopen", side_effect=down):
            with self.assertRaises(prune.Unavailable):
                github.request("GET", "/actions/artifacts")
        summary = {"skipped": ["npm-packages: HTTP 500"], "capped": False}
        with mock.patch.object(prune, "prune", return_value={**summary, **{k: 0 for k in (
                "protected_runs", "candidates", "candidate_bytes", "deleted", "deleted_bytes", "kept_release")},
                "by_name": {}}), mock.patch.dict(prune.os.environ, {"GITHUB_TOKEN": "t"}), \
                mock.patch("builtins.print") as out:
            self.assertEqual(prune.main(["--repo", "o/r", "--delete"]), 0)
        printed = "\n".join(str(c.args[0]) for c in out.call_args_list)
        self.assertIn("::warning", printed)
        self.assertIn("npm-packages: HTTP 500", printed)

    def test_the_rules_cover_every_build_package_upload(self):
        names = prune.rules()
        self.assertEqual(len([n for n in names if n.startswith("cmux-tui-")]), 5)
        self.assertEqual(len([n for n in names if n.startswith("gallery-stage-")]), 12)
        workflow = (ROOT / ".github/workflows/cmux-tui-build-package.yml")
        if workflow.exists():
            text = workflow.read_text()
            for family in ("cmux-relay-", "chatmux-relay-", "cmux-agent-screen-detection-", "npm-packages", "pypi-wheels"):
                self.assertIn(family, text)


class Workflow(unittest.TestCase):
    def test_storage_dispatch_routes_preserve_each_task_frequency(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/storage-maintenance.yml").read_text())
        routes = {
            "actions-artifacts": ("37 * * * *", "actions-artifacts"),
            "actions-scratch-artifacts": ("17 */6 * * *", "actions-scratch-artifacts"),
            "r2-cache": ("23 * * * *", "r2-cache"),
            "r2-binaries": (("53 7 * * *", "53 1,4,10,13,16,19,22 * * *"), "r2-binaries"),
            "r2-census-binaries": ("41 6 * * 1", "r2-census"),
            "r2-census-cef": ("41 6 * * 1", "r2-census"),
            "r2-census-ci-cache": ("41 6 * * 1", "r2-census"),
            "pr-media": ("41 6 * * 1", "pr-media"),
        }
        self.assertEqual(set(workflow["jobs"]), set(routes))
        for job_id, (cron, task) in routes.items():
            guard = "github.ref == 'refs/heads/main'"
            if job_id == "pr-media":
                guard = "github.repository_owner == 'manaflow-ai' && " + guard
            crons = (cron,) if isinstance(cron, str) else cron
            schedule = " || ".join("github.event.schedule == '" + c + "'" for c in crons)
            if len(crons) > 1:
                schedule = "(" + schedule + ")"
            expected = ("${{ (" + guard + ") && ((github.event_name == 'schedule' && "
                        + schedule + ") || "
                        + ("github.event_name == 'push' || " if task == "r2-census" else "")
                        + "(github.event_name == 'workflow_dispatch' && inputs.task == '" + task + "')) }}")
            with self.subTest(job=job_id):
                self.assertEqual(workflow["jobs"][job_id]["if"], expected)

    def test_only_main_prunes_and_only_on_an_explicit_opt_in(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/storage-maintenance.yml").read_text())
        triggers = workflow.get("on", workflow.get(True))
        # push exists only to rerun the read-only census (tests/test_storage_census_rerun.py); a prune never sees it.
        self.assertEqual(set(triggers), {"schedule", "workflow_dispatch", "push"})
        self.assertNotIn("push", workflow["jobs"]["actions-artifacts"]["if"])
        self.assertEqual(workflow["permissions"], {})
        job = workflow["jobs"]["actions-artifacts"]
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertEqual(job["permissions"], {"contents": "read", "actions": "write"})
        run = next(step for step in job["steps"] if "actions_artifact_prune.py" in str(step.get("run", "")))
        self.assertIn("--delete", run["run"])
        condition = run["env"]["PRUNE_DELETE"]
        self.assertIn("vars.ACTIONS_ARTIFACT_PRUNE_DELETE == '1'", condition)
        # A dispatch decides by its input alone: delete=false is a dry run even when the variable is on.
        self.assertIn("github.event_name == 'workflow_dispatch' && inputs.delete", condition)
        self.assertIn("github.event_name == 'schedule' && vars.ACTIONS_ARTIFACT_PRUNE_DELETE == '1'", condition)
        self.assertIn("inputs.delete", condition)




class ScratchPruneTests(unittest.TestCase):
    def _make_art(self, aid, name, days, *, wf_id=227933670, branch="main", size=700 * 1024 * 1024, expired=False):
        return {
            "id": aid,
            "name": name,
            "created_at": (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "size_in_bytes": size,
            "expired": expired,
            "workflow_run": {"id": aid * 10, "workflow_id": wf_id, "head_branch": branch},
        }

    def _fake_api(self, artifacts, *, page_size=4):
        import prune_ci_scratch_artifacts as scratch

        class _API:
            def __init__(self):
                self.artifacts = sorted(artifacts, key=scratch.parse_ts, reverse=True)
                self.deleted = []
                self.pages_read = 0
                self.remaining = None

            def artifact_page(self, page):
                start = (page - 1) * page_size
                batch = self.artifacts[start : start + page_size]
                if batch:
                    self.pages_read += 1
                return batch

            def delete(self, aid):
                self.deleted.append(aid)

        return scratch, _API()

    def test_deletes_older_than_1d_keeps_newest_per_workflow_and_skips_release_tags(self):
        scratch, api = self._fake_api([
            self._make_art(101, "app-host-products-v1-aaa-1", 0.2, wf_id=1),
            self._make_art(102, "app-host-products-v1-bbb-1", 1.5, wf_id=1, size=700 * 1024 * 1024),
            self._make_art(103, "app-host-products-v1-ccc-1", 2.5, wf_id=1, size=800 * 1024 * 1024),
            self._make_art(104, "app-host-products-v1-tag-1", 2.0, wf_id=1, branch="v1.2.3"),
            self._make_art(105, "app-host-products-v1-rel-1", 2.0, wf_id=1, branch="release/1.2"),
            self._make_art(199, "unrelated-log", 2.0, wf_id=1),
            self._make_art(201, "cmux-continuation-tools-aaa", 1.2, wf_id=2, size=150 * 1024 * 1024),
            self._make_art(202, "cmux-continuation-tools-bbb", 2.2, wf_id=2, size=150 * 1024 * 1024),
        ])
        summary = scratch.prune_scratch(api, NOW, delete=True)
        self.assertEqual(api.deleted, [103, 102, 202])
        self.assertEqual(summary["kept_newest"], 1)
        self.assertEqual(summary["skipped_release"], 2)

    def test_stops_scanning_past_lookback_horizon(self):
        scratch, api = self._fake_api([
            self._make_art(1, "app-host-products-v1-a-1", 0.5),
            self._make_art(2, "app-host-products-v1-b-1", 5.0),
            self._make_art(3, "app-host-products-v1-c-1", 6.0),
        ], page_size=2)
        summary = scratch.prune_scratch(api, NOW, delete=False, lookback_days=4.0)
        self.assertEqual(api.pages_read, 1)
        self.assertEqual(summary["candidates"], 1)

    def test_dry_run_deletes_nothing(self):
        scratch, api = self._fake_api([
            self._make_art(101, "app-host-products-v1-a-1", 0.1),
            self._make_art(102, "app-host-products-v1-b-1", 2.0),
        ])
        summary = scratch.prune_scratch(api, NOW, delete=False)
        self.assertEqual(summary["candidates"], 1)
        self.assertEqual(summary["deleted"], 0)
        self.assertEqual(api.deleted, [])


if __name__ == "__main__":
    unittest.main()
