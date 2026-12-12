#!/usr/bin/env python3
"""Optional raw RC final-DMG transfer for the independent verification job.

Only a receipt delivered by the trusted same-run control plane admits bytes.
The producer proves both release filenames have identical content and seeds
one raw DMG. The consumer restores both names and runs the existing verifier.
Extra DMGs, incomplete receipts and cache misses retain the artifact fallback.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rc_signed_app_lan as common  # noqa: E402

cache, peer = common.cache, common.peer
PREFIX = "cmux-rc-macos"
CONTRACT = hashlib.sha256(b"cmux-rc-final-dmg-raw-handoff-v1").hexdigest()


def context(source, variant, build, env, job):
    result = common.context(source, variant, env, job)
    if not re.fullmatch(r"[0-9]{1,20}", build):
        raise ValueError("invalid RC build number")
    rolling = f"{PREFIX}-{variant}.dmg"
    immutable = f"{PREFIX}-{variant}-{build}.dmg"
    return {
        **result, "kind": "rc-final-dmg", "archive": immutable,
        "rolling": rolling, "build": build,
        # Require this attempt's signer receipt. A consumer-only retry
        # retains the ordinary download path rather than guessing provenance.
        "producer_attempt": common.positive(env.get("GITHUB_RUN_ATTEMPT", "1"), 2**31 - 1),
    }


def identity(receipt):
    return cache.Identity(
        repository=receipt["repository"], artifact_id=1,
        provider_digest=receipt["sha256"], archive_digest=receipt["sha256"],
        product_contract=CONTRACT, source_revision=receipt["source_sha"],
        producer_run_id=receipt["run_id"],
        producer_run_attempt=receipt["producer_attempt"],
    )


def digest_file(path):
    sha = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest()


def receipt_for(directory, source, variant, build, env):
    receipt = context(source, variant, build, env, "build-sign-notarize-nightly")
    expected = {receipt["archive"], receipt["rolling"]}
    # The ordinary upload's glob contains every matching DMG. A narrow
    # direct handoff must never silently drop any additional candidate.
    if {p.name for p in directory.glob(f"{PREFIX}-*.dmg")} != expected:
        raise ValueError("unexpected set of release DMGs")
    archive, rolling = (directory / receipt[name] for name in ("archive", "rolling"))
    size = common.regular_size(archive, common.MAX_BYTES)
    if common.regular_size(rolling, common.MAX_BYTES) != size:
        raise ValueError("RC DMG aliases have different sizes")
    digest = digest_file(archive)
    if digest_file(rolling) != digest:
        raise ValueError("RC DMG aliases have different bytes")
    return {**receipt, "bytes": size, "sha256": digest}


def validate_receipt(path, source, variant, build, env):
    expected = context(source, variant, build, env, "verify-final-dmg-nightly")
    receipt = json.loads(common.read_small(path))
    if not isinstance(receipt, dict) or set(receipt) != set(expected) | {"bytes", "sha256"}:
        raise ValueError("invalid receipt fields")
    if any(type(receipt[k]) is not type(v) or receipt[k] != v for k, v in expected.items()):
        raise ValueError("receipt belongs to another release or attempt")
    if type(receipt["bytes"]) is not int:
        raise ValueError("invalid receipt size")
    common.positive(receipt["bytes"], common.MAX_BYTES)
    if not isinstance(receipt["sha256"], str) or not re.fullmatch(r"[a-f0-9]{64}", receipt["sha256"]):
        raise ValueError("invalid receipt digest")
    return receipt


def seed(directory, receipt_path, source, variant, build, env=None):
    env = os.environ if env is None else env
    try:
        if peer.lan_helper(env=env) is None or receipt_path.exists() or receipt_path.is_symlink():
            return False
        receipt = receipt_for(directory, source, variant, build, env)
        result = cache.seed_nightly(
            cache.configured_store(env), identity(receipt), directory / receipt["archive"],
            budget=cache.budget_bytes(env),
        )
        if result.get("status") != "seeded" or result.get("archive_bytes") != receipt["bytes"]:
            return False
        receipt_path.parent.mkdir(parents=True, exist_ok=True)
        with receipt_path.open("x", encoding="utf-8") as handle:
            json.dump(receipt, handle, sort_keys=True, separators=(",", ":"))
            handle.write("\n")
        print("RC final DMG LAN handoff: seeded one verified image for both names")
        return True
    except (OSError, ValueError, TypeError, KeyError):
        return False


def restore(receipt_path, directory, source, variant, build, env=None):
    env = os.environ if env is None else env
    try:
        receipt = validate_receipt(receipt_path, source, variant, build, env)
        helper = peer.lan_helper(env=env)
        if helper is None or directory.exists() or directory.is_symlink():
            return False
        exact = identity(receipt)
        directory.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".rc-final-dmg-", dir=directory.parent) as raw:
            work = Path(raw)
            local_dir = work / "local"
            candidate = local_dir / cache.ARCHIVE_NAME
            store = cache.configured_existing_store(env)
            local_hit = False
            if store is not None:
                try:
                    with peer.open_local_object(store, exact.key(), draining=lambda: False) as obj:
                        cache._materialize(obj.path, local_dir)
                    local_hit = common.verified(candidate, receipt)
                except (OSError, ValueError, peer.PeerUnavailable):
                    pass
            if not local_hit:
                peer_dir = work / "peer"
                hit = peer.lan_fetch_exact(exact, peer_dir, helper, timeout=common.LAN_TIMEOUT)
                candidate = peer_dir / cache.ARCHIVE_NAME
                if not hit.get("hit") or not common.verified(candidate, receipt):
                    return False
            staging = work / "final-dmg"
            staging.mkdir()
            archive, rolling = (staging / receipt[name] for name in ("archive", "rolling"))
            candidate.rename(archive)
            if not cache._clonefile(archive, rolling):
                shutil.copyfile(archive, rolling)
            if not common.verified(rolling, receipt):
                return False
            if directory.exists() or directory.is_symlink():
                return False
            staging.rename(directory)
            print("RC final DMG LAN handoff: " + ("local" if local_hit else "peer") + " hit")
            return True
    except (OSError, ValueError, TypeError, KeyError, peer.PeerUnavailable):
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("seed", "restore"))
    parser.add_argument("--source", required=True)
    parser.add_argument("--variant", required=True, choices=common.VARIANTS)
    parser.add_argument("--build", required=True)
    parser.add_argument("--directory", required=True, type=Path)
    parser.add_argument("--receipt", required=True, type=Path)
    args = parser.parse_args()
    if args.command == "seed":
        hit = seed(args.directory, args.receipt, args.source, args.variant, args.build)
    else:
        hit = restore(args.receipt, args.directory, args.source, args.variant, args.build)
    if not hit:
        print("RC final DMG LAN handoff: unavailable; use existing artifact path")
    return 0 if hit else 1


if __name__ == "__main__":
    sys.exit(main())
