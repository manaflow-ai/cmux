#!/usr/bin/env python3
"""Own the mutable Golden DerivedData tree for one complete compile."""
from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time


PRODUCTION_REF = "refs/heads/feat-cmux-next"


def publish_marker(marker: Path, sha: str) -> None:
    marker.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=marker.parent, prefix=".golden.", delete=False) as tmp:
        path = Path(tmp.name)
        try:
            json.dump({"commit": sha, "at": int(time.time())}, tmp)
            tmp.write("\n")
            tmp.flush()
            os.chmod(path, 0o644)
            os.replace(path, marker)
        finally:
            path.unlink(missing_ok=True)


def compile_job(args: argparse.Namespace) -> int:
    env = os.environ.copy()
    default = (Path.home() / "Library/Caches/cmux-golden-compile/derived-data").resolve()
    production = env.get("GITHUB_REF") == PRODUCTION_REF
    requested = Path(env.get("CMUX_GOLDEN_DERIVED_DATA") or default).resolve()
    marker = Path(env.get("CMUX_CI_WARM_DIR", "/Users/Shared/cmux-ci/warm")) / "golden.json"

    # A sidecar inode is never removed: unlinking a held lock admits a second owner.
    # No machine is held waiting for another job's build; contention gets private state.
    lock = None
    fd = ()
    mode = "isolated-dispatch"
    if production:
        requested.parent.mkdir(parents=True, exist_ok=True)
        lock = (requested.parent / (requested.name + ".lease")).open("a+b")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.close()
            lock = None
            mode = "isolated-busy"
        else:
            fd = (lock.fileno(),)
            mode = "retained"

    try:
        retained_marker = (
            mode == "retained" and requested == default and
            env.get("GITHUB_REPOSITORY_OWNER") == "manaflow-ai"
        )
        if retained_marker:
            try:
                marker.unlink(missing_ok=True)
            except OSError as exc:
                # Preserve the old tree/marker pair. It cannot describe a tree we mutate.
                print(f"::warning::golden warm marker invalidation failed: {exc}", flush=True)
                lock.close()
                lock = None
                fd = ()
                mode = "isolated-marker-error"
                retained_marker = False
        if lock is None:
            # Runner-owned temporary space also contains any optional architecture sibling.
            requested = Path(tempfile.mkdtemp(prefix="golden-", dir=env["RUNNER_TEMP"])) / "derived-data"
            env["CMUX_GOLDEN_SKIP_SEED_PUBLISH"] = "1"
        env["CMUX_GOLDEN_DERIVED_DATA"] = str(requested)
        env["CMUX_GOLDEN_MANIFEST"] = str(args.manifest)
        env["CMUX_GOLDEN_MANIFEST_SHA"] = args.sha
        args.manifest.unlink(missing_ok=True)
        print(f"golden derived-data ownership: {mode}", flush=True)
        # Keep the lease through the actual child, including any optional compile.
        # The inherited FD protects a surviving child if its supervisor is killed.
        result = subprocess.run(
            ["bash", "scripts/ci/nightly-golden-compile.sh", str(args.log)],
            env=env, pass_fds=fd, check=False,
        )
        if result.returncode == 0 and retained_marker:
            try:
                publish_marker(marker, args.sha)
            except OSError as exc:
                print(f"::warning::golden warm marker publication failed: {exc}", flush=True)
        return result.returncode if result.returncode >= 0 else 128 - result.returncode
    finally:
        if lock is not None:
            lock.close()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--sha", required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        parser.error("--sha must be a full lowercase commit SHA")
    return compile_job(args)


if __name__ == "__main__":
    raise SystemExit(main())
