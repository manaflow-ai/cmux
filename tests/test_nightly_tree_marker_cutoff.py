#!/usr/bin/env python3
"""A verified installed tree does not wait for a per-commit marker alias."""
from __future__ import annotations

import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess
import tempfile
import unittest
import multiprocessing
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
STEP = "scripts/ci/nightly-steps/await-tree-marker.sh"
MARKER = "scripts/cmux-next/tree-commit-marker.sh"
KEY = "a" * 40
OTHER_KEY = "b" * 40
BUILD = "c" * 40
PUBLISHER = "d" * 40


class InstalledTreeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for relative in (STEP, MARKER):
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / relative, target)
        pin = self.root / "scripts/cmux-next/pin-cmux-tui.sh"
        pin.write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$CALLS"
[[ "$1" == verify-key && "$2" == "$INSTALLED_KEY" ]] || exit 9
if [[ "${BLOCK_VERIFY:-}" == true ]]; then
  echo ready > "$READY_PIPE"
  exec python3 -c 'import signal; signal.pause()'
fi
[[ "$VERIFY_STATUS" == 0 ]] || exit "$VERIFY_STATUS"
echo "commit=$VERIFIED_PUBLISHER"
''')
        binary = self.root / "bin"
        binary.mkdir()
        curl = binary / "curl"
        curl.write_text('''#!/usr/bin/env bash
echo curl >> "$CALLS"
output=""
while (( $# )); do
  if [[ "$1" == -o ]]; then output="$2"; shift; fi
  shift
done
if [[ -n "$output" ]]; then
  printf '%s' "$MARKER_BODY" > "$output"
  echo "$MARKER_STATUS"
else
  printf '%s' "$MARKER_BODY"
fi
''')
        curl.chmod(0o755)
        sleeper = binary / "sleep"
        sleeper.write_text('#!/usr/bin/env bash\necho sleep >> "$CALLS"\nexit 99\n')
        sleeper.chmod(0o755)
        self.calls = self.root / "calls"
        self.calls.touch()
        self.env = dict(os.environ, PATH=str(binary) + os.pathsep + os.environ["PATH"],
                        BUILD_SHA=BUILD, KEY=KEY, INSTALLED=PUBLISHER, INSTALLED_KEY=KEY,
                        VERIFY_STATUS="0", VERIFIED_PUBLISHER=PUBLISHER,
                        CALLS=str(self.calls), CMUX_TREE_MARKER_WAIT_SECONDS="0",  # short knob: 0: await-tree-marker looks once; the fixture's marker is already there or the cutoff is the test
                        CMUX_TUI_PIN_BASE="https://example.invalid/tree-fixture",
                        MARKER_STATUS="404", MARKER_BODY="")

    def invoke(self, **changes):
        return subprocess.run(["bash", str(self.root / STEP)],
                              env={**self.env, **changes}, capture_output=True, text=True, timeout=10)

    def test_same_key_verified_tree_never_reads_commit_alias_or_sleeps(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["verify-key " + KEY])

    def test_changed_key_fallback_keeps_its_verified_publisher_proof(self):
        result = self.invoke(INSTALLED_KEY=OTHER_KEY)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("fallback tree", result.stdout)
        self.assertEqual(self.calls.read_text().splitlines(), ["verify-key " + OTHER_KEY])

    def test_incomplete_or_unverifiable_tree_cannot_pass(self):
        for status in ("1", "3", "143"):
            for key in (KEY, OTHER_KEY):
                with self.subTest(status=status, key=key):
                    result = self.invoke(VERIFY_STATUS=status, INSTALLED_KEY=key)
                    self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("curl", self.calls.read_text())

    def test_wrong_or_missing_publisher_cannot_pass(self):
        for publisher in ("", BUILD):
            for key in (KEY, OTHER_KEY):
                with self.subTest(publisher=publisher, key=key):
                    result = self.invoke(VERIFIED_PUBLISHER=publisher, INSTALLED_KEY=key)
                    self.assertNotEqual(result.returncode, 0)

    def test_invalid_installed_identity_is_rejected_before_lookup(self):
        result = self.invoke(INSTALLED_KEY="invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls.read_text(), "")

    def test_without_installed_key_the_commit_marker_remains_required(self):
        result = self.invoke(INSTALLED_KEY="")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls.read_text().splitlines(), ["curl"])

    def test_legacy_marker_checks_key_and_installed_publisher(self):
        for key, publisher, expected in ((KEY, PUBLISHER, 0), (OTHER_KEY, PUBLISHER, 1),
                                         (KEY, BUILD, 1)):
            with self.subTest(key=key, publisher=publisher):
                body = json.dumps(dict(commit=BUILD, key=key, publishedBy=publisher, markedBy="fixture"))
                result = self.invoke(INSTALLED_KEY="", MARKER_STATUS="200", MARKER_BODY=body)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)

    def test_cancellation_during_verification_does_not_become_success(self):
        fifo = self.root / "ready"
        os.mkfifo(fifo)
        descriptor = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
        process = subprocess.Popen(["bash", str(self.root / STEP)],
                                   env={**self.env, "BLOCK_VERIFY": "true", "READY_PIPE": str(fifo)},
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True, stdin=subprocess.DEVNULL)
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(descriptor, selectors.EVENT_READ)
                self.assertTrue(ready.select(timeout=5), "verifier did not start")
                self.assertEqual(os.read(descriptor, 64).strip(), b"ready")
            os.killpg(process.pid, signal.SIGTERM)
            process.communicate(timeout=5)
            self.assertNotEqual(process.returncode, 0)
        finally:
            os.close(descriptor)
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.communicate(timeout=5)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NIGHTLY_TREE_MARKER_CUTOFF_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
