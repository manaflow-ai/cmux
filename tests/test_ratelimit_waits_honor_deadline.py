#!/usr/bin/env python3
"""Detector: no sleep-until-reset loop that does not consult the job's deadline (JOB_END_EPOCH).

A GitHub rate-limit wait that sleeps toward the budget's reset without knowing when the runner kills the job
turns one refusal into a cancelled job with no verdict (11-29: gallery's comment post, cmux-rd release and
risk evidence each slept into their timeout-minutes). scripts/ci/job_deadline.py and job_deadline.sh are the
one deadline; gh_http.py, gh_budget_wait.sh and gh_app_token.sh honor it.

The rule, for every script under scripts/ and every workflow step:
- a script that reads a rate-limit reset (x-ratelimit-reset, rate_limit's core.reset, a ["reset"] field) and
  sleeps must consult the deadline: name JOB_END_EPOCH or job_deadline, or wait only through gh_http /
  gh_budget_wait;
- in a workflow, the same holds for each sleep within WINDOW lines after a reset read.
KNOWN_DEBT lists the waits not converted yet; it may only shrink (an entry that now passes fails, so it is
removed). Run: python3 tests/test_ratelimit_waits_honor_deadline.py
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path
import functools
import multiprocessing
import os
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
RESET = re.compile(r"x-ratelimit-reset|ratelimit[-_ ]?reset|\bcore\b.{0,30}\breset\b|\[[\"']reset[\"']\]"
                   r"|rate_?limit.{0,60}\breset\b|\breset\s*-\s*(?:now|\$\(date|time\.time|Date\.now)", re.I)
SLEEP = re.compile(r"\bsleep\b|time\.sleep|setTimeout|asyncio\.sleep|Start-Sleep")
CONSULT = re.compile(r"JOB_END_EPOCH|job_deadline|gh_http\b|gh_budget_wait")
CODE = (".py", ".sh", ".bash", ".ts", ".js", ".cjs", ".mjs")
WINDOW = 40
# Waits not converted yet, each with why it is left; shrink only.
KNOWN_DEBT: dict[str, str] = {
    ".github/workflows/cmux-rd-release.yml": "tag job waits: #67174 bounds them by its own deadline",
    "scripts/ci/guard_attribution.py": "false match: reset is a report flag, the sleep is not a rate-limit wait",
    "scripts/ci/nightly-steps/report-nightly-failure.cjs": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/claude_login_cache.py": "false match: the Anthropic reset is only displayed; the sleep is the 90 s no-daemon connect retry",
    "scripts/cmux-next/claude-login-pool.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/cloud-journey-fake.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/cloud-journey.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/idea-ledger-nightly.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/release/prod-promote.ts": "own bound; not on JOB_END_EPOCH yet",
}


def _comment(line: str) -> bool:
    return line.lstrip().startswith(("#", "//", "*", '"""'))


def files() -> list[str]:
    out = subprocess.run(["git", "ls-files", "scripts", ".github/workflows"], cwd=ROOT, capture_output=True,
                         text=True, check=True).stdout.split()
    keep = []
    for f in out:
        name = f.rsplit("/", 1)[-1]
        if "/tests/" in f or "/test/" in f or name.startswith("test_") or ".test." in name:
            continue
        if f.startswith(".github/workflows/") and f.endswith((".yml", ".yaml")):
            keep.append(f)
        elif f.endswith(CODE) or ("." not in name and f.startswith("scripts/")):
            keep.append(f)
    return keep


def violations(path: str, text: str) -> list[int]:
    """Line numbers (1-based) of sleeps toward a reset that do not consult the job's deadline."""
    lines = text.splitlines()
    resets = [i for i, line in enumerate(lines) if RESET.search(line) and not _comment(line)]
    if not resets:
        return []
    sleeps = [i for i, line in enumerate(lines) if SLEEP.search(line) and not _comment(line)]
    if path.startswith(".github/workflows/"):
        bad = []
        for s in sleeps:
            near = [r for r in resets if 0 <= s - r <= WINDOW]
            if near and not CONSULT.search("\n".join(lines[max(0, near[0] - WINDOW):s + 10])):
                bad.append(s + 1)
        return bad
    if not sleeps or CONSULT.search(text):
        return []
    return [sleeps[0] + 1]


@functools.lru_cache(maxsize=1)
def scan() -> dict[str, list[int]]:
    found = {}
    for f in files():
        try:
            text = (ROOT / f).read_text(errors="ignore")
        except OSError:
            continue
        bad = violations(f, text)
        if bad:
            found[f] = bad
    return found


class RateLimitWaitsHonorTheJobDeadline(unittest.TestCase):
    def test_no_new_sleep_until_reset_ignores_the_deadline(self) -> None:
        new = {f: lines for f, lines in scan().items() if f not in KNOWN_DEBT}
        self.assertEqual(new, {}, "a rate-limit wait sleeps toward the reset without the job's deadline: check "
                         "scripts/ci/job_deadline.py fits() / job_deadline.sh job_deadline_fits first, or wait "
                         "through gh_http / gh_budget_wait (line numbers shown)")

    def test_known_debt_only_shrinks(self) -> None:
        found = scan()
        fixed = sorted(f for f in KNOWN_DEBT if f in files() and f not in found)
        self.assertEqual(fixed, [], "these waits now consult the deadline: remove them from KNOWN_DEBT")

    def test_the_detector_sees_a_bare_reset_sleep(self) -> None:
        bare = 'reset="$(gh api rate_limit --jq .resources.core.reset)"\nsleep "$((reset - $(date +%s)))"\n'
        self.assertEqual(violations("scripts/x.sh", bare), [2])
        self.assertEqual(violations(".github/workflows/x.yml", bare), [2])
        guarded = bare.replace("sleep", 'job_deadline_fits "$w" "x" "$reset" || exit 1\nsleep')
        self.assertEqual(violations("scripts/x.sh", guarded), [])
        self.assertEqual(violations(".github/workflows/x.yml", guarded), [])
        py = "wait = int(h['x-ratelimit-reset']) - time.time()\ntime.sleep(wait)\n"
        self.assertEqual(violations("scripts/x.py", py), [2])
        self.assertEqual(violations("scripts/x.py", "import job_deadline\n" + py), [])


class SharedDeadline(unittest.TestCase):
    def test_earliest_deadline_wins_and_fits_names_the_reset(self) -> None:
        import sys
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import job_deadline
        env = {"JOB_END_EPOCH": "2000", "GH_HTTP_DEADLINE_AT": "1500", "RUNNER_TEMP": "/nonexistent"}
        self.assertEqual(job_deadline.end_epoch(env), 1500)
        logged: list[str] = []
        self.assertTrue(job_deadline.fits(100, "x", now=lambda: 1000, env=env, log=logged.append))
        self.assertFalse(job_deadline.fits(900, "gh api y", reset_at=1900, now=lambda: 1000, env=env,
                                           log=logged.append))
        self.assertEqual(len(logged), 1)
        self.assertIn("::error title=GitHub rate limit::gh api y: rate-limited until", logged[0])
        self.assertTrue(job_deadline.fits(99999, now=lambda: 1000, env={"RUNNER_TEMP": "/nonexistent"}))

    def test_shell_twin_agrees(self) -> None:
        import os
        import time
        env = dict(os.environ, JOB_END_EPOCH=str(int(time.time()) + 200), RUNNER_TEMP="/nonexistent")
        env.pop("GH_HTTP_DEADLINE_AT", None)
        run = lambda want: subprocess.run(["bash", "-c", f'source scripts/ci/job_deadline.sh; job_deadline_fits {want} "gh api z"'],
                                          cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(run(10).returncode, 0)
        bad = run(500)
        self.assertEqual(bad.returncode, 1)
        self.assertIn("::error title=GitHub rate limit::gh api z: rate-limited until", bad.stderr)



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
    method_prio = {name: idx for idx, name in enumerate(())}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    scan()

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
        and os.environ.get('TEST_RATELIMIT_WAITS_HONOR_DEADLINE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
