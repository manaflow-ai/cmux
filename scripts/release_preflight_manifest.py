#!/usr/bin/env python3
"""Read-only <5 s pre-flight manifest verifier for Release and RC builds.

Runs on a Linux/control runner BEFORE reserving any Mac to inspect a pinned commit's:
  1. Unstripped universal Ghostty CLI helper cache/artifact availability & input-key match
  2. Universal cmux-tui companion slices (arm64 + x86_64) availability
  3. Reusable compiled ARM64 / Intel app slice availability (index + verified Nightly ARM
     handoff fallback when the index is missing, refusing expired/stale or signed-channel
     artifacts for unsigned compile reuse)

This verifier is strictly read-only: it never downloads multi-hundred-MB archives, builds,
signs, dispatches, or reserves a Mac. Output is a machine-readable JSON manifest and a
one-screen summary (`ready` / `building` / `missing` + exact reason and thin-slice build plan).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable

SCHEMA = "cmux-release-preflight-manifest/v1"
DEFAULT_REPO = "manaflow-ai/cmux"
DEFAULT_TUI_BASE = "https://files.cmux.com/cmux-tui"
DEFAULT_BUDGET_SECONDS = 4.5

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
DIGEST_RE = re.compile(r"^sha256:([0-9a-f]{64})$")

GHOSTTY_KEY_SCHEMA = "ghostty-cli-helper-reuse-v1"
GHOSTTY_INPUT_FILES = (
    "scripts/build-ghostty-cli-helper.sh",
    "scripts/ghostty-zig-version.sh",
)
STRIPPED_GHOSTTY_ARTIFACT = "cmux-nightly-ghostty-cli-helper"
UNSTRIPPED_GHOSTTY_PREFIXES = (
    "cmux-rc-ghostty-cli-helper-unstripped",
    "cmux-ghostty-cli-helper-unstripped",
)

VARIANTS_TO_ARCHS = {
    "universal": ("arm64", "x86_64"),
    "split": ("arm64", "x86_64"),
    "arm64": ("arm64",),
    "x86_64": ("x86_64",),
}
ARCH_TO_RUST_TARGET = {
    "arm64": "aarch64-apple-darwin",
    "x86_64": "x86_64-apple-darwin",
}
TUI_SHIPPED_COMPANIONS = (
    "cmux-tui",
    "cmux-tui-app-host",
    "cmux-tui-cloud-server",
    "cmux-tui-browser-host",
    "cmux-tui-host",
    "cmux-tui-holder",
    "cmux-tui-agent-screen-detection",
)

ARM64_INDEX_PREFIX = "cmux-nightly-arm64-product-"
ARM64_HANDOFF_PREFIX = "cmux-nightly-prebuilt-app-"
X86_64_INDEX_PREFIXES = (
    "cmux-rc-x86_64-product-",
    "cmux-nightly-x86_64-product-",
    "cmux-rc-prebuilt-app-x86_64-",
)
SIGNED_CHANNEL_PREFIXES = (
    "cmux-nightly-variant-",
    "cmux-nightly-next-macos",
    "cmux-rc-macos",
)

TRUSTED_NIGHTLY_WORKFLOW = ".github/workflows/nightly.yml"
TRUSTED_RELEASE_WORKFLOW = ".github/workflows/release.yml"
TRUSTED_TUI_WORKFLOW = ".github/workflows/cmux-tui-artifacts.yml"
ACTIVE_STATUSES = frozenset({"queued", "in_progress", "waiting", "pending", "requested"})

STATUS_ORDER = {"ready": 0, "building": 1, "missing": 2}


def parse_iso_utc(raw: str | None) -> dt.datetime | None:
    if not raw or not isinstance(raw, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def artifact_expired(artifact: dict[str, Any], now: dt.datetime) -> bool:
    if artifact.get("expired") is True:
        return True
    exp = parse_iso_utc(artifact.get("expires_at"))
    return exp is not None and exp <= now


def valid_artifact_digest(artifact: dict[str, Any]) -> bool:
    digest = artifact.get("digest")
    if isinstance(digest, str) and DIGEST_RE.fullmatch(digest.lower()):
        return True
    sha = artifact.get("sha256")
    return isinstance(sha, str) and bool(SHA64_RE.fullmatch(sha.lower()))


def compute_ghostty_input_key(tree_ids: dict[str, tuple[str, str]], archs: tuple[str, ...]) -> str:
    """Compute the deterministic Ghostty CLI helper input key from git object IDs."""
    required = ("ghostty", *GHOSTTY_INPUT_FILES)
    lines = [GHOSTTY_KEY_SCHEMA, f"archs={','.join(sorted(archs))}"]
    for path in required:
        entry = tree_ids.get(path)
        if not entry or not entry[0] or not entry[1]:
            raise ValueError(f"missing Ghostty helper input {path!r}")
        lines.append(f"{path}={entry[0]}:{entry[1]}")
    payload = "\n".join(lines).encode("utf-8") + b"\n"
    return hashlib.sha256(payload).hexdigest()


def git_tree_ids_local(sha: str, paths: tuple[str, ...], cwd: str | Path | None = None,
                       timeout: float = 1.5) -> dict[str, tuple[str, str]] | None:
    """Read git object types and IDs for `paths` at `sha` without network calls."""
    try:
        proc = subprocess.run(
            ["git", "ls-tree", "-z", sha, "--", *paths],
            cwd=str(cwd) if cwd else None,
            capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=timeout,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0 or not proc.stdout:
        return None
    found: dict[str, tuple[str, str]] = {}
    for rec in proc.stdout.split("\0"):
        if not rec or "\t" not in rec:
            continue
        meta, path = rec.split("\t", 1)
        parts = meta.split()
        if len(parts) >= 3:
            found[path] = (parts[1], parts[2])
    return found if all(p in found for p in paths) else None


def resolve_ghostty_tree_ids(sha: str, repo: str, gh_get: Callable[[str], Any],
                             git_cwd: str | Path | None = None) -> dict[str, tuple[str, str]] | None:
    paths = ("ghostty", *GHOSTTY_INPUT_FILES)
    local = git_tree_ids_local(sha, paths, cwd=git_cwd)
    if local is not None:
        return local
    found: dict[str, tuple[str, str]] = {}
    for path in paths:
        try:
            data = gh_get(f"repos/{repo}/contents/{urllib.parse.quote(path)}?ref={sha}")
        except Exception:  # noqa: BLE001
            return None
        if not isinstance(data, dict) or not data.get("sha"):
            return None
        kind = "commit" if data.get("type") == "submodule" else "blob"
        found[path] = (kind, str(data["sha"]))
    return found


def make_gh_getter(token: str | None = None, timeout: float = 2.5) -> Callable[[str], Any]:
    """Read-only GitHub REST API getter with strict per-request timeout."""
    tok = token if token is not None else (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "")

    def get(path: str) -> Any:
        rel = path.lstrip("/")
        if tok:
            url = path if path.startswith("https://") else f"https://api.github.com/{rel}"
            headers = {
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "cmux-release-preflight-manifest",
                "Authorization": f"Bearer {tok}",
            }
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
                return json.loads(resp.read().decode("utf-8"))
        # Without an explicit token env var, prefer authenticated `gh api` when available.
        try:
            proc = subprocess.run(
                ["gh", "api", rel],
                capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=timeout,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                return json.loads(proc.stdout)
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
        url = path if path.startswith("https://") else f"https://api.github.com/{rel}"
        req = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-release-preflight-manifest",
        })
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
            return json.loads(resp.read().decode("utf-8"))

    return get


def make_http_json_getter(timeout: float = 2.0) -> Callable[[str], tuple[int, Any]]:
    """Read-only JSON HTTP getter returning (status_code, parsed_json_or_none)."""
    def get(url: str) -> tuple[int, Any]:
        req = urllib.request.Request(url, headers={"User-Agent": "cmux-release-preflight-manifest"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            return int(err.code), None
        except (OSError, ValueError):
            return 0, None

    return get


def _active_runs(runs: list[dict[str, Any]], *, sha: str, workflows: tuple[str, ...]) -> list[dict[str, Any]]:
    sha_l = sha.lower()
    matched = []
    for run in runs:
        if run.get("status") not in ACTIVE_STATUSES:
            continue
        if run.get("path") not in workflows:
            continue
        if (run.get("head_sha") or "").lower() != sha_l:
            continue
        matched.append(run)
    return matched


def check_ghostty_helper(
    *,
    sha: str,
    repo: str,
    archs: tuple[str, ...],
    now: dt.datetime,
    gh_get: Callable[[str], Any],
    require_unstripped: bool = True,
    explicit_key: str = "",
    staged_seed: dict[str, Any] | None = None,
    git_cwd: str | Path | None = None,
) -> dict[str, Any]:
    """Verify unstripped universal Ghostty CLI helper cache/artifact & input-key match."""
    input_key = explicit_key.strip().lower()
    if not input_key:
        tree_ids = resolve_ghostty_tree_ids(sha, repo, gh_get, git_cwd=git_cwd)
        if tree_ids is None:
            return {
                "status": "missing",
                "input_key": "",
                "stripped": None,
                "archs": list(archs),
                "reason": f"could not compute Ghostty helper input key for {sha[:12]}",
                "artifact_id": None,
                "run_id": None,
            }
        input_key = compute_ghostty_input_key(tree_ids, archs)

    # 1. Check staged unstripped RC helper seed metadata when supplied (aligned with cmux#85054).
    if staged_seed is not None:
        seed_key = str(staged_seed.get("input_key") or "").strip().lower()
        seed_stripped = bool(staged_seed.get("stripped", False))
        seed_archs = tuple(sorted(str(a) for a in (staged_seed.get("archs") or ())))
        seed_digest = str(staged_seed.get("binary_sha256") or "").strip().lower()
        seed_exp = artifact_expired(staged_seed, now)
        if seed_exp:
            seed_problem = "staged Ghostty helper seed is expired"
        elif seed_key != input_key:
            seed_problem = f"staged Ghostty helper key mismatch (got {seed_key[:12] or 'none'}, want {input_key[:12]})"
        elif require_unstripped and seed_stripped:
            seed_problem = "staged Ghostty helper is stripped; Release requires unstripped universal helper"
        elif tuple(sorted(archs)) != seed_archs:
            seed_problem = f"staged Ghostty helper archs {list(seed_archs)} do not match required {list(archs)}"
        elif not SHA64_RE.fullmatch(seed_digest):
            seed_problem = "staged Ghostty helper missing valid binary_sha256"
        else:
            return {
                "status": "ready",
                "input_key": input_key,
                "stripped": seed_stripped,
                "archs": list(seed_archs),
                "source": "staged-rc-seed",
                "reason": f"unstripped universal Ghostty helper seed verified (key {input_key[:12]})",
                "artifact_id": staged_seed.get("artifact_id"),
                "run_id": staged_seed.get("run_id"),
            }
    else:
        seed_problem = ""

    # 2. Check GitHub Actions artifacts for an unexpired unstripped universal helper matching key.
    try:
        art_resp = gh_get(f"repos/{repo}/actions/artifacts?per_page=100")
        artifacts = art_resp.get("artifacts") or []
    except Exception as err:  # noqa: BLE001
        return {
            "status": "missing",
            "input_key": input_key,
            "stripped": None,
            "archs": list(archs),
            "reason": f"could not query artifacts for Ghostty helper ({err!r})",
            "artifact_id": None,
            "run_id": None,
        }

    stripped_seen: dict[str, Any] | None = None
    expired_seen: dict[str, Any] | None = None
    key_mismatch_seen: str = ""

    for art in artifacts:
        name = str(art.get("name") or "")
        wf_run = art.get("workflow_run") or {}
        if wf_run.get("repository_id") and wf_run.get("head_repository_id"):
            if wf_run["repository_id"] != wf_run["head_repository_id"]:
                continue

        if any(name.startswith(prefix) for prefix in UNSTRIPPED_GHOSTTY_PREFIXES):
            if artifact_expired(art, now):
                expired_seen = expired_seen or art
                continue
            if not valid_artifact_digest(art):
                continue
            # Artifact name may embed the exact input key suffix (`...-<key>` or `...-<key[:12]}>`).
            suffix = ""
            for prefix in UNSTRIPPED_GHOSTTY_PREFIXES:
                if name.startswith(prefix + "-"):
                    suffix = name[len(prefix) + 1:].lower()
                    break
            key_ok = (suffix == input_key) or (len(suffix) >= 12 and input_key.startswith(suffix))
            sha_ok = (wf_run.get("head_sha") or "").lower() == sha.lower()
            if suffix and not key_ok:
                key_mismatch_seen = suffix[:12]
                continue
            if key_ok or (not suffix and sha_ok):
                return {
                    "status": "ready",
                    "input_key": input_key,
                    "stripped": False,
                    "archs": list(archs),
                    "source": "github-artifact",
                    "artifact_name": name,
                    "artifact_id": art.get("id"),
                    "run_id": wf_run.get("id"),
                    "reason": f"unstripped universal Ghostty helper artifact {name} verified (id {art.get('id')})",
                }
        elif name == STRIPPED_GHOSTTY_ARTIFACT and not artifact_expired(art, now):
            if (wf_run.get("head_sha") or "").lower() == sha.lower():
                stripped_seen = stripped_seen or art

    # 3. Check whether a workflow run is actively building the Ghostty helper for this commit.
    try:
        runs_resp = gh_get(f"repos/{repo}/actions/runs?head_sha={sha}&per_page=20")
        runs = runs_resp.get("workflow_runs") or []
    except Exception:  # noqa: BLE001
        runs = []
    active = _active_runs(runs, sha=sha, workflows=(TRUSTED_NIGHTLY_WORKFLOW, TRUSTED_RELEASE_WORKFLOW))
    if active:
        run_id = active[0].get("id")
        return {
            "status": "building",
            "input_key": input_key,
            "stripped": False if require_unstripped else None,
            "archs": list(archs),
            "artifact_id": None,
            "run_id": run_id,
            "reason": f"Ghostty helper build in progress in run {run_id} for {sha[:12]}",
        }

    # 4. Report exact miss reason (never confusing stripped nightly helper with unstripped Release helper).
    if seed_problem:
        reason = seed_problem
    elif stripped_seen is not None and require_unstripped:
        reason = (
            f"only stripped {STRIPPED_GHOSTTY_ARTIFACT} (id {stripped_seen.get('id')}) exists; "
            "Release requires unstripped universal Ghostty helper"
        )
    elif key_mismatch_seen:
        reason = (
            f"unstripped Ghostty helper key mismatch (found {key_mismatch_seen}, want {input_key[:12]})"
        )
    elif expired_seen is not None:
        reason = f"unstripped Ghostty helper artifact {expired_seen.get('name')} is expired"
    else:
        reason = f"no unexpired unstripped universal Ghostty helper for input key {input_key[:12]}"

    return {
        "status": "missing",
        "input_key": input_key,
        "stripped": True if stripped_seen is not None else None,
        "archs": list(archs),
        "artifact_id": None,
        "run_id": None,
        "reason": reason,
    }


def _manifest_sha256_for(manifest: dict[str, Any], asset_name: str) -> str:
    """Extract a validated 64-hex SHA-256 from either flat or nested cmux-tui manifest layouts."""
    candidates = [
        manifest.get("binaries", {}).get(asset_name) if isinstance(manifest.get("binaries"), dict) else None,
        manifest.get("artifacts", {}).get(asset_name) if isinstance(manifest.get("artifacts"), dict) else None,
        manifest.get("files", {}).get(asset_name) if isinstance(manifest.get("files"), dict) else None,
        manifest.get(asset_name),
    ]
    for entry in candidates:
        if isinstance(entry, str) and SHA64_RE.fullmatch(entry.strip().lower()):
            return entry.strip().lower()
        if isinstance(entry, dict):
            raw = str(entry.get("sha256") or "").strip().lower()
            if SHA64_RE.fullmatch(raw):
                return raw
    return ""


def check_tui_companions(
    *,
    sha: str,
    repo: str,
    archs: tuple[str, ...],
    gh_get: Callable[[str], Any],
    http_get_json: Callable[[str], tuple[int, Any]],
    tui_base: str = DEFAULT_TUI_BASE,
    explicit_tree_key: str = "",
) -> dict[str, Any]:
    """Verify universal cmux-tui companion slices (arm64 + x86_64) for the pinned commit."""
    base = tui_base.rstrip("/")
    tree_key = explicit_tree_key.strip().lower()
    published_commit = ""
    manifest: dict[str, Any] = {}
    universal_meta: dict[str, Any] = {}

    # 1. Read commit -> tree marker when tree_key is not explicitly provided.
    if not tree_key:
        code, marker = http_get_json(f"{base}/tree-commits/{sha}.json")
        if code == 200 and isinstance(marker, dict):
            mk = str(marker.get("key") or "").strip().lower()
            pb = str(marker.get("publishedBy") or "").strip().lower()
            if SHA40_RE.fullmatch(mk):
                tree_key = mk
            if SHA40_RE.fullmatch(pb):
                published_commit = pb

    # 2. Read tree/<key>/source.json and tree/<key>/universal.json if we have a tree key.
    if tree_key:
        if not published_commit:
            code, src = http_get_json(f"{base}/tree/{tree_key}/source.json")
            if code == 200 and isinstance(src, dict):
                cand = str(src.get("commit") or "").strip().lower()
                if SHA40_RE.fullmatch(cand):
                    published_commit = cand
        code_u, umeta = http_get_json(f"{base}/tree/{tree_key}/universal.json")
        if code_u == 200 and isinstance(umeta, dict):
            universal_meta = umeta

    # 3. Read publishing commit's manifest.json (and supplemental universal manifest if distinct).
    manifests: list[dict[str, Any]] = []
    if published_commit:
        code_m, m = http_get_json(f"{base}/{published_commit}/manifest.json")
        if code_m == 200 and isinstance(m, dict):
            manifest = m
            manifests.append(m)
    uni_commit = str(universal_meta.get("commit") or "").strip().lower()
    if SHA40_RE.fullmatch(uni_commit) and uni_commit != published_commit:
        code_um, um = http_get_json(f"{base}/{uni_commit}/manifest.json")
        if code_um == 200 and isinstance(um, dict):
            manifests.append(um)
    if universal_meta:
        manifests.append(universal_meta)

    # 4. Evaluate each requested architecture slice and its full companion set.
    per_arch: dict[str, dict[str, Any]] = {}
    any_missing = False
    for arch in archs:
        target = ARCH_TO_RUST_TARGET[arch]
        missing_assets: list[str] = []
        verified_assets: list[str] = []
        for comp in TUI_SHIPPED_COMPANIONS:
            asset = f"{comp}-{target}"
            digest = ""
            for m in manifests:
                digest = _manifest_sha256_for(m, asset)
                if digest:
                    break
            if digest:
                verified_assets.append(asset)
            else:
                missing_assets.append(asset)
        if not missing_assets:
            per_arch[arch] = {
                "status": "ready",
                "target": target,
                "verified_count": len(verified_assets),
                "required_count": len(TUI_SHIPPED_COMPANIONS),
                "missing_companions": [],
                "reason": f"cmux-tui + {len(verified_assets) - 1}/{len(TUI_SHIPPED_COMPANIONS) - 1} companions verified ({target})",
            }
        else:
            any_missing = True
            per_arch[arch] = {
                "status": "missing",
                "target": target,
                "verified_count": len(verified_assets),
                "required_count": len(TUI_SHIPPED_COMPANIONS),
                "missing_companions": missing_assets,
                "reason": (
                    f"missing {len(missing_assets)}/{len(TUI_SHIPPED_COMPANIONS)} {target} assets: "
                    + ", ".join(missing_assets[:3])
                    + (" ..." if len(missing_assets) > 3 else "")
                ),
            }

    # 5. If any slice is missing, check active cmux-tui-artifacts.yml runs to distinguish `building` vs `missing`.
    active_run_id = None
    if any_missing:
        try:
            runs_resp = gh_get(f"repos/{repo}/actions/runs?head_sha={sha}&per_page=20")
            runs = runs_resp.get("workflow_runs") or []
        except Exception:  # noqa: BLE001
            runs = []
        active = _active_runs(runs, sha=sha, workflows=(TRUSTED_TUI_WORKFLOW,))
        if active:
            active_run_id = active[0].get("id")
            for arch, info in per_arch.items():
                if info["status"] == "missing":
                    info["status"] = "building"
                    info["run_id"] = active_run_id
                    info["reason"] = (
                        f"cmux-tui-artifacts run {active_run_id} in progress "
                        f"({len(info['missing_companions'])} {info['target']} asset(s) pending)"
                    )

    statuses = [info["status"] for info in per_arch.values()]
    if "missing" in statuses:
        overall = "missing"
    elif "building" in statuses:
        overall = "building"
    else:
        overall = "ready"

    summary_reasons = [f"{a}: {per_arch[a]['reason']}" for a in archs if per_arch[a]["status"] != "ready"]
    overall_reason = (
        f"all required TUI slices verified ({', '.join(archs)})"
        if not summary_reasons
        else "; ".join(summary_reasons)
    )
    return {
        "status": overall,
        "tree_key": tree_key,
        "published_commit": published_commit,
        "run_id": active_run_id,
        "slices": per_arch,
        "reason": overall_reason,
    }


def _check_arm64_app_slice(
    *,
    sha: str,
    repo: str,
    product_key: str,
    now: dt.datetime,
    artifacts: list[dict[str, Any]],
    runs: list[dict[str, Any]],
) -> dict[str, Any]:
    """Check reusable compiled ARM64 app slice: index first, then verified Nightly ARM handoff fallback."""
    sha_l = sha.lower()
    key_l = product_key.strip().lower()
    stale_reasons: list[str] = []

    # Build lookup of completed successful nightly.yml push runs on nightly-next for exact sha.
    verified_runs: dict[int, dict[str, Any]] = {}
    for run in runs:
        if (
            run.get("path") == TRUSTED_NIGHTLY_WORKFLOW
            and run.get("event") == "push"
            and run.get("head_branch") == "nightly-next"
            and (run.get("head_sha") or "").lower() == sha_l
            and run.get("status") == "completed"
            and run.get("conclusion") == "success"
        ):
            verified_runs[int(run["id"])] = run

    # 1. Primary index: cmux-nightly-arm64-product-<product_key>
    if key_l:
        want_index = ARM64_INDEX_PREFIX + key_l
        for art in artifacts:
            if art.get("name") != want_index:
                continue
            wf_run = art.get("workflow_run") or {}
            if artifact_expired(art, now):
                stale_reasons.append(f"arm64 product index {want_index} is expired")
                continue
            if wf_run.get("head_branch") != "nightly-next":
                stale_reasons.append(f"arm64 product index from untrusted branch {wf_run.get('head_branch')!r}")
                continue
            if not valid_artifact_digest(art):
                stale_reasons.append(f"arm64 product index {want_index} lacks sha256 digest")
                continue
            return {
                "status": "ready",
                "arch": "arm64",
                "stage": "unsigned-compile",
                "source": "arm64-product-index",
                "artifact_name": want_index,
                "artifact_id": art.get("id"),
                "run_id": wf_run.get("id"),
                "product_key": key_l,
                "reason": f"verified arm64 product index {want_index} (id {art.get('id')})",
            }

    # 2. Direct Nightly ARM handoff fallback when index is absent (cmux-infra#9140).
    for art in artifacts:
        name = str(art.get("name") or "")
        if not name.startswith(ARM64_HANDOFF_PREFIX):
            continue
        wf_run = art.get("workflow_run") or {}
        run_id = wf_run.get("id")
        if run_id is None:
            continue
        if (wf_run.get("head_sha") or "").lower() != sha_l:
            continue
        if wf_run.get("head_branch") != "nightly-next":
            stale_reasons.append(f"arm64 handoff {name} is from branch {wf_run.get('head_branch')!r}, not nightly-next")
            continue
        if artifact_expired(art, now):
            stale_reasons.append(f"arm64 handoff {name} (run {run_id}) is expired")
            continue
        if not valid_artifact_digest(art):
            stale_reasons.append(f"arm64 handoff {name} lacks sha256 digest")
            continue
        if runs and int(run_id) not in verified_runs:
            stale_reasons.append(f"arm64 handoff {name} run {run_id} is not a completed green nightly-next push")
            continue
        return {
            "status": "ready",
            "arch": "arm64",
            "stage": "unsigned-compile",
            "source": "nightly-arm64-handoff-fallback",
            "artifact_name": name,
            "artifact_id": art.get("id"),
            "run_id": run_id,
            "product_key": key_l,
            "reason": f"verified Nightly ARM handoff {name} (run {run_id}, fallback with index absent)",
        }

    # 3. Refuse signed channel DMGs as unsigned compile slices (cmux-infra#9138).
    for art in artifacts:
        name = str(art.get("name") or "")
        wf_run = art.get("workflow_run") or {}
        if (
            any(name.startswith(p) for p in SIGNED_CHANNEL_PREFIXES)
            and "arm64" in name
            and (wf_run.get("head_sha") or "").lower() == sha_l
            and not artifact_expired(art, now)
        ):
            stale_reasons.append(
                f"found signed channel artifact {name} (id {art.get('id')}); "
                "signed channel artifacts cannot be reused as unsigned compile slices"
            )
            break

    # 4. Active Nightly build in flight for exact sha -> building.
    active = _active_runs(runs, sha=sha, workflows=(TRUSTED_NIGHTLY_WORKFLOW,))
    if active:
        run_id = active[0].get("id")
        return {
            "status": "building",
            "arch": "arm64",
            "stage": "unsigned-compile",
            "source": None,
            "artifact_id": None,
            "run_id": run_id,
            "product_key": key_l,
            "reason": f"Nightly ARM64 compile in progress in run {run_id} for {sha[:12]}",
        }

    return {
        "status": "missing",
        "arch": "arm64",
        "stage": "unsigned-compile",
        "source": None,
        "artifact_id": None,
        "run_id": None,
        "product_key": key_l,
        "reason": stale_reasons[0] if stale_reasons else f"no reusable unsigned ARM64 app slice for {sha[:12]}",
    }


def _check_x86_64_app_slice(
    *,
    sha: str,
    product_key: str,
    now: dt.datetime,
    artifacts: list[dict[str, Any]],
    runs: list[dict[str, Any]],
) -> dict[str, Any]:
    """Check reusable compiled Intel (x86_64) unsigned app slice availability."""
    sha_l = sha.lower()
    key_l = product_key.strip().lower()
    stale_reasons: list[str] = []

    for art in artifacts:
        name = str(art.get("name") or "")
        if not any(name.startswith(prefix) for prefix in X86_64_INDEX_PREFIXES):
            continue
        wf_run = art.get("workflow_run") or {}
        if artifact_expired(art, now):
            stale_reasons.append(f"x86_64 product {name} is expired")
            continue
        if not valid_artifact_digest(art):
            stale_reasons.append(f"x86_64 product {name} lacks sha256 digest")
            continue
        sha_ok = (wf_run.get("head_sha") or "").lower() == sha_l
        key_ok = bool(key_l and name.endswith(key_l))
        if not (sha_ok or key_ok):
            continue
        return {
            "status": "ready",
            "arch": "x86_64",
            "stage": "unsigned-compile",
            "source": "x86_64-product",
            "artifact_name": name,
            "artifact_id": art.get("id"),
            "run_id": wf_run.get("id"),
            "product_key": key_l,
            "reason": f"verified unsigned x86_64 app slice {name} (id {art.get('id')})",
        }

    # Refuse signed channel artifacts as unsigned compile slices (cmux-infra#9138).
    for art in artifacts:
        name = str(art.get("name") or "")
        wf_run = art.get("workflow_run") or {}
        if (
            any(name.startswith(p) for p in SIGNED_CHANNEL_PREFIXES)
            and "x86_64" in name
            and (wf_run.get("head_sha") or "").lower() == sha_l
            and not artifact_expired(art, now)
        ):
            stale_reasons.append(
                f"found signed channel artifact {name} (id {art.get('id')}); "
                "signed channel artifacts cannot be reused as unsigned compile slices"
            )
            break

    active = [
        r for r in _active_runs(runs, sha=sha, workflows=(TRUSTED_NIGHTLY_WORKFLOW, TRUSTED_RELEASE_WORKFLOW))
        if (r.get("head_branch") or "").startswith(("rc/", "rc-dry/")) or r.get("path") == TRUSTED_RELEASE_WORKFLOW
    ]
    if active:
        run_id = active[0].get("id")
        return {
            "status": "building",
            "arch": "x86_64",
            "stage": "unsigned-compile",
            "source": None,
            "artifact_id": None,
            "run_id": run_id,
            "product_key": key_l,
            "reason": f"Intel x86_64 compile in progress in run {run_id} for {sha[:12]}",
        }

    return {
        "status": "missing",
        "arch": "x86_64",
        "stage": "unsigned-compile",
        "source": None,
        "artifact_id": None,
        "run_id": None,
        "product_key": key_l,
        "reason": stale_reasons[0] if stale_reasons else f"no reusable unsigned x86_64 app slice for {sha[:12]}",
    }


def check_app_slices(
    *,
    sha: str,
    repo: str,
    archs: tuple[str, ...],
    now: dt.datetime,
    gh_get: Callable[[str], Any],
    product_key: str = "",
) -> dict[str, Any]:
    try:
        art_resp = gh_get(f"repos/{repo}/actions/artifacts?per_page=100")
        artifacts = art_resp.get("artifacts") or []
    except Exception as err:  # noqa: BLE001
        missing = {
            a: {
                "status": "missing", "arch": a, "stage": "unsigned-compile",
                "source": None, "artifact_id": None, "run_id": None,
                "product_key": product_key, "reason": f"could not query artifacts ({err!r})",
            }
            for a in archs
        }
        return {"status": "missing", "slices": missing, "reason": f"could not query artifacts ({err!r})"}

    try:
        runs_resp = gh_get(f"repos/{repo}/actions/runs?head_sha={sha}&per_page=30")
        runs = runs_resp.get("workflow_runs") or []
    except Exception:  # noqa: BLE001
        runs = []

    slices: dict[str, dict[str, Any]] = {}
    if "arm64" in archs:
        slices["arm64"] = _check_arm64_app_slice(
            sha=sha, repo=repo, product_key=product_key, now=now, artifacts=artifacts, runs=runs,
        )
    if "x86_64" in archs:
        slices["x86_64"] = _check_x86_64_app_slice(
            sha=sha, product_key=product_key, now=now, artifacts=artifacts, runs=runs,
        )

    statuses = [s["status"] for s in slices.values()]
    overall = "missing" if "missing" in statuses else ("building" if "building" in statuses else "ready")
    return {"status": overall, "slices": slices}


def recommend_plan(
    *,
    archs: tuple[str, ...],
    ghostty: dict[str, Any],
    tui: dict[str, Any],
    app_slices: dict[str, Any],
) -> tuple[str, str, list[str]]:
    """Compute (overall_status, recommended_action, mac_slices_needed)."""
    all_statuses = [ghostty["status"], tui["status"], app_slices["status"]]
    if "missing" in all_statuses:
        overall = "missing"
    elif "building" in all_statuses:
        overall = "building"
    else:
        overall = "ready"

    mac_needed: list[str] = []
    app_map = app_slices.get("slices") or {}
    for arch in archs:
        if (app_map.get(arch) or {}).get("status") != "ready":
            mac_needed.append(arch)
    if ghostty["status"] != "ready":
        mac_needed.append("ghostty-helper-universal" if len(archs) == 2 else f"ghostty-helper-{archs[0]}")

    if overall == "ready":
        return overall, "reuse_all_ready", []
    if overall == "building":
        return overall, "wait_for_building_inputs", mac_needed

    # Missing inputs: distinguish thin-slice build vs missing TUI/helper fail-fast.
    tui_missing = tui["status"] == "missing"
    arm_ready = (app_map.get("arm64") or {}).get("status") == "ready"
    x86_ready = (app_map.get("x86_64") or {}).get("status") == "ready"
    if tui_missing:
        return overall, "fail_fast_missing_tui_slices", mac_needed
    if len(archs) == 2 and arm_ready and not x86_ready:
        return overall, "compile_x86_64_thin_slice_only", mac_needed
    if len(archs) == 2 and x86_ready and not arm_ready:
        return overall, "compile_arm64_thin_slice_only", mac_needed
    if ghostty["status"] == "missing" and not any(a in mac_needed for a in archs):
        return overall, "build_unstripped_ghostty_helper_only", mac_needed
    return overall, "compile_full_universal" if len(archs) == 2 else f"compile_{archs[0]}_only", mac_needed


def verify_manifest(
    *,
    sha: str,
    repo: str = DEFAULT_REPO,
    variants: str = "universal",
    product_key: str = "",
    tui_tree_key: str = "",
    ghostty_key: str = "",
    require_unstripped_ghostty: bool = True,
    staged_ghostty_seed: dict[str, Any] | None = None,
    budget_seconds: float = DEFAULT_BUDGET_SECONDS,
    now: dt.datetime | None = None,
    gh_get: Callable[[str], Any] | None = None,
    http_get_json: Callable[[str], tuple[int, Any]] | None = None,
    tui_base: str = DEFAULT_TUI_BASE,
    git_cwd: str | Path | None = None,
) -> dict[str, Any]:
    """Run all three read-only pre-flight checks concurrently under `budget_seconds`."""
    sha_l = sha.strip().lower()
    if not SHA40_RE.fullmatch(sha_l):
        raise ValueError(f"sha must be 40 lowercase hex characters, got {sha!r}")
    if variants not in VARIANTS_TO_ARCHS:
        raise ValueError(f"variants must be one of {sorted(VARIANTS_TO_ARCHS)}, got {variants!r}")
    archs = VARIANTS_TO_ARCHS[variants]
    clock_now = now or dt.datetime.now(dt.timezone.utc)
    per_call_timeout = max(0.5, min(2.5, budget_seconds * 0.55))
    raw_gh_reader = gh_get or make_gh_getter(timeout=per_call_timeout)
    http_reader = http_get_json or make_http_json_getter(timeout=per_call_timeout)
    gh_cache: dict[str, tuple[bool, Any]] = {}
    gh_locks: dict[str, threading.Lock] = {}
    gh_meta_lock = threading.Lock()

    def gh_reader(path: str) -> Any:
        with gh_meta_lock:
            entry = gh_cache.get(path)
            if entry is not None:
                ok, val = entry
                if ok:
                    return val
                raise val
            lock = gh_locks.setdefault(path, threading.Lock())
        with lock:
            entry = gh_cache.get(path)
            if entry is not None:
                ok, val = entry
                if ok:
                    return val
                raise val
            try:
                val = raw_gh_reader(path)
            except Exception as exc:  # noqa: BLE001
                gh_cache[path] = (False, exc)
                raise
            gh_cache[path] = (True, val)
            return val

    started = time.monotonic()
    results: dict[str, Any] = {}
    with ThreadPoolExecutor(max_workers=3) as pool:
        futures = {
            pool.submit(
                check_ghostty_helper,
                sha=sha_l, repo=repo, archs=archs, now=clock_now, gh_get=gh_reader,
                require_unstripped=require_unstripped_ghostty, explicit_key=ghostty_key,
                staged_seed=staged_ghostty_seed, git_cwd=git_cwd,
            ): "ghostty_helper",
            pool.submit(
                check_tui_companions,
                sha=sha_l, repo=repo, archs=archs, gh_get=gh_reader,
                http_get_json=http_reader, tui_base=tui_base, explicit_tree_key=tui_tree_key,
            ): "tui_companions",
            pool.submit(
                check_app_slices,
                sha=sha_l, repo=repo, archs=archs, now=clock_now,
                gh_get=gh_reader, product_key=product_key,
            ): "app_slices",
        }
        try:
            for fut in as_completed(futures, timeout=budget_seconds):
                name = futures[fut]
                try:
                    results[name] = fut.result()
                except Exception as err:  # noqa: BLE001
                    results[name] = {"status": "missing", "reason": f"check error: {err!r}"}
        except TimeoutError:
            pass
        for fut, name in futures.items():
            if name not in results:
                fut.cancel()
                results[name] = {
                    "status": "missing",
                    "reason": f"pre-flight check timed out after {budget_seconds:g}s budget",
                }

    elapsed_ms = round((time.monotonic() - started) * 1000, 1)
    ghostty = results["ghostty_helper"]
    tui = results["tui_companions"]
    app_slices = results["app_slices"]
    if "slices" not in app_slices:
        app_slices = {
            "status": app_slices.get("status", "missing"),
            "slices": {a: {"status": "missing", "arch": a, "reason": app_slices.get("reason", "timeout")} for a in archs},
        }
    if "slices" not in tui:
        tui = {
            "status": tui.get("status", "missing"),
            "tree_key": tui_tree_key,
            "slices": {a: {"status": "missing", "target": ARCH_TO_RUST_TARGET[a], "reason": tui.get("reason", "timeout")} for a in archs},
        }

    overall, action, mac_needed = recommend_plan(
        archs=archs, ghostty=ghostty, tui=tui, app_slices=app_slices,
    )
    return {
        "schema": SCHEMA,
        "read_only": True,
        "repo": repo,
        "sha": sha_l,
        "variants": variants,
        "archs": list(archs),
        "checked_at": clock_now.isoformat().replace("+00:00", "Z"),
        "elapsed_ms": elapsed_ms,
        "budget_ms": round(budget_seconds * 1000, 1),
        "within_budget": elapsed_ms <= budget_seconds * 1000,
        "overall_status": overall,
        "recommended_action": action,
        "mac_slices_needed": mac_needed,
        "checks": {
            "ghostty_helper": ghostty,
            "tui_companions": tui,
            "app_slices": app_slices["slices"],
        },
    }


def format_summary(manifest: dict[str, Any]) -> str:
    """Render a compact one-screen human summary table."""
    checks = manifest["checks"]
    ghostty = checks["ghostty_helper"]
    tui = checks["tui_companions"]
    apps = checks["app_slices"]
    mac_str = ", ".join(manifest["mac_slices_needed"]) or "none"

    lines = [
        (
            f"Release/RC Pre-Flight Manifest  (sha={manifest['sha'][:12]}  variants={manifest['variants']}  "
            f"elapsed={manifest['elapsed_ms']} ms  [READ-ONLY, NO MAC])"
        ),
        (
            f"Overall: {manifest['overall_status'].upper()}  |  "
            f"Action: {manifest['recommended_action']}  |  Mac slices needed: {mac_str}"
        ),
        "-" * 104,
        f"{'INPUT':<26} {'STATUS':<10} {'KEY / REF':<18} REASON",
    ]
    g_ref = (ghostty.get("input_key") or "")[:12] or (f"run#{ghostty['run_id']}" if ghostty.get("run_id") else "-")
    lines.append(f"{'ghostty_helper':<26} {ghostty['status']:<10} {g_ref:<18} {ghostty.get('reason', '')}")

    t_ref = (tui.get("tree_key") or "")[:12] or "-"
    for arch in manifest["archs"]:
        s = (tui.get("slices") or {}).get(arch) or {"status": "missing", "reason": "absent"}
        lines.append(f"{f'tui_companions ({arch})':<26} {s['status']:<10} {t_ref:<18} {s.get('reason', '')}")

    for arch in manifest["archs"]:
        s = apps.get(arch) or {"status": "missing", "reason": "absent"}
        a_ref = f"run#{s['run_id']}" if s.get("run_id") else ((s.get("product_key") or "")[:12] or "-")
        lines.append(f"{f'app_slice ({arch})':<26} {s['status']:<10} {a_ref:<18} {s.get('reason', '')}")

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sha", default="", help="Pinned 40-hex commit SHA (or omit to read JSON request from stdin)")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub owner/repo (default {DEFAULT_REPO})")
    parser.add_argument("--variants", default="universal", choices=sorted(VARIANTS_TO_ARCHS))
    parser.add_argument("--product-key", default="", help="Optional identity-neutral app product key")
    parser.add_argument("--tui-tree-key", default="", help="Optional 40-hex cmux-tui tree key")
    parser.add_argument("--ghostty-key", default="", help="Optional Ghostty CLI helper input key")
    parser.add_argument("--allow-stripped-ghostty", action="store_true",
                        help="Allow stripped nightly Ghostty helper (default requires unstripped for Release)")
    parser.add_argument("--budget-seconds", type=float, default=DEFAULT_BUDGET_SECONDS,
                        help=f"Strict wall-clock budget in seconds (default {DEFAULT_BUDGET_SECONDS})")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Print machine-readable JSON only")
    parser.add_argument("--json-out", default="", help="Write machine-readable JSON manifest to this path")
    parser.add_argument("--fail-fast", action="store_true",
                        help="Exit 2 when any input is missing, 3 when building, 0 when all ready")
    args = parser.parse_args(argv)

    staged_seed = None
    sha = args.sha
    repo = args.repo
    variants = args.variants
    product_key = args.product_key
    tui_tree_key = args.tui_tree_key
    ghostty_key = args.ghostty_key
    require_unstripped = not args.allow_stripped_ghostty

    if not sha:
        raw = sys.stdin.read().strip()
        if not raw:
            parser.error("provide --sha <40-hex> or a JSON request on stdin")
        req = json.loads(raw)
        sha = str(req.get("sha") or req.get("source_sha") or "")
        repo = str(req.get("repo") or repo)
        variants = str(req.get("variants") or variants)
        product_key = str(req.get("product_key") or product_key)
        tui_tree_key = str(req.get("tui_tree_key") or tui_tree_key)
        ghostty_key = str(req.get("ghostty_key") or ghostty_key)
        staged_seed = req.get("staged_ghostty_seed")
        if "require_unstripped_ghostty" in req:
            require_unstripped = bool(req["require_unstripped_ghostty"])

    manifest = verify_manifest(
        sha=sha, repo=repo, variants=variants, product_key=product_key,
        tui_tree_key=tui_tree_key, ghostty_key=ghostty_key,
        require_unstripped_ghostty=require_unstripped, staged_ghostty_seed=staged_seed,
        budget_seconds=args.budget_seconds,
    )
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    if args.as_json:
        print(json.dumps(manifest, indent=2))
    else:
        print(format_summary(manifest))

    if args.fail_fast:
        if manifest["overall_status"] == "missing":
            return 2
        if manifest["overall_status"] == "building":
            return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
