#!/usr/bin/env python3
"""Offline exact-input feasibility replay; never a production reuse authorization.

Input is a JSON object with target, arm64 and x86_64 inventories. An inventory
must come from an authenticated producer and a rehashed unsigned archive before
any real use. This tool only compares supplied evidence: it does not authenticate
it, inspect Mach-O ABI/load commands or entitlements, download, build, or sign.
ABI hashes describe a normalized cross-architecture interface contract, not the
binary hash. Entitlements hashes describe the intended final signing policy.
Neither inventory format nor this planner is wired into Nightly/RC workflows.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path, PurePosixPath
import re
import sys

SCHEMA = "cmux-universal-reuse-replay/v1"
ARCHS = ("arm64", "x86_64")
CONTRACT = ("source_sha", "inputs_sha256", "toolchain_sha256", "flags_sha256",
            "entitlements_sha256")
PIN = ("repository", "run_id", "run_attempt", "job_id", "artifact_id", "archive_sha256")
RBH = "Contents/Helpers/cmux-remote-browser-host.app/"
CEF = "Contents/Frameworks/Chromium Embedded Framework.framework/"


class Mismatch(ValueError):
    pass


def require(ok: bool, reason: str) -> None:
    if not ok:
        raise Mismatch(reason)


def digest(value, length=64) -> bool:
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{%d}" % length, value) is not None


def inventory(row, arch, target):
    require(isinstance(row, dict), f"{arch}: missing inventory")
    require(row.get("architecture") == arch, f"{arch}: architecture mismatch")
    require(row.get("stage") == "unsigned-compile", f"{arch}: requires unsigned compile products")
    for key in CONTRACT:
        require(digest(target.get(key), 40 if key == "source_sha" else 64), f"target: invalid {key}")
        require(row.get(key) == target[key], f"{arch}: {key} mismatch")
    pins = target.get("producers", {})
    expected = pins.get(arch) if isinstance(pins, dict) else None
    observed = row.get("producer")
    require(isinstance(expected, dict) and isinstance(observed, dict), f"{arch}: missing provenance")
    for key in PIN:
        value = expected.get(key)
        if key == "repository":
            valid = value == "manaflow-ai/cmux"
        elif key == "archive_sha256":
            valid = digest(value)
        else:
            valid = type(value) is int and value > 0
        require(valid and type(observed.get(key)) is type(value) and observed.get(key) == value,
                f"{arch}: provenance {key} mismatch")
    files = row.get("files")
    require(isinstance(files, dict) and bool(files), f"{arch}: missing files")
    for path, item in files.items():
        require(isinstance(path, str) and path.startswith("Contents/")
                and str(PurePosixPath(path)) == path and ".." not in PurePosixPath(path).parts,
                f"{arch}: invalid path")
        require(isinstance(item, dict) and item.get("kind") in ("macho", "resource"), f"{path}: invalid kind")
        require(digest(item.get("sha256")) and type(item.get("bytes")) is int and item["bytes"] > 0,
                f"{path}: invalid content evidence")
        if item["kind"] == "macho":
            require(item.get("archs") in ([arch], list(ARCHS)), f"{path}: architecture mismatch")
            require(digest(item.get("abi_sha256")), f"{path}: missing ABI evidence")
    main = files.get("Contents/MacOS/cmux", {})
    require(main.get("kind") == "macho", f"{arch}: missing main executable")
    return files


def plan(document):
    """Fail closed on incomplete evidence. A positive result is only an offline plan."""
    try:
        require(isinstance(document, dict) and document.get("schema") == SCHEMA, "invalid schema")
        target = document.get("target")
        require(isinstance(target, dict), "missing target")
        arm, intel = (inventory(document.get(a), a, target) for a in ARCHS)
        result = dict(decision="compatible-offline", live_verified=False, merge_macho=0,
                      retain_universal=0, shared_resources=0, copy_arm64_payload=0,
                      retain_intel_resource=0, reusable_arm64_bytes=0,
                      next_steps=["compile/link x86_64 from the pinned source if absent",
                                  "merge slices and matching dSYMs", "apply target packaging identity",
                                  "sign, notarize and verify the assembled app and DMG"])
        for path in sorted(arm.keys() | intel.keys()):
            a, x = arm.get(path), intel.get(path)
            if a is None or x is None:
                item = a or x
                snapshot = path.startswith(CEF) and path.endswith(
                    f"/v8_context_snapshot.{'arm64' if a else 'x86_64'}.bin") and item["kind"] == "resource"
                payload = a is not None and path.startswith(RBH)
                require(snapshot or payload, f"{path}: unmatched path")
                result["copy_arm64_payload" if a else "retain_intel_resource"] += 1
                if a:
                    result["reusable_arm64_bytes"] += a["bytes"]
                continue
            require(a["kind"] == x["kind"], f"{path}: kind mismatch")
            if a["kind"] == "resource":
                require(a["sha256"] == x["sha256"] and a["bytes"] == x["bytes"], f"{path}: resource mismatch")
                result["shared_resources"] += 1
            else:
                require(a["abi_sha256"] == x["abi_sha256"], f"{path}: ABI mismatch")
                if len(a["archs"]) == 2 or len(x["archs"]) == 2:
                    require(a["archs"] == x["archs"] and a["sha256"] == x["sha256"]
                            and a["bytes"] == x["bytes"], f"{path}: prebuilt universal mismatch")
                    result["retain_universal"] += 1
                else:
                    result["merge_macho"] += 1
                    result["reusable_arm64_bytes"] += a["bytes"]
        return result
    except Mismatch as error:
        return dict(decision="fallback-full-universal", live_verified=False, reason=str(error))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args(argv)
    try:
        result = plan(json.loads(args.evidence.read_text()))
    except (OSError, ValueError) as error:
        result = dict(decision="fallback-full-universal", live_verified=False, reason=str(error))
    print(json.dumps(result, sort_keys=True))
    return 0 if result["decision"] == "compatible-offline" else 1


if __name__ == "__main__":
    sys.exit(main())
