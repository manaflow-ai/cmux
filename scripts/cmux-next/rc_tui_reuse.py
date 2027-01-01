#!/usr/bin/env python3
"""Reuse already-published arm64 + Linux cmux-tui artifacts on RC runs.

When an rc/* (or rc-dry/*) run of cmux-tui-artifacts.yml runs on a commit whose
cmux-tui tree was already published by feat-cmux-next / nightly-next, the three
non-Intel targets (aarch64-apple-darwin, x86_64-unknown-linux-musl,
aarch64-unknown-linux-musl) already exist on R2. Rebuilding all four targets
wastes 45-60+ minutes and exposes RC cuts to Linux runner ENOSPC / queue stalls.

This helper powers three fast paths:
1. x86_64-only: tree is published arm64 + Linux -> skip build-linux and skip
   aarch64-apple-darwin, build ONLY x86_64-apple-darwin, then assemble and attest
   the universal commit manifest by fetching the 3 reused targets from R2.
2. reuse-universal: tree/$KEY/universal.json already names a universal commit ->
   skip ALL 4 Rust build legs and adopt all 4 targets from R2 into this commit.
3. manifest-universal.json supplement: if feat-cmux-next already published an
   arm64-only write-once cmux-tui/$SHA/manifest.json for the exact commit RC
   points at (run 48672197757), publish the new x86_64-apple-darwin binaries and
   an attested manifest-universal.json beside it instead of failing forever.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any, Callable

BASE_URL = "https://files.cmux.com"
HEX40 = re.compile(r"[0-9a-f]{40}")
HEX64 = re.compile(r"[0-9a-f]{64}")

BASE_TARGETS = (
    "aarch64-apple-darwin",
    "x86_64-unknown-linux-musl",
    "aarch64-unknown-linux-musl",
)
INTEL_TARGET = "x86_64-apple-darwin"
ALL_TARGETS = BASE_TARGETS + (INTEL_TARGET,)

DARWIN_REQUIRED_PREFIXES = (
    "cmux-tui-",
    "cmux-tui-acpmux-",
    "cmux-tui-app-host-",
    "cmux-tui-cloud-server-",
    "cmux-tui-browser-host-",
    "cmux-tui-host-",
    "cmux-tui-holder-",
    "cmux-tui-agent-screen-detection-",
)
LINUX_REQUIRED_PREFIXES = (
    "cmux-tui-",
    "cmux-tui-acpmux-",
    "cmux-tui-app-host-",
    "cmux-tui-host-",
    "cmux-tui-agent-screen-detection-",
)
ALLOWED_MANIFEST_NAMES = ("manifest.json", "manifest-universal.json")
PREFIXES = ("cmux-tui", "cmux-relay", "chatmux-relay")
DOWNLOAD_WORKERS = 8

FetchJson = Callable[[str], dict[str, Any] | None]


def _is_hex40(value: Any) -> bool:
    return isinstance(value, str) and bool(HEX40.fullmatch(value))


def _is_hex64(value: Any) -> bool:
    return isinstance(value, str) and bool(HEX64.fullmatch(value))


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def curl_json(url: str) -> dict[str, Any] | None:
    """Fetch JSON via curl (honoring PATH stubs in workflow tests). Returns None on 404/error."""
    result = subprocess.run(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--connect-timeout",
            "5",
            "--max-time",
            "15",
            url,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0 or not result.stdout.strip():
        return None
    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None
    return data if isinstance(data, dict) else None


def _manifest_has_tui_target(manifest: dict[str, Any], target: str) -> bool:
    bins = manifest.get("binaries")
    if not isinstance(bins, dict):
        return False
    prefixes = DARWIN_REQUIRED_PREFIXES if target.endswith("-apple-darwin") else LINUX_REQUIRED_PREFIXES
    return all(_is_hex64(bins.get(f"{prefix}{target}")) for prefix in prefixes)


def _manifest_has_relay_target(manifest: dict[str, Any], target: str) -> bool:
    bins = manifest.get("binaries")
    return isinstance(bins, dict) and _is_hex64(bins.get(f"cmux-relay-{target}"))


def _manifest_has_chatmux_target(manifest: dict[str, Any], target: str) -> bool:
    artifacts = manifest.get("artifacts")
    if not isinstance(artifacts, dict):
        return False
    entry = artifacts.get(target)
    if not isinstance(entry, dict):
        return False
    relay = entry.get("chatmux-relay")
    tui = entry.get("cmux-tui")
    return (
        isinstance(relay, dict)
        and _is_hex64(relay.get("sha256"))
        and isinstance(tui, dict)
        and _is_hex64(tui.get("sha256"))
    )


def _manifests_have_targets(get: FetchJson, targets: tuple[str, ...]) -> bool:
    for prefix, has_target in (
        ("cmux-tui", _manifest_has_tui_target),
        ("cmux-relay", _manifest_has_relay_target),
        ("chatmux-relay", _manifest_has_chatmux_target),
    ):
        manifest = get(prefix)
        if not manifest or not all(has_target(manifest, target) for target in targets):
            return False
    return True


def commit_has_targets(
    commit: str,
    manifest_name: str,
    targets: tuple[str, ...],
    *,
    base_url: str,
    run_id: str,
    fetch_json: FetchJson,
    cache: dict[tuple[str, str, str], dict[str, Any] | None],
) -> bool:
    """Return True when cmux-tui, cmux-relay, and chatmux-relay manifests for commit carry all targets."""
    if not _is_hex40(commit) or manifest_name not in ALLOWED_MANIFEST_NAMES:
        return False

    def get(prefix: str) -> dict[str, Any] | None:
        key = (prefix, commit, manifest_name)
        if key not in cache:
            cache[key] = fetch_json(f"{base_url}/{prefix}/{commit}/{manifest_name}?rc-reuse={run_id}")
        return cache[key]

    return _manifests_have_targets(get, targets)


def slice_producer(source: dict, commit: str, tree: str, binary: str, digest: str) -> str:
    """Read only after verifying this source manifest's attestation against commit."""
    if not _is_hex40(commit) or source.get("commit") != commit or source.get("sourceCommit") != commit:
        raise ValueError(f"wrong source commit for {binary}")
    if not _is_hex64(digest) or source["binaries"].get(binary) != digest:
        raise ValueError(f"wrong source digest for {binary}")
    if "producerByBinary" in source and source.get("producerTreeKey") != tree:
        raise ValueError(f"wrong producer tree for {binary}")
    producer = source.get("producerByBinary", {binary: commit}).get(binary)
    if "adoptedFrom" in source:
        adoption = source["adoptedFrom"]
        if adoption.get("treeKey") != tree or not _is_hex40(tree):
            raise ValueError(f"wrong adoption tree for {binary}")
        if "producerByBinary" in source and producer != adoption.get("commit"):
            raise ValueError(f"conflicting producers for {binary}")
        producer = adoption.get("commit")
    if not _is_hex40(producer):
        raise ValueError(f"missing producer for {binary}")
    return producer


def record_producers(path: Path, tree: str, root: Path, arm: str, intel: str) -> None:
    """Bind verified sources to the final Mac client digests before signing."""
    if not _is_hex40(tree):
        raise ValueError("invalid TUI tree key")
    manifest = json.loads(path.read_text())
    producers = {}
    for target in (BASE_TARGETS[0], INTEL_TARGET):
        binary = f"cmux-tui-{target}"
        digest = manifest["binaries"][binary]
        selected = intel if target == INTEL_TARGET else arm
        if not selected:
            producers[binary] = manifest["commit"]
            continue
        prefix, commit = selected.split(":")
        source = json.loads((root / f"{prefix}-cmux-tui-manifest.json").read_text())
        # A repair overwrites any Intel file already present in manifest.json.
        if prefix in ("repair/base", "base") and commit == manifest["commit"] and f"cmux-tui-{INTEL_TARGET}" in source["binaries"]:
            intel = selected
        producer = slice_producer(source, commit, tree, binary, digest)
        # Older RC publications could themselves be silent reuses, even at
        # manifest.json. Never promote their signer to producer on faith.
        if producer.encode() not in (path.parent / binary).read_bytes():
            raise ValueError(f"{binary} lacks the verified producer commit {producer}")
        producers[binary] = producer
    manifest["producerByBinary"] = producers
    manifest["producerTreeKey"] = tree
    unique = set(producers.values())
    if len(unique) == 1 and manifest["commit"] not in unique:
        manifest["adoptedFrom"] = {"commit": unique.pop(), "treeKey": tree}
    path.write_text(json.dumps(manifest, indent=2))


def inspect_rc_reuse(
    *,
    tree_key: str,
    sha: str,
    tree_ready: bool,
    run_id: str = "0",
    base_url: str = BASE_URL,
    fetch_json: FetchJson = curl_json,
) -> dict[str, str]:
    """Decide whether an RC run can skip builds, build x86_64-only, or supplement manifest-universal.json."""
    out = {
        "commit_manifest_ready": "false",
        "commit_manifest_has_x86_64": "false",
        "rc_supplement_manifest": "false",
        "rc_build_mode": "full",
        "rc_target_set": "",
        "rc_reuse_commit": "",
        "rc_reuse_manifest": "",
        "rc_reuse_x86_64_commit": "",
        "rc_reuse_x86_64_manifest": "",
    }
    base = base_url.rstrip("/")
    cache: dict[tuple[str, str, str], dict[str, Any] | None] = {}

    def exact_has_targets(manifest_name: str, targets: tuple[str, ...]) -> bool:
        return commit_has_targets(
            sha, manifest_name, targets, base_url=base, run_id=run_id, fetch_json=fetch_json, cache=cache
        )

    commit_manifest = fetch_json(f"{base}/cmux-tui/{sha}/manifest.json?preflight={run_id}-commit")
    cache[("cmux-tui", sha, "manifest.json")] = commit_manifest
    if exact_has_targets("manifest.json", BASE_TARGETS):
        out["commit_manifest_ready"] = "true"
        if exact_has_targets("manifest.json", (INTEL_TARGET,)):
            out["commit_manifest_has_x86_64"] = "true"
            out["rc_build_mode"] = "skip"
            return out
        # Commit already has an arm64-only write-once manifest.json (e.g. from feat-cmux-next).
        # Check whether a universal supplement manifest already exists; otherwise supplement it.
        out["rc_supplement_manifest"] = "true"

    if exact_has_targets("manifest-universal.json", ALL_TARGETS):
        out["commit_manifest_ready"] = "true"
        out["commit_manifest_has_x86_64"] = "true"
        out["rc_build_mode"] = "skip"
        return out
    if commit_manifest is not None and out["commit_manifest_ready"] != "true":
        return out

    # Check if a previous universal run already published tree/$KEY/universal.json.
    univ_commit = ""
    univ_manifest = ""
    if tree_ready and _is_hex40(tree_key):
        univ = fetch_json(f"{base}/cmux-tui/tree/{tree_key}/universal.json?preflight={run_id}-univ")
        if (
            univ is not None
            and univ.get("key") == tree_key
            and _is_hex40(univ.get("commit"))
            and univ.get("manifest") in ALLOWED_MANIFEST_NAMES
        ):
            univ_commit = univ["commit"]
            univ_manifest = univ["manifest"]

    # A legacy supplement can contain repaired bytes from another publisher
    # on either architecture (RC5 run 49842845393). Its signer alone cannot
    # identify those builds. Fall through to the ordinary tree or a build.
    if univ_manifest == "manifest-universal.json":
        url = f"{base}/cmux-tui/{univ_commit}/{univ_manifest}?rc-reuse={run_id}"
        donor = fetch_json(url)
        cache[("cmux-tui", univ_commit, univ_manifest)] = donor
        if not donor or donor.get("producerTreeKey") != tree_key or not donor.get("producerByBinary"):
            univ_commit = ""

    if out["rc_supplement_manifest"] == "true":
        # When supplementing an existing arm64-only commit prefix, base (arm64 + Linux) MUST come
        # from sha itself so manifest-universal.json matches the bytes already at cmux-tui/$sha/.
        out["rc_reuse_commit"] = sha
        out["rc_reuse_manifest"] = "manifest.json"
        if univ_commit and commit_has_targets(
            univ_commit, univ_manifest, (INTEL_TARGET,), base_url=base, run_id=run_id, fetch_json=fetch_json, cache=cache
        ):
            out["rc_build_mode"] = "reuse-universal"
            out["rc_reuse_x86_64_commit"] = univ_commit
            out["rc_reuse_x86_64_manifest"] = univ_manifest
            return out
        out["rc_build_mode"] = "x86_64-only"
        out["rc_target_set"] = "macos-x86_64"
        return out

    if not tree_ready or not _is_hex40(tree_key):
        return out

    # 1. Reuse all 4 targets if universal.json points to a complete universal commit.
    if univ_commit and commit_has_targets(
        univ_commit, univ_manifest, ALL_TARGETS, base_url=base, run_id=run_id, fetch_json=fetch_json, cache=cache
    ):
        out["rc_build_mode"] = "reuse-universal"
        out["rc_reuse_commit"] = univ_commit
        out["rc_reuse_manifest"] = univ_manifest
        out["rc_reuse_x86_64_commit"] = univ_commit
        out["rc_reuse_x86_64_manifest"] = univ_manifest
        return out

    # 2. Reuse arm64 + Linux from tree/$KEY/source.json (or all 4 if source.json is already universal).
    source = fetch_json(f"{base}/cmux-tui/tree/{tree_key}/source.json?preflight={run_id}-source")
    source_commit = (source or {}).get("commit") if isinstance(source, dict) else ""
    if not _is_hex40(source_commit):
        return out
    if commit_has_targets(source_commit, "manifest.json", ALL_TARGETS, base_url=base, run_id=run_id, fetch_json=fetch_json, cache=cache):
        out["rc_build_mode"] = "reuse-universal"
        out["rc_reuse_commit"] = source_commit
        out["rc_reuse_manifest"] = "manifest.json"
        out["rc_reuse_x86_64_commit"] = source_commit
        out["rc_reuse_x86_64_manifest"] = "manifest.json"
        return out
    if commit_has_targets(source_commit, "manifest.json", BASE_TARGETS, base_url=base, run_id=run_id, fetch_json=fetch_json, cache=cache):
        out["rc_build_mode"] = "x86_64-only"
        out["rc_target_set"] = "macos-x86_64"
        out["rc_reuse_commit"] = source_commit
        out["rc_reuse_manifest"] = "manifest.json"
        return out
    return out


def _r2_download(uploader: Path, endpoint_url: str, bucket: str, key: str, dest: Path) -> int:
    dest.parent.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS=os.environ.get("CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS", "120"))
    result = subprocess.run(
        [
            sys.executable,
            str(uploader),
            "--endpoint-url",
            endpoint_url,
            "--bucket",
            bucket,
            "--key",
            key,
            "--download-to",
            str(dest),
        ],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0 and result.returncode != 22:
        sys.stderr.write(result.stderr)
    return result.returncode


def _is_intel_darwin_file(name: str) -> bool:
    return name.endswith("-x86_64-apple-darwin")


def _is_windows_file(name: str) -> bool:
    return name.endswith(".exe") or "windows" in name


def _collect_manifest_downloads(
    prefix: str,
    commit: str,
    manifest: dict[str, Any],
    dest_dir: Path,
    *,
    want_intel: bool,
    overwrite: bool,
) -> list[tuple[str, Path, str]]:
    """Return list of (r2_key, dest_path, expected_sha256) to download."""
    items: list[tuple[str, Path, str]] = []
    if prefix == "chatmux-relay":
        artifacts = manifest.get("artifacts") or {}
        for target, entry in sorted(artifacts.items()):
            if not isinstance(entry, dict):
                continue
            is_intel = target == INTEL_TARGET
            if is_intel != want_intel:
                continue
            # overwrite: COMMIT's own published prefix is the base, so its cmux-tui comes from here too. Another run of
            # the same commit may have put a different build under cmux-tui/ (each prefix is write-once on its own).
            for kind in ("chatmux-relay", "cmux-tui") if overwrite else ("chatmux-relay",):
                item = entry.get(kind)
                if not isinstance(item, dict):
                    continue
                name = item.get("name", "")
                sha = item.get("sha256", "")
                if not isinstance(name, str) or not name.startswith(f"{kind}-") or Path(name).name != name or not _is_hex64(sha):
                    raise RuntimeError(f"malformed chatmux-relay manifest entry for {target}")
                dest = dest_dir / name
                if not overwrite and dest.is_file():
                    continue
                items.append((f"{prefix}/{commit}/{name}", dest, sha))
        return items

    bins = manifest.get("binaries") or {}
    for name, sha in sorted(bins.items()):
        if _is_windows_file(name):
            continue
        is_intel = _is_intel_darwin_file(name)
        if is_intel != want_intel:
            continue
        if not name.startswith(f"{prefix}-") or Path(name).name != name or not _is_hex64(sha):
            raise RuntimeError(f"malformed {prefix} manifest entry for {name}")
        dest = dest_dir / name
        if not overwrite and dest.is_file():
            continue
        items.append((f"{prefix}/{commit}/{name}", dest, sha))
    return items


def fetch_reused_from_r2(
    *,
    uploader: Path,
    endpoint_url: str,
    bucket: str,
    base_commit: str,
    base_manifest: str,
    x86_commit: str,
    x86_manifest: str,
    assets_dir: Path,
    manifests_out: Path,
    overwrite_base: bool,
    base_prefixes: tuple[str, ...] = PREFIXES,
) -> None:
    if not _is_hex40(base_commit) or base_manifest not in ALLOWED_MANIFEST_NAMES:
        raise RuntimeError(f"invalid base commit/manifest: {base_commit!r} / {base_manifest!r}")
    if x86_commit and (not _is_hex40(x86_commit) or x86_manifest not in ALLOWED_MANIFEST_NAMES):
        raise RuntimeError(f"invalid x86 commit/manifest: {x86_commit!r} / {x86_manifest!r}")

    manifests_out.mkdir(parents=True, exist_ok=True)
    for sub in PREFIXES:
        (assets_dir / sub).mkdir(parents=True, exist_ok=True)

    def load_manifest(prefix: str, commit: str, manifest_name: str, save_as: Path) -> dict[str, Any]:
        rc = _r2_download(uploader, endpoint_url, bucket, f"{prefix}/{commit}/{manifest_name}", save_as)
        if rc != 0:
            raise RuntimeError(f"failed to download {prefix}/{commit}/{manifest_name} from R2 (exit {rc})")
        data = json.loads(save_as.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise RuntimeError(f"{prefix}/{commit}/{manifest_name} is not a JSON object")
        return data

    downloads: list[tuple[str, Path, str]] = []
    for prefix in base_prefixes:
        save_path = manifests_out / (f"base-{prefix}-manifest.json")
        manifest = load_manifest(prefix, base_commit, base_manifest, save_path)
        downloads.extend(
            _collect_manifest_downloads(
                prefix, base_commit, manifest, assets_dir / prefix, want_intel=False, overwrite=overwrite_base
            )
        )
        if overwrite_base:
            downloads.extend(
                _collect_manifest_downloads(
                    prefix, base_commit, manifest, assets_dir / prefix, want_intel=True, overwrite=True
                )
            )

    if x86_commit:
        pinned = {dest for _, dest, _ in downloads}
        for prefix in PREFIXES:
            save_path = manifests_out / (f"x86-{prefix}-manifest.json")
            manifest = load_manifest(prefix, x86_commit, x86_manifest, save_path)
            downloads.extend(
                item for item in _collect_manifest_downloads(
                    prefix, x86_commit, manifest, assets_dir / prefix, want_intel=True, overwrite=False
                ) if item[1] not in pinned
            )

    def fetch_and_verify(item: tuple[str, Path, str]) -> str:
        key, dest, expected = item
        tmp = dest.parent / f".{dest.name}.reused.tmp"
        rc = _r2_download(uploader, endpoint_url, bucket, key, tmp)
        if rc != 0:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"failed to download {key} from R2 (exit {rc})")
        actual = _sha256_file(tmp)
        if actual != expected:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"{key} SHA-256 mismatch: got {actual}, manifest names {expected}")
        tmp.chmod(0o755)
        tmp.replace(dest)
        return key

    with ThreadPoolExecutor(max_workers=DOWNLOAD_WORKERS) as pool:
        completed = list(pool.map(fetch_and_verify, downloads))
    print(f"Fetched and SHA-256 verified {len(completed)} reused binary object(s) from R2.")


def detect_supplement_r2(
    *,
    uploader: Path,
    endpoint_url: str,
    bucket: str,
    sha: str,
) -> dict[str, str]:
    with tempfile.TemporaryDirectory() as tmp:
        manifests: dict[str, dict[str, Any]] = {}
        for prefix in PREFIXES:
            dest = Path(tmp) / f"{prefix}-manifest.json"
            rc = _r2_download(uploader, endpoint_url, bucket, f"{prefix}/{sha}/manifest.json", dest)
            if rc == 22:
                continue
            if rc != 0:
                raise RuntimeError(f"could not check {prefix}/{sha}/manifest.json on R2 (exit {rc})")
            try:
                data = json.loads(dest.read_text(encoding="utf-8"))
            except json.JSONDecodeError as exc:
                raise RuntimeError(f"could not parse {prefix}/{sha}/manifest.json on R2") from exc
            if not isinstance(data, dict):
                raise RuntimeError(f"{prefix}/{sha}/manifest.json on R2 is not a JSON object")
            manifests[prefix] = data

        if not manifests or _manifests_have_targets(manifests.get, ALL_TARGETS):
            return {"supplement": "false", "manifest_name": "manifest.json"}
        if not _manifests_have_targets(manifests.get, BASE_TARGETS):
            return {
                "supplement": "false",
                "repair_prefixes": " ".join(manifests),
                "manifest_name": "manifest-universal.json",
            }
        return {"supplement": "true", "manifest_name": "manifest-universal.json"}


def write_universal_marker(
    *,
    uploader: Path,
    endpoint_url: str,
    bucket: str,
    tree_keys: list[str],
    commit: str,
    manifest_name: str,
    manifest_file: Path,
) -> None:
    if not _is_hex40(commit) or manifest_name not in ALLOWED_MANIFEST_NAMES:
        raise RuntimeError(f"invalid commit/manifest for universal marker: {commit!r} / {manifest_name!r}")
    manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
    bins = manifest.get("binaries") if isinstance(manifest, dict) else None
    if not isinstance(bins, dict):
        raise RuntimeError(f"{manifest_file} has no binaries object")
    arm_sha = bins.get("cmux-tui-aarch64-apple-darwin")
    x86_sha = bins.get("cmux-tui-x86_64-apple-darwin")
    if not _is_hex64(arm_sha) or not _is_hex64(x86_sha):
        raise RuntimeError(f"{manifest_file} is missing universal darwin cmux-tui digests")

    seen: set[str] = set()
    for key in tree_keys:
        if not key or key in seen or not _is_hex40(key):
            continue
        seen.add(key)
        payload = {
            "key": key,
            "commit": commit,
            "manifest": manifest_name,
            "binaries": {
                "cmux-tui-aarch64-apple-darwin": arm_sha,
                "cmux-tui-x86_64-apple-darwin": x86_sha,
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            marker_path = Path(tmp) / "universal.json"
            marker_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
            result = subprocess.run(
                [
                    sys.executable,
                    str(uploader),
                    "--write-once",
                    "--conflict-exit-code",
                    "75",
                    "--file",
                    str(marker_path),
                    "--endpoint-url",
                    endpoint_url,
                    "--bucket",
                    bucket,
                    "--key",
                    f"cmux-tui/tree/{key}/universal.json",
                    "--content-type",
                    "application/json",
                    "--cache-control",
                    "public, max-age=31536000, immutable",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if result.returncode == 0:
                print(f"Published universal tree marker: https://files.cmux.com/cmux-tui/tree/{key}/universal.json -> {commit}/{manifest_name}")
            elif result.returncode == 75:
                print(f"Universal tree marker already published for tree {key}; keeping existing marker.")
            else:
                sys.stderr.write(result.stderr)
                raise RuntimeError(f"failed to upload universal marker for tree {key} (exit {result.returncode})")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_record = sub.add_parser("record-producers")
    p_record.add_argument("--manifest", required=True, type=Path)
    p_record.add_argument("--tree-key", required=True)
    p_record.add_argument("--sources", required=True, type=Path)
    p_record.add_argument("--arm", required=True)
    p_record.add_argument("--intel", required=True)

    p_inspect = sub.add_parser("inspect")
    p_inspect.add_argument("--tree-key", required=True)
    p_inspect.add_argument("--sha", required=True)
    p_inspect.add_argument("--tree-ready", required=True, choices=("true", "false"))
    p_inspect.add_argument("--run-id", default="0")
    p_inspect.add_argument("--base-url", default=BASE_URL)

    p_fetch = sub.add_parser("fetch-reused")
    p_fetch.add_argument("--uploader", required=True, type=Path)
    p_fetch.add_argument("--endpoint-url", required=True)
    p_fetch.add_argument("--bucket", default="cmux-binaries")
    p_fetch.add_argument("--base-commit", required=True)
    p_fetch.add_argument("--base-manifest", default="manifest.json")
    p_fetch.add_argument("--x86-commit", default="")
    p_fetch.add_argument("--x86-manifest", default="manifest.json")
    p_fetch.add_argument("--assets-dir", required=True, type=Path)
    p_fetch.add_argument("--manifests-out", required=True, type=Path)
    p_fetch.add_argument("--overwrite-base", action="store_true")
    p_fetch.add_argument("--base-prefixes", nargs="+", choices=PREFIXES, default=PREFIXES)

    p_detect = sub.add_parser("detect-supplement")
    p_detect.add_argument("--uploader", required=True, type=Path)
    p_detect.add_argument("--endpoint-url", required=True)
    p_detect.add_argument("--bucket", default="cmux-binaries")
    p_detect.add_argument("--sha", required=True)

    p_mark = sub.add_parser("write-universal-marker")
    p_mark.add_argument("--uploader", required=True, type=Path)
    p_mark.add_argument("--endpoint-url", required=True)
    p_mark.add_argument("--bucket", default="cmux-binaries")
    p_mark.add_argument("--tree-key", action="append", default=[])
    p_mark.add_argument("--commit", required=True)
    p_mark.add_argument("--manifest-name", required=True)
    p_mark.add_argument("--manifest-file", required=True, type=Path)

    args = parser.parse_args(argv)
    if args.cmd == "record-producers":
        record_producers(args.manifest, args.tree_key, args.sources, args.arm, args.intel)
        return 0
    if args.cmd == "inspect":
        result = inspect_rc_reuse(
            tree_key=args.tree_key,
            sha=args.sha,
            tree_ready=(args.tree_ready == "true"),
            run_id=args.run_id,
            base_url=args.base_url,
        )
        for k, v in result.items():
            print(f"{k}={v}")
        return 0
    if args.cmd == "fetch-reused":
        fetch_reused_from_r2(
            uploader=args.uploader,
            endpoint_url=args.endpoint_url,
            bucket=args.bucket,
            base_commit=args.base_commit,
            base_manifest=args.base_manifest,
            x86_commit=args.x86_commit,
            x86_manifest=args.x86_manifest,
            assets_dir=args.assets_dir,
            manifests_out=args.manifests_out,
            overwrite_base=args.overwrite_base,
            base_prefixes=tuple(args.base_prefixes),
        )
        return 0
    if args.cmd == "detect-supplement":
        result = detect_supplement_r2(
            uploader=args.uploader,
            endpoint_url=args.endpoint_url,
            bucket=args.bucket,
            sha=args.sha,
        )
        for k, v in result.items():
            print(f"{k}={v}")
        return 0
    if args.cmd == "write-universal-marker":
        write_universal_marker(
            uploader=args.uploader,
            endpoint_url=args.endpoint_url,
            bucket=args.bucket,
            tree_keys=args.tree_key,
            commit=args.commit,
            manifest_name=args.manifest_name,
            manifest_file=args.manifest_file,
        )
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
