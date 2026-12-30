#!/usr/bin/env python3
"""Fail-closed native-tree reuse check for nightly-golden-compile.yml.

When a push to feat-cmux-next only touches files that cannot affect the macOS
Release compile (`xcodebuild -scheme cmux -configuration Release` with
`CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1 CMUX_WEB_BUNDLES_OPTIONAL=1`),
we can safely reuse the verified golden compile at `refs/golden/compile` instead
of queuing a 12-core Mac runner for 15-30 minutes.

Every check is strictly fail-closed: any missing ref, non-ahead compare,
truncated diff, non-allowlisted path (including rename `previous_filename`),
non-green golden commit status, missing manifest artifact, or Xcode/SDK mismatch
returns `reuse=false` so the full Mac Release compile runs unchanged.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path
from typing import Any

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
XCODE_APP_VER_RE = re.compile(r"Xcode[_ ](\d+(?:\.\d+)+)")
XCODE_OUT_VER_RE = re.compile(r"^Xcode\s+(\d+(?:\.\d+)+)\b", re.MULTILINE)
SDK_MAJOR_RE = re.compile(r"^(\d+)(?:\.|$)")

# GitHub compare API caps `commits` at 250 and `files` at 300. Fail closed at
# or above these limits so truncated diffs can never slip past path checks.
MAX_COMPARE_COMMITS = 250
MAX_COMPARE_FILES = 299

# Paths explicitly denied even if they sit under an allowed prefix below:
# - webviews/src/ui/deviceGlyphKinds.json is read by DeviceGlyphGeneratorPlugin
#   (Packages/macOS/CmuxNext & Packages/Shared/CmuxDeviceHub SwiftPM plugins).
# - Core build/release workflows affect the compile recipe itself.
DENIED_EXACT_PATHS = frozenset({
    "webviews/src/ui/deviceGlyphKinds.json",
    ".github/workflows/nightly-golden-compile.yml",
    ".github/workflows/nightly.yml",
    ".github/workflows/cmux-next.yml",
    ".github/workflows/ci-macos.yml",
})

# Strictly audited prefixes that are NEVER inputs to:
#   scripts/ci/nightly-golden-compile.sh
#   (CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1 CMUX_WEB_BUNDLES_OPTIONAL=1
#    xcodebuild -scheme cmux -configuration Release)
# Notably EXCLUDED (verified inputs in cmux.xcodeproj/project.pbxproj or plugins):
# - web/ (web/data/model-catalog/snapshot.json)
# - backend/ (backend/catalog)
# - cmux-next-ios/ (bundle-mobile-host.sh inputPaths)
# - Packages/, Sources/, Native/, Resources/, cmux-tui/, schemas/, art/, config/, vendor/
# - cmux.xcodeproj/, scripts/ci/, scripts/cmux-next/ (except specific post-processing/tests)
ALLOWED_PREFIXES = (
    "images/cmux-vm/",
    "workers/cmux-vm/",
    "webviews/",
    "tests/",
    "scripts/measure/",
    "scripts/gallery-matrix/",
    "scripts/mobile-bench/",
    "scripts/ios-live/",
    "scripts/bench/",
    "scripts/cmux-next/tests/",
)

ALLOWED_EXACT_PATHS = frozenset({
    "scripts/cmux-next/flicker-check.py",
    "scripts/cmux-next/recording-shifts-report.py",
})

WORKFLOW_PREFIX = ".github/workflows/"


def is_non_macos_compile_path(path: str) -> bool:
    """Return True only if `path` is provably not an input to the golden macOS Release compile."""
    if not path or path.startswith("/") or ".." in Path(path).parts:
        return False
    if path in DENIED_EXACT_PATHS:
        return False
    if path in ALLOWED_EXACT_PATHS:
        return True
    if any(path.startswith(prefix) for prefix in ALLOWED_PREFIXES):
        return True
    if path.startswith(WORKFLOW_PREFIX) and path.endswith(".yml"):
        rest = path[len(WORKFLOW_PREFIX):]
        return bool(rest) and "/" not in rest
    return False


def parse_expected_xcode_version(xcode_app: str) -> str:
    """Extract e.g. '27.2' from '/Applications/Xcode_27.2.app'."""
    m = XCODE_APP_VER_RE.search(xcode_app or "")
    return m.group(1) if m else ""


def parse_manifest_xcode_version(xcode_text: str) -> str:
    """Extract e.g. '27.2' from 'Xcode 27.2\\nBuild version 27B52'."""
    m = XCODE_OUT_VER_RE.search(xcode_text or "")
    return m.group(1) if m else ""


def parse_sdk_major(sdk_text: str) -> str:
    """Extract e.g. '27' from '27.2'."""
    m = SDK_MAJOR_RE.match((sdk_text or "").strip())
    return m.group(1) if m else ""


def gh_json(endpoint: str, timeout: int = 30) -> Any:
    """Run a single-shot `gh api` GET and decode JSON; raise RuntimeError on any error."""
    try:
        proc = subprocess.run(
            ["gh", "api", endpoint],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"gh api {endpoint} failed: {exc}") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()[:1]
        msg = detail[0] if detail else f"exit {proc.returncode}"
        raise RuntimeError(f"gh api {endpoint}: {msg}")
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"gh api {endpoint}: invalid JSON") from exc


def download_manifest(repo: str, run_id: int, dest_dir: Path, timeout: int = 60) -> Path:
    """Download golden-release-manifest artifact for `run_id` into `dest_dir`."""
    try:
        proc = subprocess.run(
            [
                "gh", "run", "download", str(run_id),
                "-R", repo,
                "-n", "golden-release-manifest",
                "-D", str(dest_dir),
            ],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"gh run download {run_id} failed: {exc}") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()[:1]
        msg = detail[0] if detail else f"exit {proc.returncode}"
        raise RuntimeError(f"gh run download {run_id}: {msg}")
    manifest_path = dest_dir / "golden-release-manifest.json"
    if not manifest_path.is_file():
        raise RuntimeError(f"golden-release-manifest.json missing in run {run_id} artifact")
    return manifest_path


def evaluate_reuse(
    *,
    repo: str,
    build_sha: str,
    xcode_app: str,
    required_sdk_major: str,
    manifest_out: Path | None,
) -> dict[str, Any]:
    """Check whether `build_sha` can reuse `refs/golden/compile` with zero false hits."""
    sha = (build_sha or "").strip().lower()
    if not SHA_RE.match(sha):
        return {"reuse": False, "sha": sha, "reused_from": "", "reason": "invalid_build_sha"}

    expected_xcode = parse_expected_xcode_version(xcode_app)
    if not expected_xcode:
        return {"reuse": False, "sha": sha, "reused_from": "", "reason": "unparsed_xcode_pin"}

    sdk_major = (required_sdk_major or "").strip()
    if sdk_major and not sdk_major.isdigit():
        return {"reuse": False, "sha": sha, "reused_from": "", "reason": "invalid_sdk_major"}

    try:
        ref_doc = gh_json(f"repos/{repo}/git/ref/golden/compile")
    except RuntimeError as exc:
        return {"reuse": False, "sha": sha, "reused_from": "", "reason": f"golden_ref_unreadable: {exc}"}

    golden_sha = str(((ref_doc or {}).get("object") or {}).get("sha") or "").strip().lower()
    if not SHA_RE.match(golden_sha):
        return {"reuse": False, "sha": sha, "reused_from": "", "reason": "invalid_golden_sha"}
    if golden_sha == sha:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "same_as_golden_ref"}

    try:
        cmp_doc = gh_json(f"repos/{repo}/compare/{golden_sha}...{sha}")
    except RuntimeError as exc:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": f"compare_failed: {exc}"}

    if not isinstance(cmp_doc, dict) or cmp_doc.get("status") != "ahead":
        status = cmp_doc.get("status") if isinstance(cmp_doc, dict) else "invalid"
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": f"compare_not_ahead:{status}"}

    total_commits = cmp_doc.get("total_commits")
    if not isinstance(total_commits, int) or total_commits < 1 or total_commits > MAX_COMPARE_COMMITS:
        return {
            "reuse": False,
            "sha": sha,
            "reused_from": golden_sha,
            "reason": f"compare_commits_out_of_bounds:{total_commits}",
        }

    files = cmp_doc.get("files")
    if not isinstance(files, list) or len(files) == 0 or len(files) > MAX_COMPARE_FILES:
        count = len(files) if isinstance(files, list) else -1
        return {
            "reuse": False,
            "sha": sha,
            "reused_from": golden_sha,
            "reason": f"compare_files_out_of_bounds:{count}",
        }

    blocking: list[str] = []
    for entry in files:
        if not isinstance(entry, dict):
            return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "malformed_file_entry"}
        for key in ("filename", "previous_filename"):
            p = entry.get(key)
            if p is None:
                continue
            if not isinstance(p, str) or not is_non_macos_compile_path(p):
                blocking.append(str(p))
    if blocking:
        sample = ", ".join(blocking[:3])
        return {
            "reuse": False,
            "sha": sha,
            "reused_from": golden_sha,
            "reason": f"compile_input_changed:{sample}",
        }

    # Verify golden_sha itself carries a green nightly-golden/compile commit status.
    try:
        status_doc = gh_json(f"repos/{repo}/commits/{golden_sha}/status")
    except RuntimeError as exc:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": f"golden_status_unreadable: {exc}"}

    statuses = (status_doc or {}).get("statuses") if isinstance(status_doc, dict) else None
    golden_green = any(
        isinstance(s, dict)
        and s.get("context") == "nightly-golden/compile"
        and s.get("state") == "success"
        for s in (statuses or [])
    )
    if not golden_green:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_status_not_success"}

    # Verify golden_sha has a golden-release-manifest matching the current Xcode/SDK pin.
    try:
        runs_doc = gh_json(
            f"repos/{repo}/actions/workflows/nightly-golden-compile.yml/runs"
            f"?head_sha={golden_sha}&status=success&per_page=10"
        )
    except RuntimeError as exc:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": f"golden_runs_unreadable: {exc}"}

    runs = (runs_doc or {}).get("workflow_runs") if isinstance(runs_doc, dict) else None
    run_id = None
    for run in (runs or []):
        if isinstance(run, dict) and isinstance(run.get("id"), int) and run.get("conclusion") == "success":
            run_id = run["id"]
            break
    if run_id is None:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_manifest_run_missing"}

    try:
        with tempfile.TemporaryDirectory(prefix="golden-reuse-") as tmp:
            manifest_path = download_manifest(repo, run_id, Path(tmp))
            manifest_doc = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (RuntimeError, OSError, json.JSONDecodeError) as exc:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": f"golden_manifest_unreadable: {exc}"}

    if not isinstance(manifest_doc, dict) or manifest_doc.get("schema") != 1:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_manifest_bad_schema"}
    if str(manifest_doc.get("sha") or "").lower() != golden_sha:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_manifest_sha_mismatch"}
    manifest_files = manifest_doc.get("files")
    if not isinstance(manifest_files, dict) or len(manifest_files) == 0:
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_manifest_empty_files"}

    toolchain = manifest_doc.get("toolchain")
    if not isinstance(toolchain, dict):
        return {"reuse": False, "sha": sha, "reused_from": golden_sha, "reason": "golden_manifest_no_toolchain"}
    manifest_xcode = parse_manifest_xcode_version(str(toolchain.get("xcode") or ""))
    if manifest_xcode != expected_xcode:
        got_xcode = manifest_xcode or "unknown"
        return {
            "reuse": False,
            "sha": sha,
            "reused_from": golden_sha,
            "reason": f"xcode_mismatch:{got_xcode}!={expected_xcode}",
        }
    if sdk_major:
        manifest_sdk_major = parse_sdk_major(str(toolchain.get("sdk") or ""))
        if manifest_sdk_major != sdk_major:
            got_sdk = manifest_sdk_major or "unknown"
            return {
                "reuse": False,
                "sha": sha,
                "reused_from": golden_sha,
                "reason": f"sdk_major_mismatch:{got_sdk}!={sdk_major}",
            }

    if manifest_out is not None:
        restamped = dict(manifest_doc)
        restamped["sha"] = sha
        restamped["recipe"] = "nightly-golden-compile-reused"
        restamped["reused_from_sha"] = golden_sha
        restamped["origin_compile_sha"] = str(manifest_doc.get("origin_compile_sha") or golden_sha)
        manifest_out.parent.mkdir(parents=True, exist_ok=True)
        manifest_out.write_text(json.dumps(restamped, indent=1, sort_keys=True) + "\n", encoding="utf-8")

    return {
        "reuse": True,
        "sha": sha,
        "reused_from": golden_sha,
        "reason": f"non_macos_compile_paths_only ({len(files)} files, {total_commits} commits)",
    }


def _write_github_output(path: Path, result: dict[str, Any]) -> None:
    reuse_val = "true" if result["reuse"] else "false"
    sha_val = result["sha"]
    reused_from_val = result["reused_from"]
    reason_val = str(result["reason"]).replace("\n", " ")[:200]
    lines = [
        f"reuse={reuse_val}",
        f"sha={sha_val}",
        f"reused_from={reused_from_val}",
        f"reason={reason_val}",
    ]
    with path.open("a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    parser.add_argument("--sha", required=True)
    parser.add_argument("--xcode-app", default=os.environ.get("CMUX_CI_XCODE_APP", ""))
    parser.add_argument("--required-sdk-major", default=os.environ.get("CMUX_CI_REQUIRED_MACOS_SDK_MAJOR", ""))
    parser.add_argument("--manifest-out", default="")
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args(argv)

    manifest_out = Path(args.manifest_out) if args.manifest_out else None
    result = evaluate_reuse(
        repo=args.repo,
        build_sha=args.sha,
        xcode_app=args.xcode_app,
        required_sdk_major=args.required_sdk_major,
        manifest_out=manifest_out,
    )
    if args.github_output:
        _write_github_output(Path(args.github_output), result)
    status = "REUSE" if result["reuse"] else "COMPILE"
    sha_short = result["sha"][:12]
    golden_short = result["reused_from"][:12] or "none"
    reason = result["reason"]
    print(f"nightly-golden-reuse: {status} sha={sha_short} golden={golden_short} reason={reason}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
