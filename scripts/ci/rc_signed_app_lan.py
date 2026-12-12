#!/usr/bin/env python3
"""Optional raw RC signed-app handoff over the existing owned-Mac cache.

The receipt is a small control-plane message from the successful signing job.
Consumers must obtain it from trusted workflow outputs or a separately
authenticated same-run artifact, never from a peer. A miss leaves the
existing artifact download and signed-app verification available.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import node_product_cache as cache  # noqa: E402
import peer_product_source as peer  # noqa: E402

ARCHIVE = "cmux-signed-app.tar.gz"
SIDECAR = ARCHIVE + ".sha256"
CONTRACT = hashlib.sha256(b"cmux-rc-signed-app-raw-handoff-v1").hexdigest()
MAX_RECEIPT = 8192
MAX_BYTES = 20 * 1024**3
LAN_TIMEOUT = 60.0
VARIANTS = ("arm64", "x86_64", "universal")


def positive(value, max_value=2**63 - 1):
    if type(value) not in (str, int) or not re.fullmatch(r"[0-9]{1,19}", str(value)):
        raise ValueError("invalid positive integer")
    number = int(value)
    if not 0 < number <= max_value:
        raise ValueError("integer out of bounds")
    return number


def context(source, variant, env, job):
    repo = env.get("GITHUB_REPOSITORY", "")
    ref = env.get("GITHUB_REF", "")
    if (repo != "manaflow-ai/cmux" or env.get("GITHUB_JOB") != job
            or not ref.startswith(("refs/heads/rc/", "refs/heads/rc-dry/"))
            or not re.fullmatch(r"[a-f0-9]{40}", source) or variant not in VARIANTS):
        raise ValueError("not an exact RC signed-app handoff")
    return {
        "schema": 1, "kind": "rc-signed-app", "repository": repo, "ref": ref,
        "run_id": positive(env.get("GITHUB_RUN_ID")),
        "source_sha": source, "variant": variant, "archive": ARCHIVE,
        "producer_job": "build-sign-notarize-nightly",
    }


def regular_size(path, maximum):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError("not an independent regular file")
    return positive(info.st_size, maximum)


def read_small(path):
    regular_size(path, MAX_RECEIPT)
    with path.open("rb") as handle:
        data = handle.read(MAX_RECEIPT + 1)
    if len(data) > MAX_RECEIPT:
        raise ValueError("receipt too large")
    return data


def identity(receipt):
    return cache.Identity(
        repository=receipt["repository"], artifact_id=1,
        provider_digest=receipt["sha256"], archive_digest=receipt["sha256"],
        product_contract=CONTRACT, source_revision=receipt["source_sha"],
        producer_run_id=receipt["run_id"],
        producer_run_attempt=receipt["producer_attempt"],
    )


def validate_receipt(path, source, variant, env):
    expected = context(source, variant, env, "verify-signed-nightly")
    receipt = json.loads(read_small(path))
    if (not isinstance(receipt, dict) or set(receipt) != set(expected) | {
            "producer_attempt", "sha256", "bytes"}):
        raise ValueError("invalid receipt fields")
    if any(type(receipt[key]) is not type(value) or receipt[key] != value
           for key, value in expected.items()):
        raise ValueError("receipt belongs to another build")
    attempt = positive(receipt["producer_attempt"], 2**31 - 1)
    current = positive(env.get("GITHUB_RUN_ATTEMPT", "1"), 2**31 - 1)
    # Receipt and bulk artifact names persist across attempts. If a signer
    # reruns and replaces its bulk artifact but cannot seed the optional LAN
    # cache, an older receipt may still exist. A verifier-only retry likewise
    # uses the canonical artifact until its producer attempt is provable.
    if type(receipt["producer_attempt"]) is not int or attempt != current:
        raise ValueError("receipt attempt mismatch")
    if type(receipt["bytes"]) is not int:
        raise ValueError("invalid receipt size")
    positive(receipt["bytes"], MAX_BYTES)
    digest = receipt["sha256"]
    if not isinstance(digest, str) or not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("invalid digest")
    return receipt


def verified(path, receipt):
    if regular_size(path, MAX_BYTES) != receipt["bytes"]:
        return False
    sha = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest() == receipt["sha256"]


def seed(handoff, receipt_path, source, variant, env=None):
    env = os.environ if env is None else env
    try:
        receipt = context(source, variant, env, "build-sign-notarize-nightly")
        if peer.lan_helper(env=env) is None or receipt_path.exists() or receipt_path.is_symlink():
            return False
        archive = handoff / ARCHIVE
        raw = read_small(handoff / SIDECAR).decode("ascii")
        match = re.fullmatch(r"([a-f0-9]{64})  " + re.escape(ARCHIVE) + r"\n", raw)
        if match is None:
            return False
        receipt.update(
            producer_attempt=positive(env.get("GITHUB_RUN_ATTEMPT", "1"), 2**31 - 1),
            sha256=match.group(1), bytes=regular_size(archive, MAX_BYTES),
        )
        store = cache.configured_store(env)
        result = cache.seed_nightly(store, identity(receipt), archive, budget=cache.budget_bytes(env))
        if result.get("status") != "seeded" or result.get("archive_bytes") != receipt["bytes"]:
            return False
        # Emit only after the independently verified node-cache seed succeeds.
        # An incomplete receipt is rejected; never overwrite an earlier one.
        receipt_path.parent.mkdir(parents=True, exist_ok=True)
        with receipt_path.open("x", encoding="utf-8") as handle:
            json.dump(receipt, handle, sort_keys=True, separators=(",", ":"))
            handle.write("\n")
        print("RC signed-app LAN handoff: seeded verified archive")
        return True
    except (OSError, ValueError, TypeError, KeyError):
        return False


def restore(receipt_path, handoff, source, variant, env=None):
    env = os.environ if env is None else env
    try:
        receipt = validate_receipt(receipt_path, source, variant, env)
        helper = peer.lan_helper(env=env)
        if helper is None or handoff.exists() or handoff.is_symlink():
            return False
        exact = identity(receipt)
        handoff.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".rc-signed-app-", dir=handoff.parent) as work:
            work = Path(work)
            local_dir = work / "local"
            candidate = local_dir / cache.ARCHIVE_NAME
            store = cache.configured_existing_store(env)
            local_hit = False
            if store is not None:
                try:
                    with peer.open_local_object(store, exact.key(), draining=lambda: False) as local:
                        cache._materialize(local.path, local_dir)
                    local_hit = verified(candidate, receipt)
                except (OSError, ValueError, peer.PeerUnavailable):
                    pass
            if not local_hit:
                peer_dir = work / "peer"
                hit = peer.lan_fetch_exact(exact, peer_dir, helper, timeout=LAN_TIMEOUT)
                candidate = peer_dir / cache.ARCHIVE_NAME
                if not hit.get("hit") or not verified(candidate, receipt):
                    return False
            staging = work / "handoff"
            staging.mkdir()
            candidate.rename(staging / ARCHIVE)
            (staging / SIDECAR).write_text(receipt["sha256"] + "  " + ARCHIVE + "\n")
            if handoff.exists() or handoff.is_symlink():
                return False
            staging.rename(handoff)
            print("RC signed-app LAN handoff: " + ("local" if local_hit else "peer") + " hit")
            return True
    except (OSError, ValueError, TypeError, KeyError, peer.PeerUnavailable):
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("seed", "restore"))
    parser.add_argument("--source", required=True)
    parser.add_argument("--variant", required=True, choices=VARIANTS)
    parser.add_argument("--handoff", type=Path, required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "seed":
        hit = seed(args.handoff, args.receipt, args.source, args.variant)
    else:
        hit = restore(args.receipt, args.handoff, args.source, args.variant)
    if not hit:
        print("RC signed-app LAN handoff: unavailable; use existing artifact path")
    return 0 if hit else 1


if __name__ == "__main__":
    sys.exit(main())
