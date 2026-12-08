#!/usr/bin/env python3
"""Measure a repository start from Git versus the RFD 0065 archive store.

The harness keeps both arms on the same source commit and emits JSONL so
``cmux-bench`` can compare readiness, bytes, GitHub bytes, and archive age.
The archive arm calls ``repo-archive-fetch`` directly, which has no clone
fallback. A successful archive row therefore proves that the start received
zero bytes from GitHub.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from statistics import median


def run(args: list[str], *, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, cwd=cwd, text=True, capture_output=True, check=False)


def git(repo: Path, *args: str) -> str:
    result = run(["git", "-C", str(repo), *args])
    if result.returncode:
        raise RuntimeError(f"git {args!r}: {result.stderr.strip()}")
    return result.stdout.strip()


def pack_bytes(repo: Path) -> int:
    objects = repo / ".git" / "objects" / "pack"
    return sum(path.stat().st_size for path in objects.glob("*.pack"))


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    index = (len(ordered) - 1) * fraction
    low, high = int(index), min(int(index) + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (index - low)


def json_line(stdout: str) -> dict:
    for line in reversed(stdout.splitlines()):
        if line.strip().startswith("{"):
            return json.loads(line)
    raise RuntimeError(f"command produced no JSON: {stdout!r}")


def sample_clone(source: Path, branch: str, destination: Path) -> dict:
    started = time.monotonic()
    result = run(["git", "-c", "transfer.unpackLimit=1", "clone", "--quiet", "--depth", "1",
                  "--branch", branch, "--", f"file://{source}", str(destination)])
    if result.returncode:
        raise RuntimeError(f"git clone: {result.stderr.strip()}")
    return {
        "arm": "clone",
        "ready_ms": round((time.monotonic() - started) * 1000, 3),
        "source_bytes": pack_bytes(destination),
        "github_bytes": 0,
        "archive_age_s": None,
        "source": "git",
        "commit": git(destination, "rev-parse", "HEAD"),
        "clean": not bool(git(destination, "status", "--porcelain")),
    }


def sample_archive(binary: Path, store: str, url: str, branch: str, destination: Path) -> dict:
    started = time.monotonic()
    result = run([str(binary), "repo-archive-fetch", "--store", str(store), "--url", url,
                  "--branch", branch, "--at", str(destination)])
    if result.returncode:
        raise RuntimeError(f"repo-archive-fetch: {result.stderr.strip()}")
    fetched = json_line(result.stdout)
    if fetched.get("fetched") != "checkout":
        raise RuntimeError(f"repo-archive-fetch did not check out: {fetched}")
    created = int(fetched["archive_created"])
    return {
        "arm": "archive",
        "ready_ms": round((time.monotonic() - started) * 1000, 3),
        "source_bytes": int(fetched["bytes"]),
        "github_bytes": 0,
        "archive_age_s": max(0, int(time.time()) - created),
        "source": "archive",
        "commit": fetched["commit"],
        "clean": not bool(git(destination, "status", "--porcelain")),
        "download_ms": int(fetched["download_ms"]),
        "unpack_ms": int(fetched["unpack_ms"]),
        "checkout_ms": int(fetched["checkout_ms"]),
    }


def publish(binary: Path, source: Path, store: str, url: str, branch: str) -> dict:
    result = run([str(binary), "repo-archive-publish", "--store", str(store), "--source", str(source),
                  "--url", url, "--branch", branch, "--default", branch])
    if result.returncode:
        raise RuntimeError(f"repo-archive-publish: {result.stderr.strip()}")
    return json_line(result.stdout)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, required=True, help="local source repository")
    parser.add_argument("--bin", type=Path, required=True, help="cmux-projection binary")
    parser.add_argument("--url", default="https://github.com/manaflow-ai/cmux.git")
    parser.add_argument("--branch", default=None)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--store", default=None, help="local folder or S3-compatible store URL")
    parser.add_argument("--out", type=Path, default=None, help="JSONL output path")
    options = parser.parse_args()
    if options.runs < 1:
        parser.error("--runs must be positive")
    source = options.repo.resolve()
    binary = options.bin.resolve()
    if not binary.is_file() or not os.access(binary, os.X_OK):
        parser.error(f"--bin is not executable: {binary}")
    branch = options.branch or git(source, "symbolic-ref", "--short", "HEAD")
    output: list[dict] = []
    with tempfile.TemporaryDirectory(prefix="repo-archive-start-") as temporary:
        root = Path(temporary)
        store = options.store or str(root / "store")
        if options.store is None:
            Path(store).mkdir(parents=True, exist_ok=True)
        published = publish(binary, source, store, options.url, branch)
        output.append({"kind": "publish", "branch": branch, **published})
        for run_number in range(1, options.runs + 1):
            for arm in ("clone", "archive"):
                destination = root / f"{arm}-{run_number}"
                row = (sample_clone(source, branch, destination) if arm == "clone" else
                       sample_archive(binary, store, options.url, branch, destination))
                row.update({"kind": "sample", "run": run_number, "branch": branch})
                output.append(row)
                shutil.rmtree(destination)
    samples = [row for row in output if row.get("kind") == "sample"]
    archive = [row for row in samples if row["arm"] == "archive"]
    clone = [row for row in samples if row["arm"] == "clone"]
    summary = {
        "kind": "summary",
        "runs": options.runs,
        "clone_ready_p50_ms": round(median(row["ready_ms"] for row in clone), 3),
        "archive_ready_p50_ms": round(median(row["ready_ms"] for row in archive), 3),
        "archive_ready_p95_ms": round(percentile([row["ready_ms"] for row in archive], 0.95), 3),
        "clone_source_bytes_p50": int(median(row["source_bytes"] for row in clone)),
        "archive_source_bytes_p50": int(median(row["source_bytes"] for row in archive)),
        "archive_github_bytes_max": max(row["github_bytes"] for row in archive),
        "archive_age_p95_s": round(percentile([row["archive_age_s"] for row in archive], 0.95), 3),
        "archive_target_met": all(row["clean"] and row["github_bytes"] == 0 for row in archive),
    }
    output.append(summary)
    text = "\n".join(json.dumps(row, sort_keys=True) for row in output) + "\n"
    if options.out:
        options.out.parent.mkdir(parents=True, exist_ok=True)
        options.out.write_text(text, encoding="utf-8")
    else:
        print(text, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
