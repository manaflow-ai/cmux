#!/usr/bin/env python3
"""A hung "xcodebuild archive" must stop at its bound, not hold the builder queue.

Run 46581962749 (2026-12-01): "xcodebuild archive" sat 35 min on a fleet Mac with
no output until the Archive step's 40 min limit, and ios-internal-nightly.yml's
one-run concurrency group held the next dispatch (46585916372) 13.3 min before any
of its jobs started. testflight-build.sh now runs the archive under
bounded_archive_build; this runs that block for real with a fake archive_build:
a hang is stopped (its whole process group) and fails with 124, a normal build
keeps its status, and on the fleet cache a hang is retried once on the local cache
by scripts/ci/lib/fleet-cache-fallback.sh.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios" / "scripts" / "testflight-build.sh"
FALLBACK = ROOT / "scripts" / "ci" / "lib" / "fleet-cache-fallback.sh"

failures: list[str] = []


def check(condition: bool, message: str) -> None:
    print(f"{'ok' if condition else 'FAIL'}: {message}")
    if not condition:
        failures.append(message)


def bounded_block() -> str:
    text = SCRIPT.read_text(encoding="utf-8")
    start = text.index("# >>> bounded_archive_build")
    end = text.index("# <<< bounded_archive_build")
    return text[start:end]


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


_PREWARMED: dict[str, tuple[int, str, float]] | None = None


def _run_prepared(item: tuple[str, Path, Path, float]) -> tuple[str, tuple[int, str, float]]:
    name, tmp, script, timeout = item
    started = time.monotonic()
    proc = subprocess.run(
        ["bash", str(script)], cwd=str(tmp), capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL
    )
    return name, (proc.returncode, proc.stdout + proc.stderr, time.monotonic() - started)


def _ensure_prewarmed() -> dict[str, tuple[int, str, float]]:
    global _PREWARMED
    if _PREWARMED is not None:
        return _PREWARMED
    block = bounded_block()
    header = (
        "set -euo pipefail\n"
        "archive_bound_seconds=2\n"
        "CMUX_MOBILE_ARCHIVE_POLL=0.2\n"
        "archive_minutes=0\n"
        + block
    )
    with ExitStack() as stack:
        ci = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        # A fleet-compilation-cache.sh that routes to the fleet cache unless CMUX_CI_FLEET_CACHE_OFF=1.
        (ci / "fleet-compilation-cache.sh").write_text(
            '[[ "${CMUX_CI_FLEET_CACHE_OFF:-}" == 1 ]] || echo COMPILATION_CACHE_REMOTE_SERVICE_PATH=/tmp/fake\n',
            encoding="utf-8",
        )
        bodies = (
            ("hang", """
archive_build() { sleep 300 & echo "child $!" > child.pid; wait; }
bounded_archive_build > log.txt 2>&1 || echo "status $?"
cat log.txt
child=$(cut -d' ' -f2 child.pid)
if kill -0 "$child" 2>/dev/null; then echo "child alive"; else echo "child gone"; fi
"""),
            ("fleet_retry", f"""
source "{FALLBACK}"
archive_build() {{ if [[ "${{CMUX_CI_FLEET_CACHE_OFF:-}}" == 1 ]]; then echo "local built"; else sleep 300; fi; }}
cmux_fleet_cache_build "{ci}" archive.log bounded_archive_build > /dev/null && echo "shipped"
cat archive.log.retry
"""),
            ("status", """
archive_build() { echo built; }
bounded_archive_build && echo "ok 0"
archive_build() { echo broke; return 65; }
bounded_archive_build || echo "status $?"
"""),
        )
        prepared = []
        for name, body in bodies:
            tmp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
            script = tmp / "t.sh"
            script.write_text(header + body, encoding="utf-8")
            prepared.append((name, tmp, script, 60.0))
        workers = min(3, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            _PREWARMED = dict(pool.map(_run_prepared, prepared))
    return _PREWARMED


def run(body: str, timeout: float = 60) -> tuple[int, str, float]:
    with tempfile.TemporaryDirectory() as tmp:
        script = Path(tmp) / "t.sh"
        script.write_text(
            "set -euo pipefail\n"
            "archive_bound_seconds=2\n"
            "CMUX_MOBILE_ARCHIVE_POLL=0.2\n"
            "archive_minutes=0\n"
            + bounded_block()
            + body,
            encoding="utf-8",
        )
        started = time.monotonic()
        proc = subprocess.run(
            ["bash", str(script)], cwd=tmp, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL
        )
        return proc.returncode, proc.stdout + proc.stderr, time.monotonic() - started


def test_hang_is_stopped_with_its_children() -> None:
    code, out, took = _ensure_prewarmed()["hang"]
    check(code == 0, f"the harness ran (exit {code}): {out!r}")
    check("status 124" in out, "a hung archive fails with 124")
    check("passed its" in out and out.count("error:") >= 1, "the bound says it stopped the archive")
    check("child gone" in out, "the archive's children (xcodebuild's compilers) die with it")
    check(took < 20, f"stopped near the bound, not after the hang ({took:.1f} s)")


def test_finished_build_keeps_its_status() -> None:
    code, out, _ = _ensure_prewarmed()["status"]
    check(code == 0, f"the harness ran (exit {code}): {out!r}")
    check("built" in out and "ok 0" in out, "a successful archive returns 0")
    check("status 65" in out, "a failed archive keeps xcodebuild's own status")


def test_fleet_cache_hang_retries_on_local_cache() -> None:
    code, out, _ = _ensure_prewarmed()["fleet_retry"]
    check(code == 0, f"the harness ran (exit {code}): {out!r}")
    check("shipped" in out and "local built" in out, "a hang on the fleet cache ships on the local-cache retry")


def main() -> int:
    if failures:
        print(f"{len(failures)} failure(s)")
        return 1
    print("all ok")
    return 0


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    if not unittest.main(argv=sys.argv[:1], exit=False).result.wasSuccessful():
        sys.exit(1)
    sys.exit(main())
