#!/usr/bin/env python3
"""Promote a verified cmux-next iOS App Store upload.

The production archive/upload workflow deliberately stops before App Review.
This helper is the second, manually dispatched step. It accepts only the exact
successful upload run, the exact manifest it produced, and the official cmux
App Store record. Submission and release have separate confirmations and
separate state checks because Apple's review is asynchronous.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any


APP_ID = "6783338052"
APP_NAME = "cmux"
BUNDLE_ID = "com.cmux.app"
UPLOAD_WORKFLOW = ".github/workflows/ios-app-store.yml"
UPLOAD_JOB = "Upload and validate production App Store build"
UPLOAD_STEP = "Sign, validate and upload the production build"
MANIFEST_FIELDS = ("source_sha", "version", "build_number", "app_id", "bundle_id")
DISPLAY_TITLE_RE = re.compile(
    r"^cmux iOS (?P<version>\d+\.\d+\.\d+) \((?P<build>\d{14})\) at (?P<sha>[0-9a-f]{40})$"
)
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
BUILD_RE = re.compile(r"^\d{14}$")


class PromotionError(RuntimeError):
    pass


def _fail(message: str) -> None:
    raise PromotionError(message)


def parse_manifest(text: str) -> dict[str, str]:
    """Parse the small, durable MANIFEST.md emitted by the upload workflow."""
    values: dict[str, str] = {}
    patterns = {
        "source_sha": r"^\| Commit \| `([0-9a-f]{40})` ",
        "app_id": r'^\| App Store Connect \| "cmux", app id (\d+), bundle `([^`]+)` \|$',
        "version_build": r"^\| Version \| (\d+\.\d+\.\d+) \((\d{14})\);",
        "internal_only": r"^\| Internal-only \| (true|false) \|$",
        "validation": r"^\| Apple validation \| (passed|failed) ",
        "uploaded": r"^\| Uploaded \| (yes|no) \|$",
    }
    for line in text.splitlines():
        if m := re.match(patterns["source_sha"], line):
            values["source_sha"] = m.group(1)
        elif m := re.match(patterns["app_id"], line):
            values["app_id"], values["bundle_id"] = m.groups()
        elif m := re.match(patterns["version_build"], line):
            values["version"], values["build_number"] = m.groups()
        elif m := re.match(patterns["internal_only"], line):
            values["internal_only"] = m.group(1)
        elif m := re.match(patterns["validation"], line):
            values["validation"] = m.group(1)
        elif m := re.match(patterns["uploaded"], line):
            values["uploaded"] = m.group(1)
    missing = [key for key in (*MANIFEST_FIELDS, "internal_only", "validation", "uploaded") if key not in values]
    if missing:
        _fail(f"upload manifest is missing: {', '.join(missing)}")
    return values


def verify_manifest(path: Path, source_sha: str, version: str, build_number: str) -> dict[str, str]:
    try:
        values = parse_manifest(path.read_text(encoding="utf-8"))
    except OSError as exc:
        _fail(f"cannot read upload manifest {path}: {exc}")
    expected = {
        "source_sha": source_sha,
        "version": version,
        "build_number": build_number,
        "app_id": APP_ID,
        "bundle_id": BUNDLE_ID,
    }
    for key, want in expected.items():
        if values.get(key) != want:
            _fail(f"upload manifest {key} is {values.get(key)!r}, expected {want!r}")
    if values["internal_only"] != "false":
        _fail("upload manifest is marked internal-only")
    if values["validation"] != "passed" or values["uploaded"] != "yes":
        _fail("upload manifest does not prove Apple validation and upload succeeded")
    return values


def verify_upload_run(run: dict[str, Any], jobs: list[dict[str, Any]], *, source_sha: str,
                      version: str, build_number: str) -> None:
    if run.get("path") != UPLOAD_WORKFLOW:
        _fail(f"upload run uses {run.get('path')!r}, expected {UPLOAD_WORKFLOW!r}")
    if run.get("event") != "workflow_dispatch" or run.get("head_branch") != "main":
        _fail("upload run must be a workflow_dispatch on main")
    if run.get("status") != "completed" or run.get("conclusion") != "success":
        _fail("upload run did not complete successfully")
    try:
        run_attempt = int(run["run_attempt"])
    except (KeyError, TypeError, ValueError):
        _fail("upload run does not expose a valid run attempt")
    if run_attempt != 1:
        _fail("rerun upload attempts are not eligible for promotion")
    title = DISPLAY_TITLE_RE.fullmatch(str(run.get("display_title", "")))
    if not title:
        _fail("upload run title does not contain the pinned version, build, and source SHA")
    if (title["sha"], title["version"], title["build"]) != (source_sha, version, build_number):
        _fail("upload run title does not match the requested source, version, and build")
    job = next((item for item in jobs if item.get("name") == UPLOAD_JOB), None)
    if not job or job.get("conclusion") != "success":
        _fail(f"upload run has no successful {UPLOAD_JOB!r} job")
    step = next((item for item in job.get("steps", []) if item.get("name") == UPLOAD_STEP), None)
    if not step or step.get("conclusion") != "success":
        _fail(f"upload run has no successful {UPLOAD_STEP!r} step")


def _command(args: list[str], *, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, text=True, capture_output=True, env=env)
    if result.returncode:
        detail = (result.stdout + "\n" + result.stderr).strip()
        _fail(f"command failed ({result.returncode}): {' '.join(args)}\n{detail[-4000:]}")
    return result


def _json_command(args: list[str]) -> dict[str, Any]:
    result = _command(args)
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        _fail(f"command did not return JSON: {' '.join(args)}: {exc}")
    if not isinstance(value, dict):
        _fail(f"command returned non-object JSON: {' '.join(args)}")
    return value


def _gh_api(path: str) -> dict[str, Any]:
    return _json_command(["gh", "api", path])


def _asc(args: list[str]) -> dict[str, Any]:
    return _json_command(["asc", *args, "--output", "json"])


def _attrs(item: dict[str, Any]) -> dict[str, Any]:
    return item.get("attributes", item)


def _data(value: dict[str, Any]) -> list[dict[str, Any]]:
    data = value.get("data", [])
    if isinstance(data, dict):
        return [data]
    return data if isinstance(data, list) else []


def _resolve_version(version: str) -> dict[str, Any]:
    rows = [item for item in _data(_asc(["versions", "list", "--app", APP_ID, "--platform", "IOS",
                                         "--version", version]))
            if _attrs(item).get("platform") == "IOS" and _attrs(item).get("versionString") == version]
    if len(rows) != 1:
        _fail(f"expected exactly one official iOS version {version}, found {len(rows)}")
    row = rows[0]
    return {"id": row.get("id"), **_attrs(row)}


def _resolve_build(version: str, build_number: str) -> dict[str, Any]:
    rows = _data(_asc(["builds", "list", "--app", APP_ID, "--platform", "IOS", "--version", version,
                       "--build-number", build_number, "--limit", "10"]))
    if len(rows) != 1:
        _fail(f"expected exactly one official build {version} ({build_number}), found {len(rows)}")
    row = rows[0]
    attrs = _attrs(row)
    if attrs.get("version") != build_number or attrs.get("processingState") != "VALID":
        _fail("the selected build is not VALID")
    if attrs.get("buildAudienceType") != "APP_STORE_ELIGIBLE" or attrs.get("expired"):
        _fail("the selected build is not App Store eligible")
    return {"id": row.get("id"), **attrs}


def _attached_build(version_id: str) -> dict[str, Any]:
    value = _asc(["versions", "view", "--version-id", version_id, "--include-build"])
    # `asc` normally returns the App Store Connect JSON:API envelope. Keep the
    # old flattened response as a compatibility fallback for older CLI builds.
    if isinstance(value.get("data"), dict):
        version_row = value["data"]
        relationship = ((version_row.get("relationships") or {}).get("build") or {}).get("data")
        if isinstance(relationship, dict):
            build_id = relationship.get("id")
            for item in value.get("included", []):
                if isinstance(item, dict) and item.get("type") == relationship.get("type") and item.get("id") == build_id:
                    attrs = _attrs(item)
                    return {"buildId": build_id, "buildVersion": attrs.get("version") or attrs.get("buildNumber")}
            return {"buildId": build_id, "buildVersion": None}
        return {"buildId": None, "buildVersion": None}
    return {key: value.get(key) for key in ("buildId", "buildVersion")}


def _validate(version_id: str) -> None:
    _asc(["validate", "--app", APP_ID, "--version-id", version_id, "--platform", "IOS", "--strict"])


def _validate_release(version: str, version_id: str, build_id: str, build_number: str) -> None:
    """Re-read the approved release state without applying pre-submission checks.

    `asc validate` is a submission-readiness command. A version already in
    PENDING_DEVELOPER_RELEASE has passed that gate, so strict validation would
    ask Apple to validate the wrong lifecycle state. Re-reading the version and
    JSON:API build relationship here catches a state or attachment race before
    the release mutation.
    """
    row = _resolve_version(version)
    if row.get("id") != version_id or row.get("appVersionState") != "PENDING_DEVELOPER_RELEASE":
        _fail("the App Store version is no longer pending developer release")
    if row.get("releaseType") != "MANUAL":
        _fail("the App Store version no longer uses MANUAL release type")
    attached = _attached_build(version_id)
    if attached.get("buildId") != build_id or attached.get("buildVersion") != build_number:
        _fail("the pending release no longer has the verified build attached")


def _confirm(operation: str, confirm: str) -> None:
    want = {"submit": "SUBMIT", "release": "RELEASE"}.get(operation)
    if want and confirm != want:
        _fail(f"{operation} requires confirm={want}")
    if not want and confirm != "PREVIEW":
        _fail(f"{operation} requires confirm=PREVIEW")


def promote(*, operation: str, upload_run: str, manifest: Path, source_sha: str, version: str,
            build_number: str, confirm: str) -> str:
    if operation not in {"submit-preview", "submit", "release-preview", "release"}:
        _fail(f"unsupported operation {operation!r}")
    if not SHA_RE.fullmatch(source_sha) or not VERSION_RE.fullmatch(version) or not BUILD_RE.fullmatch(build_number):
        _fail("source_sha, version, or build_number has the wrong format")
    try:
        run_id = int(upload_run)
        if run_id <= 0:
            raise ValueError
    except ValueError:
        _fail("upload_run must be a positive integer")

    verify_manifest(manifest, source_sha, version, build_number)
    repository = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
    run = _gh_api(f"repos/{repository}/actions/runs/{run_id}")
    jobs_response = _gh_api(f"repos/{repository}/actions/runs/{run_id}/jobs?per_page=100")
    jobs = jobs_response.get("jobs", [])
    if not isinstance(jobs, list):
        _fail("GitHub upload-run jobs response is not a list")
    verify_upload_run(run, jobs, source_sha=source_sha, version=version, build_number=build_number)

    app = _json_command(["asc", "apps", "view", "--id", APP_ID, "--output", "json"])
    app_attrs = _attrs(app.get("data", app))
    if app_attrs.get("name") != APP_NAME or app_attrs.get("bundleId") != BUNDLE_ID:
        _fail("the configured App Store app is not the official cmux record")

    version_row = _resolve_version(version)
    if version_row.get("releaseType") != "MANUAL":
        _fail("the official App Store version must use MANUAL release type")
    build = _resolve_build(version, build_number)
    attached = _attached_build(version_row["id"])
    is_submit = operation.startswith("submit")
    if is_submit:
        if version_row.get("appVersionState") not in {"PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW"}:
            _fail(f"version is not awaiting submission: {version_row.get('appVersionState')}")
        if attached.get("buildId") and attached["buildId"] != build["id"]:
            _fail("the App Store version already has a different build attached")
        _confirm("submit-preview" if operation == "submit-preview" else "submit", confirm)
        if operation == "submit-preview":
            _asc(["review", "submit", "--app", APP_ID, "--version-id", version_row["id"], "--build-id", build["id"],
                  "--platform", "IOS", "--dry-run"])
            return f"submit preview: {version} ({build_number}) from {source_sha}"
        _command(["asc", "versions", "attach-build", "--version-id", version_row["id"], "--build-id", build["id"]])
        _validate(version_row["id"])
        _asc(["review", "submit", "--app", APP_ID, "--version-id", version_row["id"], "--build-id", build["id"],
              "--platform", "IOS", "--confirm"])
        return f"submitted for App Review: {version} ({build_number}) from {source_sha}"

    if version_row.get("appVersionState") != "PENDING_DEVELOPER_RELEASE":
        _fail(f"version is not PENDING_DEVELOPER_RELEASE: {version_row.get('appVersionState')}")
    if attached.get("buildId") != build["id"] or attached.get("buildVersion") != build_number:
        _fail("the pending release does not have the verified build attached")
    _confirm("release-preview" if operation == "release-preview" else "release", confirm)
    _validate_release(version, version_row["id"], build["id"], build_number)
    if operation == "release-preview":
        return f"release preview: {version} ({build_number}) from {source_sha}"
    _asc(["versions", "release", "--version-id", version_row["id"], "--confirm"])
    return f"released: {version} ({build_number}) from {source_sha}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--operation", required=True)
    parser.add_argument("--upload-run", required=True)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-number", required=True)
    parser.add_argument("--confirm", required=True)
    args = parser.parse_args(argv)
    try:
        print(promote(operation=args.operation, upload_run=args.upload_run, manifest=args.manifest,
                      source_sha=args.source_sha, version=args.version, build_number=args.build_number,
                      confirm=args.confirm))
    except PromotionError as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
