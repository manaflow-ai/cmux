"""ci-infra-lay fits its step's 2-minute limit when the fetch of ci-infra/stable hangs.

cmux run 49179234213 (ui shells build, feat-cmux-next 64ee25adb663) and the cmux-next head compile runs 49188028199,
49188816151 and 49189544047: the "Lay ci-stable scripts/ci" step printed nothing for 120 s and was cancelled, so
the job went red before it built anything. Callers give the step `timeout-minutes: 2`, but the lay's own retry budget was 3 x (50 s fetch + 50 s
checkout) plus sleeps, far over 2 minutes. Where HOME is the job's own /github/home, the per-sha cache died with
the job, so every lay there fetched from GitHub cold.

This test runs the action's real script with a git whose fetch never answers and asserts that the lay:
- stays inside its total budget,
- prints each attempt and names the cause,
- lays the newest warm cached copy when one exists, else keeps the checkout's copy with a warning,
- and that the default budget fits a 2-minute step with margin.

It runs the script the way Actions runs `shell: bash` (`bash --noprofile --norc -eo pipefail`). Under plain
`bash -c` the lay's fallback passed here, but on a runner its `ls` of an empty cache, piped under pipefail, ended
the step with exit 1 and no message (cmux App Review gate run 49199962155, both reviewer legs). Those legs ran on
a macOS 26 image with no `timeout` command, so ls-remote never ran and every lay there took the fallback; the lay
bounds its calls without needing `timeout` on PATH.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import concurrent.futures
import math
import multiprocessing
import sys
import threading
import unittest
from pathlib import Path

ACTION = Path(__file__).resolve().parents[1] / ".github/actions/ci-infra-lay/action.yml"
GIT = shutil.which("git")
NEW_SHA = "1" * 40
OLD_SHA = "2" * 40
BUDGET_S = 8
# What `shell: bash` runs a step with on GitHub Actions.
ACTIONS_BASH = ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"]
# Every command the lay calls, so a PATH of only these has no `timeout` or `gtimeout` (a macOS 26 image).
LAY_TOOLS = ["bash", "sh", "date", "ls", "head", "cut", "mkdir", "cp", "rm", "mv", "tar", "base64", "tr", "perl",
             "sleep", "cat", "mktemp", "python3", "env", "printf", "dirname", "basename", "kill"]


def lay_script() -> str:
    text = ACTION.read_text(encoding="utf-8")
    m = re.search(r"^      run: \|\n(.*)", text, re.S | re.M)
    assert m, "ci-infra-lay has no run block"
    return "\n".join(l[8:] for l in m.group(1).splitlines())


class LayHungFetch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        # ls-remote answers a ci-infra/stable no mirror or cache holds; fetch never answers.
        self.bin = base / "bin"
        self.bin.mkdir()
        fake = self.bin / "git"
        fake.write_text(
            "#!/bin/sh\n"
            'for a in "$@"; do\n'
            f'  [ "$a" = ls-remote ] && {{ printf "%s\\trefs/heads/ci-infra/stable\\n" {NEW_SHA}; exit 0; }}\n'
            '  [ "$a" = fetch ] && exec sleep 600\n'
            "done\n"
            f'exec "{GIT}" "$@"\n')
        fake.chmod(0o755)
        self.ws = base / "ws"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.ws / "scripts/ci/build_result.py").write_text("# the checkout's stale copy\n")
        self.out = base / "out"
        self.out.write_text("")
        self.cache = base / "cache"
        self.cache.mkdir()

    def warm(self, sha: str, body: str) -> None:
        d = self.cache / sha
        (d / "scripts/ci").mkdir(parents=True)
        (d / "scripts/ci/build_result.py").write_text(body)
        (d / ".done").write_text("")

    def no_timeout_path(self) -> str:
        """A PATH with the fake git and the lay's tools but no `timeout` or `gtimeout`."""
        tools = self.bin.parent / "tools"
        tools.mkdir(exist_ok=True)
        for name in LAY_TOOLS:
            found = shutil.which(name)
            if found and not (tools / name).exists():
                (tools / name).symlink_to(found)
        (tools / "git").symlink_to(self.bin / "git")
        return str(tools)

    def run_lay(self, budget: int | None = BUDGET_S, path: str | None = None) -> tuple[subprocess.CompletedProcess, float]:
        env = {**os.environ, "PATH": path or f"{self.bin}:{os.environ['PATH']}", "LAY_PATH": "scripts/ci",
               "LAY_WHAT": "scripts", "LAY_PIN": "", "LAY_TOKEN": "", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_COUNT": "0", "GLAEDA_GIT_MIRROR_DIR": "/nonexistent", "CMUX_CI_INFRA_LAY_MIRRORS": "/nonexistent/cmux.git",
               "CMUX_CI_INFRA_CACHE": str(self.cache), "GITHUB_WORKSPACE": str(self.ws),
               "GITHUB_OUTPUT": str(self.out)}
        if budget is not None:
            env["CMUX_CI_INFRA_LAY_BUDGET_S"] = str(budget)
        t0 = time.monotonic()
        # A lay that ignores its budget hangs here past the limit (the 2-minute step in miniature).
        r = subprocess.run([*ACTIONS_BASH, lay_script()], env=env, capture_output=True, text=True,
                           timeout=BUDGET_S * 3)
        return r, time.monotonic() - t0

    def test_hung_fetch_lays_the_warm_cached_copy_within_budget(self):
        self.warm(OLD_SHA, "# warm ci-stable copy\n")
        r, took = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(took, BUDGET_S + 4, f"the lay ran {took:.1f} s on a {BUDGET_S} s budget:\n{r.stdout}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# warm ci-stable copy\n",
                         f"the warm cached copy was not laid:\n{r.stdout}{r.stderr}")
        self.assertIn(f"ref={OLD_SHA}", self.out.read_text())
        self.assertRegex(r.stdout, r"fetch attempt 1")
        self.assertIn(OLD_SHA[:12], r.stdout)
        self.assertRegex(r.stdout, r"::warning::.*fetch of 1{12}")

    def test_hung_fetch_without_a_warm_copy_keeps_the_checkouts_copy_within_budget(self):
        r, took = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(took, BUDGET_S + 4, f"the lay ran {took:.1f} s on a {BUDGET_S} s budget:\n{r.stdout}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# the checkout's stale copy\n")
        self.assertRegex(r.stdout, r"::warning::ci-infra lay: fetch of 1{12}")
        self.assertNotIn("ref=", self.out.read_text())

    def test_no_timeout_command_still_resolves_ci_infra_stable(self):
        # The stable sha is cached, and an older-named but newer-touched copy is too: a lay that never ran ls-remote
        # falls back to the newest copy, the wrong one.
        self.warm(NEW_SHA, "# ci-infra/stable copy\n")
        time.sleep(1.1)
        self.warm(OLD_SHA, "# some other cached copy\n")
        r, _ = self.run_lay(path=self.no_timeout_path())
        self.assertEqual(r.returncode, 0, f"{r.stdout}{r.stderr}")
        self.assertIn(f"ref={NEW_SHA}", self.out.read_text(), f"ls-remote did not run without `timeout`:\n{r.stdout}{r.stderr}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# ci-infra/stable copy\n")

    def test_no_timeout_command_bounds_a_hung_fetch_and_keeps_the_checkouts_copy(self):
        r, took = self.run_lay(path=self.no_timeout_path())
        self.assertEqual(r.returncode, 0, f"{r.stdout}{r.stderr}")
        self.assertLess(took, BUDGET_S + 4, f"the lay ran {took:.1f} s on a {BUDGET_S} s budget:\n{r.stdout}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# the checkout's stale copy\n")
        self.assertRegex(r.stdout, r"::warning::ci-infra lay: ")

    def test_default_budget_fits_a_two_minute_step_with_margin(self):
        m = re.search(r"CMUX_CI_INFRA_LAY_BUDGET_S:-(\d+)", lay_script())
        self.assertIsNotNone(m, "the lay has no total budget (CMUX_CI_INFRA_LAY_BUDGET_S)")
        self.assertLessEqual(int(m.group(1)), 90, "the lay's budget leaves no margin under timeout-minutes: 2")

    def test_pool_worker_home_caches_outside_the_jobs_home(self):
        script = lay_script()
        self.assertIn("/github/home", script,
                      "where HOME is the job's own /github/home, a cache there is always cold")


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_CI_INFRA_LAY_HUNG_FETCH_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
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
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
