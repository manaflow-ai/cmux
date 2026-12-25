#!/usr/bin/env python3
"""zig-fetch-all.sh retries `zig build --fetch=all` until the fetch succeeds, a bounded number of times.

nightly-next run 40656489166 failed twice when a reset connection failed zig's single fetch of every
Ghostty package (its zig package cache had been evicted). The script runs a fake `zig` that fails a
given number of times, then succeeds.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "zig-fetch-all.sh"

FAKE_ZIG = """#!/bin/sh
# Records each call's arguments and directory; fails until $FAKE_ZIG_FAILURES calls were made.
echo "$PWD $*" >> "$FAKE_ZIG_LOG"
calls=$(wc -l < "$FAKE_ZIG_LOG")
[ "$calls" -gt "$FAKE_ZIG_FAILURES" ] || { echo "error: HTTP response read failure: ConnectionResetByPeer" >&2; exit 1; }
"""


def run(failures: int, attempts: int, extra: dict[str, str] | None = None) -> tuple[subprocess.CompletedProcess[str], list[str], Path]:
    tmp = Path(tempfile.mkdtemp())
    bin_dir, project, log = tmp / "bin", tmp / "project", tmp / "zig.log"
    bin_dir.mkdir()
    project.mkdir()
    zig = bin_dir / "zig"
    zig.write_text(FAKE_ZIG)
    zig.chmod(0o755)
    base = {k: v for k, v in os.environ.items() if k not in ("NO_PROXY", "no_proxy")}  # a runner's own bypass list
    env = {**base, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "FAKE_ZIG_LOG": str(log),
           "FAKE_ZIG_FAILURES": str(failures), "CMUX_ZIG_FETCH_ATTEMPTS": str(attempts),
           "CMUX_ZIG_FETCH_BACKOFF_S": "0", "CMUX_ZIG_FETCH_TIMEOUT_S": "30", "CMUX_ZIG_SEED": "0",
           **(extra or {})}
    result = subprocess.run(["bash", str(SCRIPT), str(project)], env=env, capture_output=True, text=True, timeout=60)
    calls = log.read_text().splitlines() if log.exists() else []
    return result, calls, project


def test_a_fetch_that_succeeds_at_once_runs_once() -> None:
    result, calls, project = run(failures=0, attempts=5)
    assert result.returncode == 0, result.stderr
    assert len(calls) == 1
    where, args = calls[0].split(" ", 1)
    assert Path(where).resolve() == project.resolve() and args == "build --fetch=all"


def test_reset_connections_are_retried_until_the_fetch_succeeds() -> None:
    result, calls, _ = run(failures=2, attempts=5)
    assert result.returncode == 0, result.stderr
    assert len(calls) == 3
    assert "failed (attempt 2 of 5)" in result.stderr


def test_a_fetch_that_keeps_failing_stops_after_the_last_attempt() -> None:
    result, calls, _ = run(failures=99, attempts=3)
    assert result.returncode == 1
    assert len(calls) == 3
    assert "failed 3 times" in result.stderr


def test_mirror_only_gives_zig_no_route_out() -> None:
    # No build fetches from a third-party host (codeberg.org, 2026-11-11): in CI,
    # Zig reads only the packages the mirror seeded.
    global FAKE_ZIG
    proxy_log = Path(tempfile.mkdtemp()) / "proxy.log"
    fake = FAKE_ZIG.replace('echo "$PWD $*"', f'echo "${{https_proxy:-none}}${{NO_PROXY+,bypass}}${{no_proxy+,bypass}}" >> {proxy_log}; echo "$PWD $*"')
    saved, FAKE_ZIG = FAKE_ZIG, fake
    try:
        result, _, _ = run(failures=0, attempts=1, extra={"CI": "true", "CMUX_ZIG_MIRROR_ONLY": ""})
        assert result.returncode == 0, result.stderr
        assert proxy_log.read_text().split() == ["http://127.0.0.1:9"]
        result, _, _ = run(failures=0, attempts=1, extra={"CI": "true", "CMUX_ZIG_MIRROR_ONLY": "0"})
        assert proxy_log.read_text().split() == ["http://127.0.0.1:9", "none"]
        # An inherited bypass list (NO_PROXY=*) must not route Zig around the proxy.
        result, _, _ = run(failures=0, attempts=1, extra={"CI": "true", "CMUX_ZIG_MIRROR_ONLY": "", "NO_PROXY": "*", "no_proxy": "*"})
        assert result.returncode == 0, result.stderr
        assert proxy_log.read_text().split() == ["http://127.0.0.1:9", "none", "http://127.0.0.1:9"]
    finally:
        FAKE_ZIG = saved


def test_local_fallback_cache_reused_before_seed_and_fetch() -> None:
    tmp = Path(tempfile.mkdtemp())
    work = tmp / "repo"
    scripts_next = work / "scripts" / "cmux-next"
    scripts_ci = work / "scripts" / "ci"
    scripts_next.mkdir(parents=True)
    scripts_ci.mkdir(parents=True)
    target_script = scripts_next / "zig-fetch-all.sh"
    target_script.write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
    target_script.chmod(0o755)
    # Seed script records which archives were already present before seeding runs.
    seed_seen = tmp / "seed_seen.txt"
    seed = scripts_ci / "seed-zig-package-archives.sh"
    seed.write_text(
        f"#!/bin/sh\nls \"$1/p\" | sort > {seed_seen}\n",
        encoding="utf-8",
    )
    seed.chmod(0o755)
    bin_dir, project = tmp / "bin", tmp / "project"
    bin_dir.mkdir()
    project.mkdir()
    zig = bin_dir / "zig"
    zig.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    zig.chmod(0o755)
    primary = tmp / "primary-cache"
    fallback = tmp / "fallback-cache"
    (primary / "p").mkdir(parents=True)
    (fallback / "p").mkdir(parents=True)
    (primary / "p" / "existing.tar.gz").write_bytes(b"keep-primary")
    (fallback / "p" / "existing.tar.gz").write_bytes(b"stale-fallback")
    (fallback / "p" / "from-fallback.tar.gz").write_bytes(b"cached-bytes")
    (fallback / "p" / "unpacked-dir").mkdir()
    (fallback / "p" / "unpacked-dir" / "LICENSE").write_text("mit", encoding="utf-8")
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ZIG_GLOBAL_CACHE_DIR": str(primary),
        "CMUX_ZIG_FALLBACK_CACHE_DIR": str(fallback),
        "CMUX_ZIG_FETCH_ATTEMPTS": "1",
        "CMUX_ZIG_FETCH_BACKOFF_S": "0",
        "CMUX_ZIG_SEED": "1",
        "CI": "true",
    }
    result = subprocess.run(["bash", str(target_script), str(project)], env=env, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, result.stderr
    assert (primary / "p" / "from-fallback.tar.gz").read_bytes() == b"cached-bytes"
    assert (primary / "p" / "existing.tar.gz").read_bytes() == b"keep-primary"
    assert not (primary / "p" / "unpacked-dir").exists(), "fallback reuse must copy archive files only, not directories"
    assert "from-fallback.tar.gz" in seed_seen.read_text(encoding="utf-8").splitlines()


def test_mirror_only_seed_failure_distinguished_from_unmirrored_lock_entry() -> None:
    tmp = Path(tempfile.mkdtemp())
    work = tmp / "repo"
    scripts_next = work / "scripts" / "cmux-next"
    scripts_ci = work / "scripts" / "ci"
    scripts_next.mkdir(parents=True)
    scripts_ci.mkdir(parents=True)
    target_script = scripts_next / "zig-fetch-all.sh"
    target_script.write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
    target_script.chmod(0o755)
    seed = scripts_ci / "seed-zig-package-archives.sh"
    seed.write_text(
        "#!/bin/sh\necho 'seed: 32 mirrored package(s) could not be downloaded from https://example.invalid/' >&2\nexit 0\n",
        encoding="utf-8",
    )
    seed.chmod(0o755)
    bin_dir, project = tmp / "bin", tmp / "project"
    bin_dir.mkdir()
    project.mkdir()
    zig = bin_dir / "zig"
    zig.write_text(
        "#!/bin/sh\necho './build.zig.zon:20:20: error: server connection failed: ConnectionRefused' >&2\nexit 1\n",
        encoding="utf-8",
    )
    zig.chmod(0o755)
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ZIG_GLOBAL_CACHE_DIR": str(tmp / "cache"),
        "CMUX_ZIG_FALLBACK_CACHE_DIR": "",
        "CMUX_ZIG_FETCH_ATTEMPTS": "1",
        "CMUX_ZIG_FETCH_BACKOFF_S": "0",
        "CMUX_ZIG_SEED": "1",
        "CI": "true",
        "CMUX_ZIG_MIRROR_ONLY": "1",
    }
    result = subprocess.run(["bash", str(target_script), str(project)], env=env, capture_output=True, text=True, timeout=60)
    assert result.returncode == 1
    assert "cache/network fetch failure" in result.stderr, result.stderr
    assert "not in scripts/ci/zig-packages.lock" not in result.stderr, result.stderr


def test_non_mirror_network_failure_reports_connection_error() -> None:
    global FAKE_ZIG
    saved = FAKE_ZIG
    FAKE_ZIG = "#!/bin/sh\necho './build.zig.zon:20:20: error: server connection failed: ConnectionRefused' >&2\nexit 1\n"
    try:
        result, _, _ = run(failures=9, attempts=1, extra={"CI": "false", "CMUX_ZIG_MIRROR_ONLY": "0"})
        assert result.returncode == 1
        assert "network/connection failure" in result.stderr, result.stderr
    finally:
        FAKE_ZIG = saved


def main() -> int:
    tests = [value for name, value in globals().items() if name.startswith("test_")]
    for test in tests:
        test()
    print(f"PASS: {len(tests)} zig-fetch-all tests")
    return 0


if __name__ == "__main__":
    sys.exit(main())
