#!/usr/bin/env python3
"""Focused safety checks for the official App Store promotion lane."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
from unittest.mock import patch
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / "scripts" / "ci" / "ios_appstore_promote.py"
WORKFLOW_PATH = ROOT / ".github" / "workflows" / "ios-app-store-promote.yml"
SOURCE_SHA = "0dda8fbdb7c1099fdbfd8237fdc88dfdbb2da0a2"
VERSION = "1.0.4"
BUILD = "20261219103058"


spec = importlib.util.spec_from_file_location("ios_appstore_promote", MODULE_PATH)
assert spec and spec.loader
promoter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(promoter)


MANIFEST = f"""# cmux-next-ios TestFlight build {BUILD}

| | |
| --- | --- |
| Commit | `{SOURCE_SHA}` (ios: prepare cmux 1.0.4 for App Store review) |
| App Store Connect | \"cmux\", app id 6783338052, bundle `com.cmux.app` |
| Version | {VERSION} ({BUILD}); floor 1.0.3 |
| Internal-only | false |
| Apple validation | passed (2026-12-19T11:52:20Z) |
| Uploaded | yes |
"""


def upload_run(**overrides: object) -> dict[str, object]:
    value: dict[str, object] = {
        "path": ".github/workflows/ios-app-store.yml",
        "event": "workflow_dispatch",
        "head_branch": "main",
        "status": "completed",
        "conclusion": "success",
        "run_attempt": 1,
        "display_title": f"cmux iOS {VERSION} ({BUILD}) at {SOURCE_SHA}",
    }
    value.update(overrides)
    return value


def upload_jobs(**overrides: object) -> list[dict[str, object]]:
    job: dict[str, object] = {
        "name": "Upload and validate production App Store build",
        "conclusion": "success",
        "steps": [{
            "name": "Sign, validate and upload the production build",
            "conclusion": "success",
        }],
    }
    job.update(overrides)
    return [job]


class PromotionTests(unittest.TestCase):
    def test_official_manifest_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "MANIFEST.md"
            path.write_text(MANIFEST, encoding="utf-8")
            values = promoter.verify_manifest(path, SOURCE_SHA, VERSION, BUILD)
        self.assertEqual(values["app_id"], "6783338052")
        self.assertEqual(values["bundle_id"], "com.cmux.app")

    def test_manifest_rejects_internal_only_build(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "MANIFEST.md"
            path.write_text(MANIFEST.replace("Internal-only | false", "Internal-only | true"), encoding="utf-8")
            with self.assertRaises(promoter.PromotionError):
                promoter.verify_manifest(path, SOURCE_SHA, VERSION, BUILD)

    def test_manifest_rejects_wrong_official_record(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "MANIFEST.md"
            path.write_text(MANIFEST.replace("com.cmux.app", "dev.cmux.app.internal"), encoding="utf-8")
            with self.assertRaises(promoter.PromotionError):
                promoter.verify_manifest(path, SOURCE_SHA, VERSION, BUILD)

    def test_upload_run_requires_exact_successful_first_attempt(self) -> None:
        promoter.verify_upload_run(
            upload_run(), upload_jobs(), source_sha=SOURCE_SHA, version=VERSION, build_number=BUILD
        )
        for change in (
            {"path": ".github/workflows/ios-appstore-upload.yml"},
            {"run_attempt": 2},
            {"conclusion": "failure"},
            {"display_title": "cmux iOS 1.0.4 (20261219103058) at 0000000000000000000000000000000000000000"},
        ):
            with self.subTest(change=change), self.assertRaises(promoter.PromotionError):
                promoter.verify_upload_run(
                    upload_run(**change), upload_jobs(), source_sha=SOURCE_SHA,
                    version=VERSION, build_number=BUILD,
                )

    def test_upload_run_requires_successful_upload_job_and_step(self) -> None:
        for jobs in (
            upload_jobs(conclusion="failure"),
            [{"name": promoter.UPLOAD_JOB, "conclusion": "success", "steps": []}],
            [{"name": promoter.UPLOAD_JOB, "conclusion": "success", "steps": [
                {"name": promoter.UPLOAD_STEP, "conclusion": "failure"},
            ]}],
        ):
            with self.subTest(jobs=jobs), self.assertRaises(promoter.PromotionError):
                promoter.verify_upload_run(
                    upload_run(), jobs, source_sha=SOURCE_SHA, version=VERSION, build_number=BUILD,
                )

    def test_confirmations_are_operation_specific(self) -> None:
        promoter._confirm("submit-preview", "PREVIEW")
        promoter._confirm("release-preview", "PREVIEW")
        promoter._confirm("submit", "SUBMIT")
        promoter._confirm("release", "RELEASE")
        for operation, confirmation in (("submit", "PREVIEW"), ("release", "SUBMIT"), ("submit-preview", "SUBMIT")):
            with self.subTest(operation=operation), self.assertRaises(promoter.PromotionError):
                promoter._confirm(operation, confirmation)

    def test_submit_preview_rechecks_the_exact_run_and_uses_read_only_asc(self) -> None:
        asc_calls: list[list[str]] = []

        def fake_gh(path: str) -> dict[str, object]:
            if path.endswith("/jobs?per_page=100"):
                return {"jobs": upload_jobs()}
            return upload_run()

        def fake_json(args: list[str]) -> dict[str, object]:
            self.assertEqual(args[:3], ["asc", "apps", "view"])
            return {"data": {"id": "6783338052", "attributes": {"name": "cmux", "bundleId": "com.cmux.app"}}}

        def fake_asc(args: list[str]) -> dict[str, object]:
            asc_calls.append(args)
            if args[:2] == ["versions", "list"]:
                return {"data": [{
                    "id": "version-id",
                    "attributes": {
                        "platform": "IOS",
                        "versionString": VERSION,
                        "appVersionState": "READY_FOR_REVIEW",
                        "releaseType": "MANUAL",
                    },
                }]}
            if args[:2] == ["builds", "list"]:
                return {"data": [{
                    "id": "build-id",
                    "attributes": {
                        "version": BUILD,
                        "processingState": "VALID",
                        "buildAudienceType": "APP_STORE_ELIGIBLE",
                        "expired": False,
                    },
                }]}
            if args[:2] == ["versions", "view"]:
                return {"data": {"type": "appStoreVersions", "id": "version-id",
                                  "relationships": {"build": {"data": None}}}, "included": []}
            self.assertEqual(args[:2], ["review", "submit"])
            self.assertIn("--dry-run", args)
            return {}

        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "MANIFEST.md"
            manifest.write_text(MANIFEST, encoding="utf-8")
            with patch.object(promoter, "_gh_api", side_effect=fake_gh), \
                 patch.object(promoter, "_json_command", side_effect=fake_json), \
                 patch.object(promoter, "_asc", side_effect=fake_asc):
                result = promoter.promote(
                    operation="submit-preview", upload_run="50479399030", manifest=manifest,
                    source_sha=SOURCE_SHA, version=VERSION, build_number=BUILD, confirm="PREVIEW",
                )
        self.assertIn("submit preview", result)
        self.assertEqual(sum(call[:2] == ["review", "submit"] for call in asc_calls), 1)

    def test_release_preview_requires_the_verified_attached_build(self) -> None:
        asc_calls: list[list[str]] = []

        def fake_gh(path: str) -> dict[str, object]:
            return {"jobs": upload_jobs()} if path.endswith("/jobs?per_page=100") else upload_run()

        def fake_json(args: list[str]) -> dict[str, object]:
            return {"data": {"id": "6783338052", "attributes": {"name": "cmux", "bundleId": "com.cmux.app"}}}

        def fake_asc(args: list[str]) -> dict[str, object]:
            asc_calls.append(args)
            if args[:2] == ["versions", "list"]:
                return {"data": [{
                    "id": "version-id",
                    "attributes": {
                        "platform": "IOS",
                        "versionString": VERSION,
                        "appVersionState": "PENDING_DEVELOPER_RELEASE",
                        "releaseType": "MANUAL",
                    },
                }]}
            if args[:2] == ["builds", "list"]:
                return {"data": [{
                    "id": "build-id",
                    "attributes": {
                        "version": BUILD,
                        "processingState": "VALID",
                        "buildAudienceType": "APP_STORE_ELIGIBLE",
                        "expired": False,
                    },
                }]}
            if args[:2] == ["versions", "view"]:
                return {"data": {"type": "appStoreVersions", "id": "version-id",
                                  "relationships": {"build": {"data": {"type": "builds", "id": "build-id"}}}},
                        "included": [{"type": "builds", "id": "build-id", "attributes": {"version": BUILD}}]}
            self.fail(f"unexpected ASC mutation during release preview: {args}")

        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "MANIFEST.md"
            manifest.write_text(MANIFEST, encoding="utf-8")
            with patch.object(promoter, "_gh_api", side_effect=fake_gh), \
                 patch.object(promoter, "_json_command", side_effect=fake_json), \
                 patch.object(promoter, "_asc", side_effect=fake_asc):
                result = promoter.promote(
                    operation="release-preview", upload_run="50479399030", manifest=manifest,
                    source_sha=SOURCE_SHA, version=VERSION, build_number=BUILD, confirm="PREVIEW",
                )
        self.assertIn("release preview", result)
        self.assertEqual(sum(call[:2] == ["versions", "view"] for call in asc_calls), 2)

    def test_workflow_is_main_only_release_scoped_and_explicit(self) -> None:
        text = WORKFLOW_PATH.read_text(encoding="utf-8")
        document = yaml.load(text, Loader=yaml.BaseLoader)
        triggers = document.get("on", document.get(True))
        self.assertEqual(list(triggers), ["workflow_dispatch"])
        self.assertEqual(
            set(triggers["workflow_dispatch"]["inputs"]),
            {"operation", "upload_run", "source_sha", "version", "build_number", "confirm"},
        )
        job = document["jobs"]["promote"]
        self.assertEqual(job["environment"], "release")
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "read"})
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertIn("workflow_dispatch", job["if"])
        self.assertIn("cmux-next-ios-appstore-$UPLOAD_RUN", text)
        self.assertIn("Verify the pinned upload run before consuming its artifact", text)
        self.assertLess(text.index("Verify the pinned upload run before consuming its artifact"),
                        text.index("Download the exact upload manifest"))
        self.assertIn("mapfile -d ''", text)
        self.assertNotIn("printf 'MANIFEST=%s", text)
        self.assertIn("--operation \"$OPERATION\"", text)
        self.assertIn("asc auth status --validate", text)
        self.assertNotIn("--admin", text)
        self.assertNotIn("release_when_approved", text)
        self.assertNotIn("asc_submit_review.sh", text)


if __name__ == "__main__":
    unittest.main()
