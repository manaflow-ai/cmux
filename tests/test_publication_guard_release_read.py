"""The publish job's release read goes through gh (own User-Agent, token, retries), never a bare urlopen.

Run 45868119309 (classic nightly resume, 2026-11-26) died there on a bare "HTTP Error 403: Forbidden" with no reason.
"""
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import multiprocessing
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/auto-resume-nightly-notarization.yml"
SHA = "a" * 40


def guard_script() -> str:
    text = WORKFLOW.read_text()
    match = re.search(r"python3 - \"\$GITHUB_REPOSITORY\".*?<<'PY' > \"\$RUNNER_TEMP/publication-guard\"\n(.*?)\n\s*PY\n", text, re.S)
    assert match, "publication guard heredoc not found"
    return "\n".join(line[10:] if line.startswith(" " * 10) else line for line in match.group(1).splitlines())


class PublicationGuardTests(unittest.TestCase):
    def run_guard(self, behaviour: str, timeout: float = 240):
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp, "gh")
            gh.write_text(f"#!/bin/sh\n{behaviour}\n")
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            counter = Path(tmp, "n")
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "COUNTER": str(counter)}
            script = guard_script().replace("time.sleep(10 * (attempt + 1))", "pass").replace("timeout=240", f"timeout={timeout}")
            result = subprocess.run([sys.executable, "-I", "-c", script, "o/r", "nightly", SHA, "5"],
                                    capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
            self.runs = int(counter.read_text()) if counter.exists() else 0
            return result

    def test_no_bare_urlopen(self):
        self.assertNotIn("urlopen", guard_script())

    def test_missing_release_is_reported(self):
        r = self.run_guard('echo "gh: Not Found (HTTP 404)" >&2; exit 1')
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "release_missing=true"))

    def test_transient_403_is_retried_then_read(self):
        body = '{"body": "<!-- cmux-published-sha: %s -->"}' % SHA
        r = self.run_guard('n=$(cat "$COUNTER" 2>/dev/null || echo 0); echo $((n+1)) > "$COUNTER"; '
                           'if [ "$n" = 0 ]; then echo "gh: Forbidden (HTTP 403)" >&2; exit 1; fi; '
                           f"echo '{body}'")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("already_published=true", r.stdout)

    def test_a_gh_timeout_is_retried_not_raised(self):
        body = '{"body": ""}'
        r = self.run_guard('n=$(cat "$COUNTER" 2>/dev/null || echo 0); echo $((n+1)) > "$COUNTER"; '
                           'if [ "$n" = 0 ]; then sleep 2; fi; '
                           f"echo '{body}'", timeout=0.35)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.runs, 2, "the timed-out gh call must be retried once")

    def test_a_timeout_keeps_the_refusal_gh_printed_first(self):
        r = self.run_guard('echo "gh: API rate limit exceeded (HTTP 403)" >&2; sleep 2', timeout=0.35)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("rate limit exceeded", r.stderr)

    def test_persistent_403_fails_with_the_reason(self):
        r = self.run_guard('echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("rate limit exceeded", r.stderr)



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
    method_prio = {name: idx for idx, name in enumerate(('test_a_timeout_keeps_the_refusal_gh_printed_first', 'test_a_gh_timeout_is_retried_not_raised'))}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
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
        and os.environ.get('TEST_PUBLICATION_GUARD_RELEASE_READ_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
