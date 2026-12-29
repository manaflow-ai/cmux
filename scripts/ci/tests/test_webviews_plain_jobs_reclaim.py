#!/usr/bin/env python3
"""run-webviews-tests.sh reclaims idle browser slots for plain jsdom tests.

On 4-vCPU runners (CMUX_WEB_TEST_JOBS=8, CMUX_WEB_TEST_SIZED_FOR_VCPU=16), jobs scales to 2 with
browser_jobs=1 and plain_jobs=1. Previously:
  - When browser == 0, the runner still logged "1 at a time, beside 0 browser files";
  - When browser > 0 finished before plain, plain_xargs stayed stuck at 1 at a time for the rest of
    the shard even though browser_jobs slots were idle.

This test verifies:
  1. browser == 0 reclaims browser_jobs into plain_jobs immediately (both peak concurrency and banner).
  2. browser > 0 stays bounded to jobs while both pools run, and once the browser pool drains, plain
     tests reclaim browser_jobs via GNU xargs SIGUSR1 (still bounded to jobs).
  3. CMUX_WEB_TEST_PLAIN_ALONE_JOBS overrides are clamped within [plain_jobs, jobs].
"""
from __future__ import annotations

import multiprocessing.util
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import io
import multiprocessing
import threading
import time
import sys
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "run-webviews-tests.sh"

FAKE_BUN = """#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
  echo "1.4.4"
  exit 0
fi
[ "${1:-}" = "test" ] || exit 9
file=""
for arg in "$@"; do file="$arg"; done
lockdir="$CONCURRENCY_DIR"
mkdir -p "$lockdir/active" "$lockdir/browser-active" "$lockdir/plain-active"
me="$$-$RANDOM"
: > "$lockdir/active/$me"
is_browser=0
case "$file" in
  *browser*)
    is_browser=1
    : > "$lockdir/browser-active/$me"
    ;;
  *)
    : > "$lockdir/plain-active/$me"
    ;;
esac
all_now="$(ls -1 "$lockdir/active" 2>/dev/null | wc -l | tr -d ' ')"
b_now="$(ls -1 "$lockdir/browser-active" 2>/dev/null | wc -l | tr -d ' ')"
p_now="$(ls -1 "$lockdir/plain-active" 2>/dev/null | wc -l | tr -d ' ')"
echo "$all_now" >> "$lockdir/all.peaks"
echo "$b_now" >> "$lockdir/browser.peaks"
echo "$p_now" >> "$lockdir/plain.peaks"
if [ "$is_browser" = 1 ]; then
  sleep "${FAKE_BROWSER_SLEEP:-0.25}"
else
  sleep "${FAKE_PLAIN_SLEEP:-0.35}"
fi
rm -f "$lockdir/active/$me" "$lockdir/browser-active/$me" "$lockdir/plain-active/$me"
echo " 1 pass"
echo " 0 fail"
echo "Ran 1 tests across 1 file. [10.00ms]"
"""


def _clean_git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(
        GIT_AUTHOR_NAME="test",
        GIT_AUTHOR_EMAIL="test@example.invalid",
        GIT_COMMITTER_NAME="test",
        GIT_COMMITTER_EMAIL="test@example.invalid",
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
    )
    return env


_WPJR_TPL: pathlib.Path | None = None
_GIT_ENV_ON = False
_GIT_ENV = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def _ensure_wpjr_tpl() -> pathlib.Path:
    global _WPJR_TPL
    if _WPJR_TPL is not None and _WPJR_TPL.exists():
        return _WPJR_TPL
    tpl = pathlib.Path(tempfile.mkdtemp(prefix="wpjr-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    repo = tpl / "repo"
    (repo / "webviews").mkdir(parents=True)
    fake_bin = tpl / "bin"
    fake_bin.mkdir()
    bun_path = fake_bin / "bun"
    bun_path.write_text(FAKE_BUN, encoding="utf-8")
    bun_path.chmod(bun_path.stat().st_mode | stat.S_IXUSR)
    git_env = _clean_git_env()
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "-b", "main"], cwd=repo, env=git_env, check=True)
    subprocess.run(["git", "config", "gc.auto", "0"], cwd=repo, env=git_env, check=True)
    subprocess.run(["git", "config", "maintenance.auto", "false"], cwd=repo, env=git_env, check=True)
    _WPJR_TPL = tpl
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()
    _ensure_wpjr_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


class WebviewsPlainJobsReclaimTests(unittest.TestCase):
    def _run(
        self,
        files: dict[str, str],
        extra_env: dict[str, str],
    ) -> tuple[subprocess.CompletedProcess[str], dict[str, int]]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            tpl = _ensure_wpjr_tpl()
            repo = root / "repo"
            shutil.copytree(tpl / "repo", repo)
            webviews = repo / "webviews"
            fake_bin = tpl / "bin"

            conc = root / "conc"
            conc.mkdir()

            git_env = _clean_git_env()

            for rel, content in files.items():
                dest = webviews / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(content, encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, env=git_env, check=True)

            env = {
                **git_env,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "CONCURRENCY_DIR": str(conc),
                "CMUX_WEB_TEST_RETRIES": "0",
                "CMUX_WEB_TEST_SHARED_SERVERS": "0",
                "CMUX_WEB_TEST_NETMON": "0",
                "GITHUB_ACTIONS": "true",
                "CI": "true",
                "TAP_TESTS_STATE": "off",
                **extra_env,
            }
            proc = subprocess.run(
                ["bash", str(SCRIPT)],
                cwd=webviews,
                env=env,
                text=True,
                capture_output=True,
                timeout=90,
            )

            def peak(name: str) -> int:
                p = conc / name
                if not p.is_file():
                    return 0
                return max((int(x) for x in p.read_text(encoding="utf-8").split() if x.isdigit()), default=0)

            peaks = {
                "all": peak("all.peaks"),
                "browser": peak("browser.peaks"),
                "plain": peak("plain.peaks"),
            }
            return proc, peaks

    def test_zero_browser_files_reclaims_browser_slots_on_4_vcpu(self) -> None:
        files = {f"test/plain-{i}.test.ts": "export const ok = 1;\n" for i in range(6)}
        proc, peaks = self._run(
            files,
            {
                "CMUX_WEB_TEST_JOBS": "8",
                "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16",
                "CMUX_WEB_TEST_DEV_JOBS": "6",
                "CMUX_CI_CPU_BUDGET": "4",
                "FAKE_PLAIN_SLEEP": "0.35",
            },
        )
        output = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, output)
        self.assertIn("2 at a time, beside 0 browser files", output)
        self.assertEqual(peaks["browser"], 0, output)
        self.assertEqual(peaks["plain"], 2, f"expected plain pool to reclaim browser slot (2): {output}")
        self.assertEqual(peaks["all"], 2, output)

    def test_zero_browser_files_reclaims_browser_slots_on_16_vcpu(self) -> None:
        files = {f"test/plain-{i}.test.ts": "export const ok = 1;\n" for i in range(16)}
        proc, peaks = self._run(
            files,
            {
                "CMUX_WEB_TEST_JOBS": "8",
                "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16",
                "CMUX_CI_CPU_BUDGET": "16",
                "FAKE_PLAIN_SLEEP": "0.35",
            },
        )
        output = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, output)
        self.assertIn("8 at a time, beside 0 browser files", output)
        self.assertGreater(peaks["plain"], 6, f"expected plain pool to reclaim both browser slots (>6): {output}")
        self.assertLessEqual(peaks["all"], 8, output)

    def test_plain_pool_stays_bounded_with_browsers_and_reclaims_after_browser_pool_finishes(self) -> None:
        has_gnu_xargs = "GNU findutils" in subprocess.run(
            ["xargs", "--version"], capture_output=True, text=True
        ).stdout
        files = {
            "test/fast-browser-0.test.ts": 'import { chromium } from "playwright";\n',
            **{f"test/plain-{i}.test.ts": "export const ok = 1;\n" for i in range(12)},
        }
        # First verify clamping with CMUX_WEB_TEST_PLAIN_ALONE_JOBS=1 keeps plain strictly at 1 while browser runs.
        proc_clamped, peaks_clamped = self._run(
            files,
            {
                "CMUX_WEB_TEST_JOBS": "8",
                "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16",
                "CMUX_WEB_TEST_DEV_JOBS": "6",
                "CMUX_CI_CPU_BUDGET": "4",
                "CMUX_WEB_TEST_PLAIN_ALONE_JOBS": "1",
                "FAKE_BROWSER_SLEEP": "0.2",
                "FAKE_PLAIN_SLEEP": "0.2",
            },
        )
        out_clamped = proc_clamped.stdout + proc_clamped.stderr
        self.assertEqual(proc_clamped.returncode, 0, out_clamped)
        self.assertEqual(peaks_clamped["browser"], 1, out_clamped)
        self.assertEqual(peaks_clamped["plain"], 1, out_clamped)
        self.assertLessEqual(peaks_clamped["all"], 2, out_clamped)

        if not has_gnu_xargs:
            self.skipTest("GNU xargs required for dynamic SIGUSR1 widening after browser pool drains")

        # Now let plain_alone_jobs default to jobs (2 on 4-vCPU): once the 1 fast browser file finishes,
        # plain_xargs receives SIGUSR1 and widens from 1 -> 2 while total concurrency never exceeds jobs (2).
        proc_grow, peaks_grow = self._run(
            files,
            {
                "CMUX_WEB_TEST_JOBS": "8",
                "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16",
                "CMUX_WEB_TEST_DEV_JOBS": "6",
                "CMUX_CI_CPU_BUDGET": "4",
                "FAKE_BROWSER_SLEEP": "0.2",
                "FAKE_PLAIN_SLEEP": "0.45",
            },
        )
        out_grow = proc_grow.stdout + proc_grow.stderr
        self.assertEqual(proc_grow.returncode, 0, out_grow)
        self.assertIn("1 at a time, beside 1 browser files 1 at a time", out_grow)
        self.assertIn("2 plain once the browser pool is done", out_grow)
        self.assertIn("browser pool done: the plain files left run 2 at a time", out_grow)
        self.assertEqual(peaks_grow["browser"], 1, out_grow)
        self.assertEqual(peaks_grow["plain"], 2, f"expected plain pool to widen 1 -> 2 after browser done: {out_grow}")
        self.assertLessEqual(peaks_grow["all"], 2, f"total concurrency must stay <= jobs (2): {out_grow}")

    def test_plain_alone_jobs_override_is_clamped_to_jobs(self) -> None:
        files = {f"test/plain-{i}.test.ts": "export const ok = 1;\n" for i in range(6)}
        proc, peaks = self._run(
            files,
            {
                "CMUX_WEB_TEST_JOBS": "8",
                "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16",
                "CMUX_CI_CPU_BUDGET": "4",
                "CMUX_WEB_TEST_PLAIN_ALONE_JOBS": "99",
                "FAKE_PLAIN_SLEEP": "0.3",
            },
        )
        output = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, output)
        self.assertIn("2 at a time, beside 0 browser files", output)
        self.assertLessEqual(peaks["all"], 2, output)



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_test_worker(method_name: str) -> tuple[str, bool, str]:
    suite = unittest.TestSuite([WebviewsPlainJobsReclaimTests(method_name)])
    stream = io.StringIO()
    result = unittest.TextTestRunner(stream=stream, verbosity=1).run(suite)
    return method_name, result.wasSuccessful(), stream.getvalue()


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_WEBVIEWS_PLAIN_JOBS_RECLAIM_SERIAL") == "1"
        or sys.platform == "win32"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
    ):
        return
    names = sorted(unittest.defaultTestLoader.getTestCaseNames(WebviewsPlainJobsReclaimTests))
    workers = min(len(names), 4, _available_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    started = time.monotonic()
    setUpModule()
    pool = ctx.Pool(processes=workers)
    try:
        results = pool.map(_run_test_worker, names, chunksize=1)
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated
        raise
    else:
        pool.close()
        pool.join()  # bounded: all map tasks completed and pool closed
    finally:
        tearDownModule()
    failed = [(name, output) for name, ok, output in results if not ok]
    elapsed = time.monotonic() - started
    for name, output in failed:
        sys.stderr.write(f"=== FAIL {name} ===\n{output}\n")
    sys.stderr.write(f"Ran {len(results)} tests in {elapsed:.3f}s (parallel x{workers})\n\n")
    sys.stderr.write("OK\n" if not failed else f"FAILED (failures={len(failed)})\n")
    raise SystemExit(0 if not failed else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
