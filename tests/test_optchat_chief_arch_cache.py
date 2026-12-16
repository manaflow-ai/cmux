#!/usr/bin/env python3
"""Reject a stale optchat-chief cache entry from another release arch matrix row."""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/build-optchat-chief.sh"


def run(cache: Path, reported_archs: str, requested: str):
    with tempfile.TemporaryDirectory(prefix="optchat-chief-cache-test-") as td:
        bin_dir = Path(td) / "bin"
        bin_dir.mkdir()
        lipo = bin_dir / "lipo"
        lipo.write_text(f"#!/bin/sh\n[ \"$1\" = -archs ] && printf '%s\\n' '{reported_archs}'\n")
        lipo.chmod(0o755)
        env = {**os.environ, "PATH": f"{bin_dir}:/usr/bin:/bin"}
        return subprocess.run(
            ["bash", str(SCRIPT), "--cached-only", "--print-path"],
            cwd=ROOT,
            env={**env, "CMUX_NEXT_OPTCHAT_CHIEF_ARCHS": requested,
                 "CMUX_NEXT_OPTCHAT_CHIEF_CACHE": str(cache)},
            text=True, capture_output=True,
        )


with tempfile.TemporaryDirectory(prefix="optchat-chief-cache-root-") as td:
    cache = Path(td) / "cache"
    # The requested universal path contains an x86-only stale binary. The
    # provenance file alone must not make this entry reusable.
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    entry = cache / commit / "arm64-x86_64"
    entry.mkdir(parents=True)
    binary = entry / "optchat-chief"
    binary.write_bytes(b"stale")
    binary.chmod(0o755)
    (entry / "optchat-chief.ref").write_text("archs=arm64 x86_64\n")
    result = run(cache, "x86_64", "arm64 x86_64")
    assert result.returncode != 0, result.stdout + result.stderr
    assert not binary.exists(), "architecture-mismatched cache was reused"

    entry.mkdir(parents=True, exist_ok=True)
    binary.write_bytes(b"universal")
    binary.chmod(0o755)
    result = run(cache, "arm64 x86_64", "arm64 x86_64")
    assert result.returncode == 0, result.stdout + result.stderr
    assert str(binary) in result.stdout

print("PASS: optchat-chief cache architecture validation")
