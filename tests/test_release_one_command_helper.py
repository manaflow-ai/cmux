#!/usr/bin/env python3
"""Deterministic offline unit tests for scripts/cmux_release.py."""
from __future__ import annotations

import hashlib
import io
import json
from pathlib import Path
import sys
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import cmux_release as cli  # noqa: E402


SHA = "a" * 40
OTHER_SHA = "b" * 40
MANIFEST_SHA = "c" * 64


def _zip_receipt(record: dict) -> tuple[bytes, str]:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("release-receipt.json", json.dumps(record))
    raw = buf.getvalue()
    return raw, "sha256:" + hashlib.sha256(raw).hexdigest()


class CmuxReleasePrepareTests(unittest.TestCase):
    def test_prepare_refuses_already_published_release_even_with_replace_flag(self) -> None:
        def fake_api(path: str, *, method: str = "GET", payload=None):
            if path == "releases?per_page=100":
                return 0, [{"id": 777, "tag_name": "v2.0.0", "draft": False, "prerelease": False}]
            raise AssertionError(f"unexpected api {method} {path}")

        plan = cli.plan_prepare(
            tag="v2.0.0",
            from_ref=SHA,
            variants="all",
            replace_unpublished_tag=True,
            execute=True,
            api_call=fake_api,
            target_build="500",
        )
        self.assertEqual(plan.status, "FAIL")
        self.assertEqual(plan.exit_code, 2)
        self.assertIn("already a PUBLISHED GitHub release", plan.summary)

    def test_prepare_catches_stale_unpublished_tag_and_prints_delete_command(self) -> None:
        def fake_api(path: str, *, method: str = "GET", payload=None):
            if path == "releases?per_page=100":
                return 0, []
            if path == "git/matching-refs/tags/v2.0.0":
                return 0, [{"ref": "refs/tags/v2.0.0", "object": {"type": "commit", "sha": OTHER_SHA}}]
            raise AssertionError(f"unexpected api {method} {path}")

        plan = cli.plan_prepare(
            tag="v2.0.0",
            from_ref=SHA,
            variants="all",
            replace_unpublished_tag=False,
            execute=False,
            api_call=fake_api,
            target_build="500",
        )
        self.assertEqual(plan.status, "FAIL")
        self.assertIn("git " + "push origin :refs/tags/v2.0.0", plan.fix_command)
        self.assertIn("--replace-unpublished-tag", plan.fix_command)

    def test_prepare_replace_unpublished_tag_reuses_rc_branch_creates_draft_and_dispatches(self) -> None:
        api_log: list[tuple[str, str]] = []
        exec_log: list[list[str]] = []

        def fake_api(path: str, *, method: str = "GET", payload=None):
            api_log.append((method, path))
            if path == "releases?per_page=100" and method == "GET":
                return 0, []
            if path == "git/matching-refs/tags/v2.0.0" and method == "GET":
                return 0, [{"ref": "refs/tags/v2.0.0", "object": {"type": "commit", "sha": OTHER_SHA}}]
            if path == "git/refs/tags/v2.0.0" and method == "DELETE":
                return 0, {}
            if path == "git/ref/heads/rc/v2.0.0" and method == "GET":
                return 0, {"ref": "refs/heads/rc/v2.0.0", "object": {"type": "commit", "sha": SHA}}
            if path == "releases" and method == "POST":
                self.assertEqual(payload["tag_name"], "v2.0.0")
                self.assertEqual(payload["target_commitish"], SHA)
                self.assertTrue(payload["draft"])
                return 0, {"id": 919191}
            raise AssertionError(f"unexpected api {method} {path}")

        def fake_runner(argv, **kwargs):
            exec_log.append(list(argv))
            return cli.CommandResult(0, stdout="ok")

        plan = cli.plan_prepare(
            tag="v2.0.0",
            from_ref=SHA,
            variants="all",
            reuse_rc_helper=True,
            replace_unpublished_tag=True,
            execute=True,
            api_call=fake_api,
            runner=fake_runner,
            target_build="500",
        )
        self.assertEqual(plan.status, "OK", plan.summary)
        self.assertEqual(plan.exit_code, 0)
        self.assertTrue(plan.details["reused_rc_branch"])
        self.assertTrue(plan.details["deleted_stale_tag"])
        self.assertEqual(plan.details["prepare_draft_id"], "919191")
        self.assertIn(("DELETE", "git/refs/tags/v2.0.0"), api_log)
        self.assertIn(("POST", "releases"), api_log)
        self.assertEqual(len(exec_log), 1)
        self.assertEqual(exec_log[0][:4], ["gh", "workflow", "run", "release.yml"])
        self.assertIn("prepare_tag=v2.0.0", exec_log[0])
        self.assertIn(f"prepare_sha={SHA}", exec_log[0])
        self.assertIn("prepare_draft_id=919191", exec_log[0])
        self.assertIn("variants=all", exec_log[0])
        self.assertIn("reuse_rc_helper=true", exec_log[0])

    def test_prepare_refuses_mismatched_existing_draft_to_prevent_duplicates(self) -> None:
        def fake_api(path: str, *, method: str = "GET", payload=None):
            if path == "releases?per_page=100":
                return 0, [{"id": 444, "tag_name": "v2.0.0", "draft": True, "target_commitish": OTHER_SHA}]
            if path == "git/matching-refs/tags/v2.0.0":
                return 0, []
            if path == "git/ref/heads/rc/v2.0.0":
                return 0, {"ref": "refs/heads/rc/v2.0.0", "object": {"type": "commit", "sha": SHA}}
            raise AssertionError(f"unexpected api {method} {path}")

        plan = cli.plan_prepare(
            tag="v2.0.0",
            from_ref=SHA,
            variants="universal",
            execute=False,
            api_call=fake_api,
            target_build="500",
        )
        self.assertEqual(plan.status, "FAIL")
        self.assertIn("existing draft 444", plan.summary)
        self.assertIn("DELETE repos/manaflow-ai/cmux/releases/444", plan.fix_command)


    def test_existing_draft_must_match_the_current_rc_without_a_recut(self) -> None:
        def fake_api(path: str, *, method: str = "GET", payload=None):
            self.assertEqual(method, "GET", path)
            if path == "releases?per_page=100":
                return 0, [{"id": 444, "tag_name": "v2.0.0", "draft": True, "target_commitish": SHA}]
            if path == "git/matching-refs/tags/v2.0.0":
                return 0, [{"ref": "refs/tags/v2.0.0", "object": {"type": "commit", "sha": OTHER_SHA}}]
            if path == "git/ref/heads/rc/v2.0.0":
                return 0, {"object": {"type": "commit", "sha": OTHER_SHA}}
            self.fail(path)

        for execute in (False, True):
            with self.subTest(execute=execute):
                plan = cli.plan_prepare(
                    tag="v2.0.0", from_ref=SHA, variants="all", api_call=fake_api,
                    runner=lambda argv, **kwargs: self.fail(argv), execute=execute,
                    replace_unpublished_tag=True, target_build="500",
                )
                self.assertEqual(plan.exit_code, 2)
                self.assertIn("draft 444", plan.summary)
                self.assertIn("rc/v2.0.0", plan.summary)
                self.assertEqual(plan.commands, [])

    def test_matching_rc_and_private_draft_keep_the_exact_pins(self) -> None:
        def fake_api(path: str, *, method: str = "GET", payload=None):
            self.assertEqual(method, "GET", path)
            if path == "releases?per_page=100":
                return 0, [{"id": 444, "tag_name": "v2.0.0", "draft": True, "target_commitish": SHA}]
            if path == "git/matching-refs/tags/v2.0.0":
                return 0, []
            if path == "git/ref/heads/rc/v2.0.0":
                return 0, {"object": {"type": "commit", "sha": SHA}}
            self.fail(path)

        plan = cli.plan_prepare(tag="v2.0.0", from_ref=SHA, variants="all",
                                api_call=fake_api, target_build="500")
        self.assertEqual(plan.exit_code, 0, plan.summary)
        self.assertEqual(len(plan.commands), 1)
        self.assertIn(f"prepare_sha={SHA}", plan.commands[0])
        self.assertIn("prepare_draft_id=444", plan.commands[0])
        self.assertIn("variants=all", plan.commands[0])

    def test_prepare_from_latest_tip_auto_dispatches_universal_tui_when_intel_missing(self) -> None:
        exec_log: list[list[str]] = []

        def fake_api(path: str, *, method: str = "GET", payload=None):
            if path == "releases?per_page=100" and method == "GET":
                return 0, []
            if path == "git/matching-refs/tags/v2.0.1" and method == "GET":
                return 0, []
            if path == "git/ref/heads/rc/v2.0.1" and method == "GET":
                return 0, {"ref": "refs/heads/rc/v2.0.1", "object": {"type": "commit", "sha": SHA}}
            if path == "releases" and method == "POST":
                return 0, {"id": 929292}
            raise AssertionError(f"unexpected api {method} {path}")

        def fake_runner(argv, **kwargs):
            exec_log.append(list(argv))
            return cli.CommandResult(0, stdout="ok")

        plan = cli.plan_prepare(
            tag="v2.0.1",
            from_ref=SHA,
            variants="all",
            ensure_tui=True,
            tui_has_x86_64=lambda _sha, _ref: False,
            execute=True,
            api_call=fake_api,
            runner=fake_runner,
            target_build="501",
        )
        self.assertEqual(plan.status, "OK", plan.summary)
        self.assertTrue(plan.details["dispatched_universal_tui_build"])
        self.assertEqual(len(exec_log), 2)
        self.assertEqual(exec_log[0][:4], ["gh", "workflow", "run", "cmux-tui-artifacts.yml"])
        self.assertIn("rc_dry=intel", exec_log[0])
        self.assertEqual(exec_log[1][:4], ["gh", "workflow", "run", "release.yml"])


class CmuxReleaseCheckAndPublishTests(unittest.TestCase):
    def _fixture(self, *, tag_sha: str | None = SHA):
        run_id = 497200001
        attempt = 1
        draft = "88888"
        pkg_digest = "sha256:" + "d" * 64
        rec_raw, rec_digest = _zip_receipt(
            {
                "run": str(run_id),
                "attempt": str(attempt),
                "source": SHA,
                "tag": "v2.0.0",
                "draft": draft,
                "build": "500",
                "arch": "universal",
                "manifest": MANIFEST_SHA,
                "artifact_id": "3001",
                "artifact_digest": pkg_digest,
            }
        )
        run_obj = {
            "id": run_id,
            "run_attempt": attempt,
            "display_title": f"Prepare public v2.0.0 draft {draft} universal",
            "event": "workflow_dispatch",
            "workflow_id": 227907677,
            "path": ".github/workflows/release.yml",
            "head_branch": "rc/v2.0.0",
            "head_sha": SHA,
            "head_repository": {"id": 1144115288},
        }
        jobs = {
            "total_count": 1,
            "jobs": [
                {
                    "run_id": run_id,
                    "run_attempt": attempt,
                    "head_sha": SHA,
                    "conclusion": "success",
                    "steps": [
                        {
                            "name": "Retain the prepared public release receipt for universal",
                            "conclusion": "success",
                        }
                    ],
                }
            ],
        }
        artifacts = {
            "total_count": 2,
            "artifacts": [
                {
                    "id": 2001,
                    "name": f"cmux-release-receipt-universal-{attempt}",
                    "expired": False,
                    "size_in_bytes": len(rec_raw),
                    "digest": rec_digest,
                },
                {
                    "id": 3001,
                    "name": "cmux-release-variant-universal",
                    "expired": False,
                    "size_in_bytes": 4096,
                    "digest": pkg_digest,
                },
            ],
        }
        latest_release = {
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": name, "state": "uploaded", "size": 100, "digest": "sha256:" + f"{i}" * 64}
                for i, name in enumerate(("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"), start=1)
            ],
        }

        def fake_api(path: str, *, method: str = "GET", payload=None):
            if path == f"actions/runs/{run_id}":
                return 0, {"id": run_id, "run_attempt": attempt}
            if path == f"actions/runs/{run_id}/attempts/{attempt}":
                return 0, run_obj
            if path == f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100":
                return 0, jobs
            if path == f"actions/runs/{run_id}/artifacts?per_page=100":
                return 0, artifacts
            if path == "releases/latest":
                return 0, latest_release
            if path == "git/matching-refs/tags/v2.0.0":
                if tag_sha is None:
                    return 0, []
                return 0, [{"ref": "refs/tags/v2.0.0", "object": {"type": "commit", "sha": tag_sha}}]
            raise AssertionError(f"unexpected api {method} {path}")

        def fake_download(ident: int) -> bytes:
            self.assertEqual(ident, 2001)
            return rec_raw

        return run_id, fake_api, fake_download

    def test_check_blocks_with_exact_tag_command_when_version_tag_is_missing(self) -> None:
        run_id, fake_api, fake_download = self._fixture(tag_sha=None)
        plan = cli.plan_publish_or_check(
            mode="check",
            run_id=run_id,
            execute=False,
            api_call=fake_api,
            download_artifact=fake_download,
        )
        self.assertEqual(plan.status, "FAIL")
        self.assertIn(f"git " + f"tag v2.0.0 {SHA} && git " + "push origin refs/tags/v2.0.0", plan.fix_command)

    def test_check_and_publish_extract_candidate_json_and_dispatch_main_publisher(self) -> None:
        run_id, fake_api, fake_download = self._fixture(tag_sha=SHA)
        dispatched: list[list[str]] = []

        def fake_runner(argv, **kwargs):
            dispatched.append(list(argv))
            return cli.CommandResult(0, stdout="ok")

        for mode in ("check", "publish"):
            plan = cli.plan_publish_or_check(
                mode=mode,
                run_id=run_id,
                execute=True,
                api_call=fake_api,
                download_artifact=fake_download,
                runner=fake_runner,
            )
            self.assertEqual(plan.status, "OK", plan.summary)
            self.assertEqual(plan.exit_code, 0)
            cand = plan.details["candidate"]
            self.assertEqual(cand["tag"], "v2.0.0")
            self.assertEqual(cand["draft"], "88888")
            self.assertEqual(cand["build"], "500")
            self.assertEqual(set(cand["receipts"]), {"universal"})

        self.assertEqual(len(dispatched), 2)
        self.assertIn("mode=check", dispatched[0])
        self.assertIn("mode=publish", dispatched[1])
        for cmd in dispatched:
            self.assertEqual(cmd[:6], ["gh", "workflow", "run", "publish-prepared-release.yml", "--repo", cli.REPO])
            self.assertIn("--ref", cmd)
            self.assertEqual(cmd[cmd.index("--ref") + 1], "main")


if __name__ == "__main__":
    unittest.main()
