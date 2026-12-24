#!/usr/bin/env python3
"""scripts/ci/run-webviews-tests.sh runs each webviews test file in its own bun process.

A full `bun test` in webviews stalled in a different file each run (ui-menu,
markdown-viewer-shell, chips/linkChips) until the job timeout, and each stalled
file passes alone. Per-file processes with a wall-clock timeout name the stuck
file and fail the step instead of hanging the job. A fake `bun` stands in for
the real one, so no web test runs here.
"""

from __future__ import annotations

import atexit
import hashlib
import importlib.util
import io
import json
import multiprocessing
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = pathlib.Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts" / "ci" / "run-webviews-tests.sh"
SHARDS = ROOT / "scripts" / "ci" / "webviews_test_shards.py"
WORKFLOW = ROOT / ".github" / "workflows" / "ci-web.yml"

FAKE_BUN = """#!/usr/bin/env bash
[ "$1" = test ] || exit 9
# The test file is the last argument: the runner passes options such as --timeout before it.
file="${!#}"
printf '%s\\n' "$file" >> "$BUN_CALLS"
# What a browser file would see: whether the lane is on, and where Playwright looks for engines.
if [ -n "${BUN_ENV_LOG:-}" ]; then
  printf '%s|%s|%s\\n' "$file" "${CMUX_BROWSER_TESTS-unset}" "${PLAYWRIGHT_BROWSERS_PATH-unset}" >> "$BUN_ENV_LOG"
fi
# A file that starts a Vite dev server optimizes dependencies into its Vite cache while it runs: two
# at once on one cache lose each other's files, and a cold cache is the slow first bundle.
if grep -q -e '"dev",' -e 'createServer(' -e 'vite.config.gallery-dev.ts' -e 'vite.config.acpmux-pane.mjs' "$file"; then
  config=default
  grep -q 'vite.config.settings-page.mjs' "$file" && config=settings
  grep -q 'vite.config.gallery-dev.ts' "$file" && config=gallery
  grep -q 'vite.config.acpmux-pane.mjs' "$file" && config=pane
  cache="${CMUX_VITE_CACHE_DIR:-$SHARED_VITE_CACHE}"
  warm=cold
  [ -e "$cache/warm-$config" ] && warm=warm
  printf '%s %s %s\\n' "$file" "$cache" "$warm" >> "$BUN_DEV"
  mkdir "$DEV_RUNNING/$$"
  ls "$DEV_RUNNING" | wc -l >> "$BUN_PEAK"
  if mkdir "$cache.lock" 2> /dev/null; then
    sleep 0.5
    mkdir -p "$cache"
    touch "$cache/warm-$config"
    rmdir "$cache.lock"
  else
    printf 'overlap %s\\n' "$file" >> "$BUN_OVERLAPS"
  fi
  rmdir "$DEV_RUNNING/$$"
fi
case "$file" in
  *pool-*)
    # Counts the files running at once, and the browser files among them.
    mkdir "$POOL_RUNNING/all-$$"
    ls "$POOL_RUNNING" | grep -c '^all-' >> "$POOL_PEAK"
    if grep -qE 'from "playwright"|requireBrowserLane\\(' "$file"; then
      mkdir "$POOL_RUNNING/browser-$$"
      ls "$POOL_RUNNING" | grep -c '^browser-' >> "$BROWSER_PEAK"
      sleep 0.4
      rmdir "$POOL_RUNNING/browser-$$"
    else
      sleep 0.4
    fi
    rmdir "$POOL_RUNNING/all-$$"
    echo "(pass) $file"; exit 0 ;;
  *contended*)
    # Times out beside the others on its first run and passes alone, as composer-footer-plain did.
    stamp="$BUN_CALLS.$(basename "$file")"
    if [ ! -f "$stamp" ]; then touch "$stamp"; sleep 60; fi
    echo "(pass) $file alone"; exit 0 ;;
  *retry-hang*)
    if [ -f "$BUN_CALLS.retry" ]; then sleep 60; fi
    touch "$BUN_CALLS.retry"
    echo "(fail) first attempt assertion"; exit 1 ;;
  *notice-flood*)
    printf '::notice title=browser-flood::%*s\n' 350000 ''
    exit 0 ;;
  *flood*)
    # One very long line models a browser diagnostic burst; the assertion at the end must still
    # survive the runner's bounded public display and the retry's raw artifact copy.
    printf '%*s' 2000000 '' | tr ' ' F
    printf '\n(fail) inspector-dead-clicks sentinel\n'
    exit 1 ;;
  *timed-out-once*|*timed-out-then-fail*|*timed-out-overrun-retry*)
    # A timeout without the wait: exit 124 is what the runner's per-file limit reports.
    stamp="$BUN_CALLS.$(basename "$file")"
    if [ ! -f "$stamp" ]; then touch "$stamp"; echo "killed beside the others"; exit 124; fi
    case "$file" in
      *then-fail*) echo "(fail) still broken alone"; exit 1 ;;
      *overrun-retry*)
        # Its retry runs to its limit and past it: it waits for the runner's TERM at the limit, not
        # for a clock, then holds 3 s of the 10 s kill grace. The perl stand-in's whole-second deadline
        # can send TERM about 1 s early, so the retry costs at least 4 s, two 2 s limits, however
        # loaded the host is.
        trap 'sleep 3; exit 0' TERM
        sleep 60 &
        wait
        exit 0 ;;
    esac
    echo "(pass) $file alone"; exit 0 ;;
  *tally-fail*)
    # A red file that still ran to its end: bun prints its closing tally after the failure.
    echo "(fail) old base assertion"; echo " 1 pass"; echo " 1 fail"; echo "Ran 2 tests across 1 file. [3.00ms]"
    exit 1 ;;
  *engine-skip*)
    # A browser file whose engine did not launch: every test skips and bun exits 0 (probeEngineOrSkip).
    printf 'b: skipping, webkit did not launch here (Executable does not exist)\\n(skip) b\\n\\n 0 pass\\n 1 skip\\n 0 fail\\n'
    exit 0 ;;
  *ran-one*) printf '(pass) real\\n\\n 1 pass\\n 0 fail\\nRan 1 tests across 1 file.\\n'; exit 0 ;;
  *fail-slow*) sleep 1; echo "(fail) a slow broken test"; exit 1 ;;
  *hang*) sleep 60 ;;
  *slow*) sleep 3; echo "(pass) $file" ;;
  *fail*) echo "(fail) a broken test"; exit 1 ;;
  *) echo "(pass) $file" ;;
esac
"""


_SHARED_PATH_WITHOUT_TIMEOUT: str | None = None


def path_without_timeout(_temp=None):
    """A PATH with the tools the runner needs and no `timeout`/`gtimeout`, as on a stock Mac.

    The fleet Macs (cmux-lawrence-2, nx-remote jobs) have no coreutils `timeout`, so the
    runner must keep its per-file limit without it.
    """
    global _SHARED_PATH_WITHOUT_TIMEOUT
    if _SHARED_PATH_WITHOUT_TIMEOUT is None:
        farm = pathlib.Path(tempfile.mkdtemp(prefix="cmux-webviews-no-timeout-"))
        creator_pid = os.getpid()
        atexit.register(lambda path=farm, pid=creator_pid: os.getpid() == pid and shutil.rmtree(path, True))
        for name in ("bash", "git", "xargs", "tr", "wc", "sort", "cat", "mktemp", "rm", "getconf",
                     "sleep", "perl", "dirname", "env", "grep", "mkdir", "rmdir", "basename"):
            found = shutil.which(name)
            if found:
                (farm / name).symlink_to(found)
        _SHARED_PATH_WITHOUT_TIMEOUT = str(farm)
    return _SHARED_PATH_WITHOUT_TIMEOUT


class PerFileRunner(unittest.TestCase):
    def run_runner(self, files, without_timeout=False, contents=None, shard=None, shard_count=None, extra_env=None, args=(),
                   uname=None, no_bun=False, fake_bun=FAKE_BUN, programs=None):
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        web = temp / "webviews"
        for name in files:
            path = web / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text((contents or {}).get(name, ""), encoding="utf-8")
        (web / "src" / "helper.ts").parent.mkdir(parents=True, exist_ok=True)
        (web / "src" / "helper.ts").write_text("", encoding="utf-8")
        subprocess.run(["git", "init", "-q", str(temp)], check=True)
        subprocess.run(["git", "-C", str(temp), "add", "-A"], check=True)
        bin_dir = temp / "bin"
        bin_dir.mkdir()
        if not no_bun:
            (bin_dir / "bun").write_text(fake_bun, encoding="utf-8")
            (bin_dir / "bun").chmod(0o755)
        if uname is not None:
            # The host the runner believes it is on (`uname -s`), whatever runs this test.
            (bin_dir / "uname").write_text(f"#!/usr/bin/env bash\necho {uname}\n", encoding="utf-8")
            (bin_dir / "uname").chmod(0o755)
        for name, script in (programs or {}).items():
            (bin_dir / name).write_text(script, encoding="utf-8")
            (bin_dir / name).chmod(0o755)
        calls = temp / "calls"
        self.calls_file = calls
        calls.write_text("", encoding="utf-8")
        self.overlaps = temp / "overlaps"
        self.overlaps.write_text("", encoding="utf-8")
        self.dev, self.peak, running = temp / "dev", temp / "peak", temp / "running"
        self.dev.write_text("", encoding="utf-8")
        self.peak.write_text("", encoding="utf-8")
        running.mkdir()
        self.pool_peak, self.browser_peak, pool_running = temp / "pool-peak", temp / "browser-peak", temp / "pool-running"
        self.pool_peak.write_text("", encoding="utf-8")
        self.browser_peak.write_text("", encoding="utf-8")
        pool_running.mkdir()
        (web / "node_modules").mkdir(exist_ok=True)
        if getattr(self, "web_hook", None):
            self.web_hook(web)
        self.shared_cache = web / "node_modules" / ".vite"
        system_path = path_without_timeout(temp) if without_timeout or no_bun else os.environ["PATH"]
        base_env = {k: v for k, v in os.environ.items() if k not in ("CMUX_BROWSER_TESTS", "GITHUB_ACTIONS")}
        env = {**base_env, "PATH": f"{bin_dir}:{system_path}", "BUN_CALLS": str(calls),
               "BUN_OVERLAPS": str(self.overlaps), "SHARED_VITE_CACHE": str(web / "node_modules" / ".vite"),
               "BUN_DEV": str(self.dev), "BUN_PEAK": str(self.peak), "DEV_RUNNING": str(running),
               "POOL_PEAK": str(self.pool_peak), "BROWSER_PEAK": str(self.browser_peak),
               "POOL_RUNNING": str(pool_running),
               "CMUX_WEB_TEST_FILE_TIMEOUT": "2", "CMUX_WEB_TEST_JOBS": "8",
               # The runner starts `ip monitor` wherever `ip` is installed (CI runners have it, many laptops do
               # not), and its netmon.log lands among the raw logs: off here, on in the one test that checks it.
               "CMUX_WEB_TEST_NETMON": "0",
               # These tests read each file's first run; scripts/ci/tests/run-webviews-tests-retry.test.sh
               # covers the rerun of a failed file.
               "CMUX_WEB_TEST_RETRIES": "0"}
        if shard is not None:
            env["CMUX_WEB_TEST_SHARD"] = str(shard)
            env["CMUX_WEB_TEST_SHARD_COUNT"] = str(shard_count)
        env.update(extra_env or {})
        started = time.monotonic()
        result = subprocess.run(["bash", str(RUNNER), *args], cwd=web, env=env, capture_output=True, text=True, timeout=40)
        return result, time.monotonic() - started, sorted(calls.read_text(encoding="utf-8").split())

    def test_a_stuck_file_is_named_and_fails_without_hanging(self):
        files = ["test/a.test.ts", "test/hang.test.tsx", "src/pages/fail.test.ts", "src/b.test.tsx"]
        result, elapsed, calls = self.run_runner(files)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertLess(elapsed, 20, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in files))
        self.assertRegex(output, r"TIMEOUT[^\n]*test/hang\.test\.tsx")
        self.assertRegex(output, r"FAIL[^\n]*src/pages/fail\.test\.ts")
        self.assertNotRegex(output, r"(FAIL|TIMEOUT)[^\n]*test/a\.test\.ts")
        self.assertIn("(fail) a broken test", output)

    def test_a_runner_without_bun_fails_before_any_file_and_records_no_verdicts(self):
        # Hetzner pool slots whose setup-bun failed EACCES ran every file without bun and wrote 628-1,032
        # file-level reds a shard into the base history (batch 46040477174 shard 4, tick 46023562151 shards 6-7).
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        verdicts = temp / "results.json"
        files = ["test/a.test.ts", "src/b.test.tsx"]
        result, elapsed, calls = self.run_runner(files, no_bun=True, extra_env={"CMUX_WEB_TEST_RESULTS": str(verdicts)})
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 3, output)
        self.assertIn("::error::", output)
        self.assertIn("no bun on PATH", output)
        self.assertEqual(calls, [], output)
        self.assertFalse(verdicts.exists(), output)
        self.assertLess(elapsed, 10, output)

    def test_a_host_without_timeout_still_runs_and_limits_each_file(self):
        files = ["test/a.test.ts", "test/hang.test.tsx", "src/b.test.tsx"]
        result, elapsed, calls = self.run_runner(files, without_timeout=True)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertLess(elapsed, 20, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in files))
        self.assertRegex(output, r"TIMEOUT[^\n]*test/hang\.test\.tsx")
        self.assertNotRegex(output, r"(FAIL|TIMEOUT)[^\n]*test/a\.test\.ts")
        self.assertNotRegex(output, r"(FAIL|TIMEOUT)[^\n]*src/b\.test\.tsx")

    def test_a_declared_long_file_cannot_exceed_the_runner_hard_limit(self):
        result, elapsed, calls = self.run_runner(
            ["test/slow.test.ts"],
            contents={"test/slow.test.ts": "// cmux-web-test-timeout: 3000\n"},
            extra_env={"CMUX_WEB_TEST_MAX_FILE_TIMEOUT": "1"},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertLess(elapsed, 3, output)
        self.assertIn("TIMEOUT test/slow.test.ts", output)
        self.assertEqual(calls, ["./test/slow.test.ts"])

    def test_a_timeout_on_its_retry_stays_a_timeout(self):
        """A file that times out again alone is a TIMEOUT: never a pass, never a named failure."""
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        result, _, calls = self.run_runner(
            ["test/hang.test.ts"],
            extra_env={"CMUX_WEB_TEST_RETRIES": "1", "CMUX_WEB_TEST_RESULTS": str(results_path)},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(calls, ["./test/hang.test.ts"] * 2, output)
        self.assertIn("RETRY test/hang.test.ts after its timeout", output)
        self.assertIn("TIMEOUT test/hang.test.ts (limit 2s)", output)
        self.assertNotIn("passed only when run alone", output)
        self.assertEqual(json.loads(results_path.read_text()), {"test/hang.test.ts": False})

    def test_each_timed_out_file_gets_its_own_retry_outside_the_shared_budget(self):
        """#27130's shard 4: two files timed out beside the others and were never retried, while
        failed files spent the shared retry budget. Each timed-out file now gets one retry alone,
        whatever the failed files' budget and retry count left."""
        files = ["test/0-fail-slow.test.ts", "test/1-fail-slow.test.ts",
                 "test/a-contended.test.ts", "test/b-contended.test.ts"]
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "1", "CMUX_WEB_TEST_RETRY_BUDGET": "1",
                       "CMUX_WEB_TEST_TIMEOUT_RETRY_BUDGET": "10"},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)  # the fail-slow files stay red
        self.assertEqual(calls.count("./test/a-contended.test.ts"), 2, output)
        self.assertEqual(calls.count("./test/b-contended.test.ts"), 2, output)
        self.assertIn("passed only when run alone", output)
        self.assertIn("  test/a-contended.test.ts (first run: TIMEOUT)", output)
        self.assertIn("  test/b-contended.test.ts (first run: TIMEOUT)", output)
        self.assertNotRegex(output, r"(FAIL|TIMEOUT) test/[ab]-contended\.test\.ts \(limit")
        for file in files[:2]:
            # A FAIL says it never reached its limit, so the summary never reads as a timeout.
            self.assertRegex(output, rf"FAIL {re.escape(file)} \(limit \d+s, not reached: its tests failed\)")

    def test_timeout_retries_start_only_when_their_whole_limit_fits_their_budget(self):
        result, _, calls = self.run_runner(
            ["test/a-hang.test.ts", "test/b-hang.test.ts"],
            extra_env={"CMUX_WEB_TEST_RETRIES": "1", "CMUX_WEB_TEST_TIMEOUT_RETRY_BUDGET": "3"},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        # The first retry uses its whole 2 s limit of the 3 s budget; the second no longer fits.
        self.assertEqual(len(calls), 3, output)
        self.assertEqual(output.count("RETRY "), 1, output)
        self.assertIn("cannot fit", output)
        self.assertIn("TIMEOUT test/a-hang.test.ts (limit 2s)", output)
        self.assertIn("TIMEOUT test/b-hang.test.ts (limit 2s)", output)

    def test_every_timed_out_file_gets_its_retry_by_default(self):
        """Job 123436110075 (#27007's shard 1): 12 files timed out 32 wide, a fixed 240 s timeout
        retry budget fit three 120 s retries, and the other 7 stayed TIMEOUT though each passed
        alone. With no budget set, every timed-out file's whole limit is budgeted; one that still
        fails alone stays red."""
        files = [f"test/{index}-timed-out-once.test.ts" for index in range(3)] + ["test/timed-out-then-fail.test.ts"]
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        # Their 250 s limits sum past the old fixed 240 s; the fake reports its timeout at once.
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_FILE_TIMEOUT": "250",
                       "CMUX_WEB_TEST_RESULTS": str(results_path)},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)  # the file that fails alone stays red
        for file in files:
            self.assertEqual(calls.count(f"./{file}"), 2, output)
        self.assertNotIn("cannot fit", output)
        for file in files[:3]:
            self.assertIn(f"  {file} (first run: TIMEOUT)", output)
            self.assertNotRegex(output, rf"(FAIL|TIMEOUT) {file} \(limit")
        self.assertIn("FAIL test/timed-out-then-fail.test.ts (limit 250s, not reached: its tests failed)", output)
        self.assertIn("1 failed or timed out (4 retried alone, 3 passed alone)", output)
        self.assertEqual(json.loads(results_path.read_text())["test/timed-out-then-fail.test.ts > still broken alone"],
                         False, output)

    def base_reds(self, red, inputs="base-key"):
        path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "base-reds.json"
        path.write_text(json.dumps({"sha": "b" * 40, "inputs": inputs, "red": red}), encoding="utf-8")
        return str(path)

    def test_a_file_red_on_the_base_skips_its_alone_retry_and_a_head_only_red_is_still_retried(self):
        """Run 43374261361's shard 2 spent 10 of its 25 min retrying three files alone that its base push
        had red too (agent-pane-send-motion-contract timed out at 600 s on its first run and again on its
        retry), and react-apps-base-check then judged all three red on the base. A file whose every
        first-run red is red on the base's push goes to that check with its first run; a red only the
        head has is still retried alone."""
        files = ["test/base-fail.test.ts", "test/base-hang.test.ts", "test/head-fail.test.ts"]
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        reds = self.base_reds(["test/base-fail.test.ts > a broken test", "test/base-hang.test.ts",
                               "test/other.test.ts > red on the base only"])
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                       "CMUX_WEB_TEST_RESULTS": str(results_path), "CMUX_WEB_TEST_BASE_REDS": reds},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(calls.count("./test/base-fail.test.ts"), 1, output)
        self.assertEqual(calls.count("./test/base-hang.test.ts"), 1, output)
        self.assertEqual(calls.count("./test/head-fail.test.ts"), 2, output)
        self.assertIn("NO RETRY FAIL test/base-fail.test.ts", output)
        self.assertIn("NO RETRY TIMEOUT test/base-hang.test.ts", output)
        self.assertIn("RETRY test/head-fail.test.ts (remaining budget", output)
        self.assertIn("(1 retried alone, 0 passed alone)", output)
        self.assertIn("so not retried (react-apps-base-check judges them): 2", output)
        # The base check judges the first run's reds, as it would have judged the retry's.
        self.assertEqual(json.loads(results_path.read_text()), {
            "test/base-fail.test.ts > a broken test": False, "test/base-hang.test.ts": False,
            "test/head-fail.test.ts > a broken test": False}, output)

    def test_a_retry_pool_settles_reds_and_sends_only_unsettled_ones_alone(self):
        """CMUX_WEB_TEST_RETRY_POOL: red files run again a few at a time before any alone retry. A pooled pass is a
        retry pass; a FAIL naming the same tests as its first run stays red with no alone retry (108 of 113 alone
        retries in 14 shard logs after #49329 did exactly that); a file whose pooled run differs (here: a timeout,
        then a named failure) still gets its alone retry, and only that last run counts."""
        files = ["test/x-fail.test.ts", "test/y-contended.test.ts", "test/timed-out-then-fail.test.ts"]
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                       "CMUX_WEB_TEST_RETRY_POOL": "3", "CMUX_WEB_TEST_RESULTS": str(results_path)},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("RETRY POOL: 3 red files again, 3 at a time", output)
        self.assertEqual(calls.count("./test/x-fail.test.ts"), 2, output)
        self.assertEqual(calls.count("./test/y-contended.test.ts"), 2, output)
        self.assertEqual(calls.count("./test/timed-out-then-fail.test.ts"), 3, output)
        self.assertIn("NO ALONE RETRY FAIL test/x-fail.test.ts", output)
        self.assertIn("RETRY test/timed-out-then-fail.test.ts after its timeout", output)
        self.assertIn("  test/y-contended.test.ts (first run: TIMEOUT; passed beside other retries)", output)
        self.assertIn("red again on the same tests, so not retried alone: 1", output)
        self.assertEqual(json.loads(results_path.read_text()), {
            "test/x-fail.test.ts > a broken test": False, "test/y-contended.test.ts": True,
            "test/timed-out-then-fail.test.ts > still broken alone": False}, output)

    def test_no_retry_pool_keeps_every_retry_alone(self):
        files = ["test/x-fail.test.ts", "test/y-contended.test.ts"]
        result, _, calls = self.run_runner(
            files, extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60"})
        output = result.stdout + result.stderr
        self.assertNotIn("RETRY POOL", output)
        self.assertEqual(calls.count("./test/x-fail.test.ts"), 2, output)
        self.assertIn("(2 retried alone, 1 passed alone)", output)

    def test_a_file_with_one_red_the_base_lacks_is_still_retried(self):
        """Only a file whose every first-run red is red on the base skips its retry: one more red the base has
        green may be the change's own, and its alone retry is what passes a contention flake."""
        files = ["test/a-fail.test.ts", "test/b-timed-out-once.test.ts"]
        # a-fail's name, b's file-level timeout: neither is among these.
        reds = self.base_reds(["test/a-fail.test.ts > another test", "test/b-timed-out-once.test.ts > a test"])
        result, _, calls = self.run_runner(
            files, extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                              "CMUX_WEB_TEST_BASE_REDS": reds})
        output = result.stdout + result.stderr
        for file in files:
            self.assertEqual(calls.count(f"./{file}"), 2, output)
        self.assertNotIn("NO RETRY", output)
        self.assertIn("  test/b-timed-out-once.test.ts (first run: TIMEOUT)", output)

    def test_unreadable_base_reds_retry_every_red_file(self):
        """Fail safe: base reds that are missing, empty, unreadable or keyless skip no retry."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (temp / "garbage.json").write_text("{not json", encoding="utf-8")
        (temp / "empty.json").write_text("", encoding="utf-8")
        (temp / "keyless.json").write_text(json.dumps({"red": ["test/base-fail.test.ts > a broken test"]}),
                                           encoding="utf-8")
        for reds in [str(temp / "missing.json"), str(temp / "garbage.json"), str(temp / "empty.json"),
                     str(temp / "keyless.json"), ""]:
            result, _, calls = self.run_runner(
                ["test/base-fail.test.ts"],
                extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                           "CMUX_WEB_TEST_BASE_REDS": reds})
            output = result.stdout + result.stderr
            self.assertEqual(calls.count("./test/base-fail.test.ts"), 2, f"{reds}: {output}")
            self.assertNotIn("NO RETRY", output)

    def test_the_retry_breaker_stops_alone_retries_once_its_first_ones_all_fail_again(self):
        """Shard 1 of run 44987019885 retried 38 red files alone over 23 min and none passed; 8 sampled long shards
        passed 7 of 88. Once CMUX_WEB_TEST_RETRY_BREAKER retries have run with no pass, the rest keep their first run
        (marked retry-skipped, so the base check judges them as unretried) and the summary says how many and why."""
        files = [f"test/{index}-fail.test.ts" for index in range(4)] + ["test/hang.test.ts"]
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        step_summary = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "step-summary.md"
        result, _, calls = self.run_runner(
            files, extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                              "CMUX_WEB_TEST_RETRY_BREAKER": "2", "CMUX_WEB_TEST_RESULTS": str(results_path),
                              "GITHUB_STEP_SUMMARY": str(step_summary)})
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(len(calls), len(files) + 2, output)
        self.assertEqual(output.count("(CMUX_WEB_TEST_RETRY_BREAKER); react-apps-base-check judges it"), 3, output)
        self.assertIn("5 failed or timed out (2 retried alone, 0 passed alone)", output)
        line = ("alone retries skipped: 3, since the last 2 alone retries in a row all failed again (not contention; "
                "react-apps-base-check judges them; CMUX_WEB_TEST_RETRY_BREAKER=0 retries every red file)")
        self.assertIn(line, output)
        self.assertIn(line, step_summary.read_text(encoding="utf-8"))
        for file in files:
            self.assertRegex(output, rf"(FAIL|TIMEOUT) {file} \(limit", output)
        states = json.loads(results_path.read_text())
        self.assertTrue(all(ok is False for ok in states.values()), states)

    def test_the_retry_breaker_keeps_retrying_once_a_retry_passes_alone_and_is_off_by_default(self):
        """A pass among the first retries is contention: every red file keeps its alone retry. Unset or 0, every red
        file is retried as before."""
        files = [f"test/{index}-timed-out-once.test.ts" for index in range(3)] + ["test/fail.test.ts"]
        for breaker in ("2", "0", None):
            env = {"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60"}
            if breaker is not None:
                env["CMUX_WEB_TEST_RETRY_BREAKER"] = breaker
            result, _, calls = self.run_runner(files, extra_env=env)
            output = result.stdout + result.stderr
            for file in files:
                self.assertEqual(calls.count(f"./{file}"), 2, f"{breaker}: {output}")
            self.assertNotIn("NO RETRY", output)
            self.assertNotIn("alone retries skipped", output)
            self.assertIn("1 failed or timed out (4 retried alone, 3 passed alone)", output)
        # Every one red: off, every file is retried.
        result, _, calls = self.run_runner([f"test/{index}-fail.test.ts" for index in range(4)],
                                           extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
                                                      "CMUX_WEB_TEST_RETRY_BREAKER": "0"})
        self.assertEqual(len(calls), 8, result.stdout + result.stderr)

    def test_the_retry_pool_runs_inside_the_retry_breaker(self):
        """Both on (a pull request shard): the pool settles what it can first; a file red again on the same tests is
        not an alone retry, so it does not move the breaker. The files the pool leaves unsettled go alone until the
        breaker's first retries all fail again; a pooled pass is a retry pass, so it keeps the breaker off."""
        unsettled = ["test/a-timed-out-then-fail.test.ts", "test/b-timed-out-then-fail.test.ts"]
        env = {"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "60",
               "CMUX_WEB_TEST_RETRY_POOL": "3", "CMUX_WEB_TEST_RETRY_BREAKER": "1"}
        result, _, calls = self.run_runner(["test/x-fail.test.ts"] + unsettled, extra_env=env)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("RETRY POOL: 3 red files again, 3 at a time", output)
        self.assertIn("NO ALONE RETRY FAIL test/x-fail.test.ts", output)
        self.assertEqual(calls.count("./test/x-fail.test.ts"), 2, output)
        # The first unsettled file to finish its first run goes alone and fails again; the breaker stops the other.
        self.assertEqual(sorted(calls.count(f"./{file}") for file in unsettled), [2, 3], output)
        self.assertRegex(output, r"NO RETRY TIMEOUT test/[ab]-timed-out-then-fail\.test\.ts: the last 1 alone "
                                 r"retries all failed again")
        self.assertIn("alone retries skipped: 1, since the last 1 alone retries in a row all failed again", output)
        # A pooled pass is not an alone retry: it no longer keeps the breaker off (11-26 logs: 13 alone retries ran after
        # the last pass, 1 of 13 passed). The streak of failed alone retries is what trips it.
        result, _, calls = self.run_runner(["test/x-fail.test.ts", "test/y-contended.test.ts"] + unsettled,
                                           extra_env=env)
        output = result.stdout + result.stderr
        self.assertIn("  test/y-contended.test.ts (first run: TIMEOUT; passed beside other retries)", output)
        self.assertEqual(sorted(calls.count(f"./{file}") for file in unsettled), [2, 3], output)
        self.assertIn("alone retries skipped: 1, since the last 1 alone retries in a row all failed again", output)

    def test_ci_turns_the_retry_breaker_on_for_pull_request_shards_only(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("CMUX_WEB_TEST_RETRY_BREAKER: ${{ github.event_name == 'pull_request' && "
                      "(vars.CMUX_WEB_TEST_RETRY_BREAKER || '5') || '0' }}", text)

    def test_ci_hands_a_pull_request_shard_its_base_reds(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        step = text[text.index("      - name: Test webviews\n"):]
        step = step[: step.index("\n      - name:", 10)]
        self.assertIn("CMUX_WEB_TEST_BASE_REDS: ${{ github.event_name == 'pull_request' && "
                      "format('{0}/webviews-durations/base-reds.json', runner.temp) || '' }}", step)
        scope = text[text.index("  web-subarea-scope:\n"):text.index("\n  web-typecheck:\n")]
        self.assertIn("actions: read", scope)
        self.assertIn("webviews_test_history.py known-reds", scope)
        self.assertIn("${{ runner.temp }}/webviews-durations/base-reds.json", scope)

    def test_a_retry_running_to_its_limit_costs_the_next_file_nothing(self):
        """A retry's kill grace and upkeep run past its limit; a budget summed from the limits then
        had too little left for the last file's retry. Each file's retry runs to its limit and 3 s
        into the kill grace (it waits for the runner's TERM, so no wall-clock race decides it: a 1.9 s
        sleep inside the 2 s limit timed out on loaded glaeda Macs). Both overrun, so whichever
        retries first, the other still gets its retry."""
        files = ["test/a-timed-out-overrun-retry.test.ts", "test/b-timed-out-overrun-retry.test.ts"]
        result, _, calls = self.run_runner(files, extra_env={"CMUX_WEB_TEST_RETRIES": "60"})
        output = result.stdout + result.stderr
        for file in files:
            self.assertEqual(calls.count(f"./{file}"), 2, output)
            self.assertIn(f"TIMEOUT {file} (limit 2s)", output)
        self.assertNotIn("cannot fit", output)
        self.assertEqual(output.count("RETRY "), 2, output)

    def test_no_retry_runs_past_the_retry_deadline(self):
        """CMUX_WEB_TEST_RETRY_DEADLINE keeps the step inside its job's timeout-minutes: a timeout
        retry whose limit does not fit before it stays TIMEOUT, and a failed file keeps its failure."""
        files = ["test/a-timed-out-once.test.ts", "test/b-fail.test.ts"]
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_FILE_TIMEOUT": "250",
                       # short knob: tests retry deadline exhaustion (0 = already elapsed) against stubbed bun runner
                       "CMUX_WEB_TEST_RETRY_DEADLINE": "0"},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(calls, ["./test/a-timed-out-once.test.ts", "./test/b-fail.test.ts"], output)
        self.assertIn("retry deadline", output)
        self.assertIn("TIMEOUT test/a-timed-out-once.test.ts (limit 250s)", output)
        self.assertIn("FAIL test/b-fail.test.ts (limit 250s, not reached: its tests failed)", output)

    def test_no_retries_means_no_timeout_retry(self):
        result, _, calls = self.run_runner(["test/a-contended.test.ts"], extra_env={"CMUX_WEB_TEST_RETRIES": "0"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/a-contended.test.ts"])

    def test_serial_retries_have_a_shared_time_budget(self):
        files = [f"test/{index}-fail-slow.test.ts" for index in range(4)]
        result, _, calls = self.run_runner(
            files,
            extra_env={"CMUX_WEB_TEST_RETRIES": "60", "CMUX_WEB_TEST_RETRY_BUDGET": "1"},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertLess(len(calls), 8, output)
        for file in files:
            self.assertIn(f"FAIL {file}", output)
        self.assertIn("retry budget exhausted", output)

    def test_a_retry_cannot_outlive_the_remaining_shared_budget(self):
        # The runner's budget counts whole seconds (bash SECONDS): a 1 s budget let a second
        # tick before the retry's check leave 0 s and start no retry (run 41462610513). 3 s
        # leaves room for that tick and a loaded runner; the file's own 20 s limit is far past
        # it, so the elapsed bound shows the budget, not the limit, cut the hanging retry.
        budget = 3
        results_path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "results.json"
        result, elapsed, calls = self.run_runner(
            ["test/retry-hang.test.ts"],
            contents={"test/retry-hang.test.ts": "// cmux-web-test-timeout: 20\n"},
            extra_env={"CMUX_WEB_TEST_RETRIES": "1", "CMUX_WEB_TEST_RETRY_BUDGET": str(budget),
                       "CMUX_WEB_TEST_RESULTS": str(results_path)},
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertLess(elapsed, budget + 5, output)
        self.assertEqual(calls, ["./test/retry-hang.test.ts"] * 2)
        self.assertIn("TIMEOUT test/retry-hang.test.ts", output)

        self.assertEqual(json.loads(results_path.read_text()), {
            "test/retry-hang.test.ts > first attempt assertion": False,
        }, "an incomplete retry must preserve the named first failure")

    def run_states(self, files, extra_env):
        out = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        result, _, calls = self.run_runner(files, extra_env={
            **extra_env, "CMUX_WEB_TEST_RESULTS": str(out / "results.json"),
            "CMUX_WEB_TEST_STATES": str(out / "results.json.states")})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads((out / "results.json.states").read_text()), calls, result.stdout + result.stderr

    def test_a_retry_the_budget_skipped_leaves_the_file_incomplete(self):
        """#34017: with the retry skipped, the log holds only the first run, whose closing tally must not stand as
        proof that a retry ran to its end. The bisect's probe_verdict would read the file as green."""
        file = "test/a-tally-fail.test.ts"
        states, calls, output = self.run_states([file], {"CMUX_WEB_TEST_RETRIES": "60",
                                                         "CMUX_WEB_TEST_RETRY_BUDGET": "0"})
        self.assertEqual(calls, ["./" + file], output)
        self.assertIn("retry budget exhausted", output)
        self.assertEqual(states[file], {"result": "FAIL", "completed": False, "retry": "skipped"})

        # The retry cap skips the other red file's retry the same way; the retried one's retry ran to its end. Files
        # run in parallel, so which red comes first (and takes the one retry) is up to timing.
        files = ["test/a-tally-fail.test.ts", "test/b-tally-fail.test.ts"]
        states, calls, output = self.run_states(files, {"CMUX_WEB_TEST_RETRIES": "1"})
        retried = [f for f in files if calls.count("./" + f) == 2]
        self.assertEqual(len(retried), 1, output)
        self.assertEqual(sorted(calls), sorted(["./" + f for f in files] + ["./" + retried[0]]), output)
        skipped = next(f for f in files if f not in retried)
        self.assertEqual(states[retried[0]], {"result": "FAIL", "completed": True})
        self.assertEqual(states[skipped], {"result": "FAIL", "completed": False, "retry": "skipped"})

        # Retries off: the first run is the file's only run, so its tally stands.
        states, _, output = self.run_states([file], {"CMUX_WEB_TEST_RETRIES": "0"})
        self.assertEqual(states[file], {"result": "FAIL", "completed": True}, output)

    def test_a_flood_is_bounded_but_raw_retry_logs_and_named_failure_are_kept(self):
        raw_logs = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        results_path = raw_logs / "results.json"
        result, _, calls = self.run_runner(
            ["test/inspector-dead-clicks-flood.test.ts"],
            extra_env={
                "CMUX_WEB_TEST_RETRIES": "1",
                "CMUX_WEB_TEST_LOG_DISPLAY_BYTES": "4096",
                "CMUX_WEB_TEST_RAW_LOG_DIR": str(raw_logs / "raw"),
                "CMUX_WEB_TEST_RESULTS": str(results_path),
            },
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(calls, ["./test/inspector-dead-clicks-flood.test.ts"] * 2)
        self.assertLess(len(output.encode()), 12_000, output)
        self.assertIn("output truncated; complete log is in the configured webviews raw-log artifact", output)
        self.assertIn("(fail) inspector-dead-clicks sentinel", output)
        self.assertEqual(
            json.loads(results_path.read_text()),
            {"test/inspector-dead-clicks-flood.test.ts > inspector-dead-clicks sentinel": False},
        )
        logs = list((raw_logs / "raw").glob("*.log"))
        self.assertEqual(len(logs), 1, logs)
        raw = logs[0].read_bytes()
        self.assertGreater(len(raw), 4_000_000, len(raw))
        self.assertIn(b"(fail) inspector-dead-clicks sentinel", raw)

    def test_a_passing_annotation_flood_is_bounded(self):
        result, _, calls = self.run_runner(
            ["test/browser-notice-flood.test.ts"],
            extra_env={"CMUX_WEB_TEST_LOG_DISPLAY_BYTES": "4096"},
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, ["./test/browser-notice-flood.test.ts"])
        self.assertLess(len(output.encode()), 12_000, output)
        self.assertIn("::notice title=browser-flood", output)
        self.assertIn("output truncated; complete log remains in the runner's per-file log", output)

    def test_retry_budget_expiring_during_limit_lookup_starts_no_retry(self):
        system_head = shutil.which("head")
        def delay_limit_lookup(web):
            head = web.parent / "bin/head"
            head.write_text("#!/usr/bin/env bash\n"
                            'if [ -f "$BUN_CALLS.retry" ] && [ ! -f "$BUN_CALLS.delayed" ]; then\n'
                            '  touch "$BUN_CALLS.delayed"; sleep 2\nfi\n'
                            f'exec "{system_head}" "$@"\n')
            head.chmod(0o755)
        self.web_hook = delay_limit_lookup
        result, _, calls = self.run_runner(
            ["test/retry-hang.test.ts"],
            contents={"test/retry-hang.test.ts": "// cmux-web-test-timeout: 4\n"},
            extra_env={"CMUX_WEB_TEST_RETRIES": "1", "CMUX_WEB_TEST_RETRY_BUDGET": "1"},
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/retry-hang.test.ts"], result.stdout + result.stderr)

    def test_passing_files_pass(self):
        result, _, calls = self.run_runner(["test/a.test.ts", "src/b.test.tsx"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./src/b.test.tsx", "./test/a.test.ts"])

    def test_a_focused_list_runs_only_those_files(self):
        """scripts/ci/car_guards.py passes the focused tests a car selects."""
        files = ["test/a.test.ts", "test/fail.test.ts", "src/b.test.tsx"]
        result, _, calls = self.run_runner(files, extra_env={"CMUX_WEB_TEST_FILES": "src/b.test.tsx\ntest/a.test.ts\n"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./src/b.test.tsx", "./test/a.test.ts"])

    def test_files_passed_at_the_previous_head_are_not_run_again_and_are_passed_on(self):
        """ci-web.yml hands a newer head's shard the files it may reuse; the passes go on to the next head."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        reused, passed = temp / "reused", temp / "passed"
        reused.write_text("test/a.test.ts\ntest/gone.test.ts\n", encoding="utf-8")
        passed.write_text("", encoding="utf-8")
        files = ["test/a.test.ts", "test/fail.test.ts", "src/b.test.tsx"]
        result, _, calls = self.run_runner(files, extra_env={"CMUX_WEB_TEST_REUSED": str(reused),
                                                             "CMUX_WEB_TEST_PASSED_OUT": str(passed)})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(calls, ["./src/b.test.tsx", "./test/fail.test.ts"])
        self.assertIn("REUSED test/a.test.ts", result.stdout)
        self.assertEqual(sorted(passed.read_text(encoding="utf-8").split()), ["src/b.test.tsx", "test/a.test.ts"])

    def test_a_shard_whose_every_file_is_reused_passes_without_running_any(self):
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        reused, out = temp / "reused", temp / "head.json"
        reused.write_text("test/a.test.ts\n", encoding="utf-8")
        result, _, calls = self.run_runner(["test/a.test.ts"], extra_env={"CMUX_WEB_TEST_REUSED": str(reused),
                                                                          "CMUX_WEB_TEST_RESULTS": str(out)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, [])
        self.assertTrue(out.exists())

    def test_netmon_does_not_leak_fds_or_pollute_list_outputs(self):
        """ip monitor starts only for real test runs, closes caller pipes, and stops cleanly on exit (#7863 regression)."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        ip_log = temp / "ip-started"
        # One process, like the real `ip monitor`: the runner's terminate() reaches the sleep itself. A bash that
        # ran `sleep` as a child would die and leave the sleep holding the pipe for 60 s.
        fake_ip = f"#!/usr/bin/env bash\necho $$ >> {str(ip_log)!r}\nexec sleep 60\n"
        # The fake ip goes beside the fake bun: a PATH of its own in extra_env would drop the fake bun's folder.
        env = {"CMUX_WEB_TEST_NETMON": "1"}

        # LIST_ONLY and LIST_ALL_SHARDS must neither start ip monitor nor pollute stdout.
        listed, elapsed, _ = self.run_runner(
            ["test/a.test.ts"],
            extra_env={**env, "CMUX_WEB_TEST_LIST_ONLY": "1"}, programs={"ip": fake_ip},
        )
        self.assertEqual(listed.returncode, 0, listed.stdout + listed.stderr)
        self.assertEqual(listed.stdout.splitlines(), ["test/a.test.ts"])
        self.assertLess(elapsed, 15)
        self.assertFalse(ip_log.exists())

        all_shards, elapsed, _ = self.run_runner(
            ["test/a.test.ts"],
            extra_env={**env, "CMUX_WEB_TEST_LIST_ALL_SHARDS": "1", "CMUX_WEB_TEST_SHARD_COUNT": "2"},
            programs={"ip": fake_ip},
        )
        self.assertEqual(all_shards.returncode, 0, all_shards.stdout + all_shards.stderr)
        self.assertEqual(all_shards.stdout.splitlines(), ["1\ttest/a.test.ts"])
        self.assertLess(elapsed, 15)
        self.assertFalse(ip_log.exists())

        # A real test run starts ip monitor once (not per --one worker), finishes promptly without hanging on
        # capture_output=True, and terminates the child ip process on exit.
        result, elapsed, calls = self.run_runner(["test/a.test.ts", "test/b.test.ts"], extra_env=env,
                                                 programs={"ip": fake_ip})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/a.test.ts", "./test/b.test.ts"])
        self.assertLess(elapsed, 15)
        started = ip_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(started), 1)
        with self.assertRaises(ProcessLookupError):  # the runner stopped it before exiting
            os.kill(int(started[0]), 0)

    def test_held_reds_are_dropped_before_sharding_so_they_do_not_starve_a_shard(self):
        """A 600 s held-red skipped on PR runs must not reserve a shard's budget before assign."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        dur = temp / "durations.json"
        held = temp / "held"
        names = ["test/held-giant.test.ts", *[f"test/real-{i}.test.ts" for i in range(6)]]
        dur.write_text(json.dumps({"test/held-giant.test.ts": 600.0, **{n: 20.0 for n in names[1:]}}), encoding="utf-8")
        held.write_text("test/held-giant.test.ts\n", encoding="utf-8")
        result, _, _ = self.run_runner(
            names,
            extra_env={
                "CMUX_WEB_TEST_DURATIONS": str(dur),
                "CMUX_WEB_TEST_HELD_REDS": str(held),
                "CMUX_WEB_TEST_SHARD_COUNT": "2",
                "CMUX_WEB_TEST_LIST_ALL_SHARDS": "1",
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        counts = {"1": 0, "2": 0}
        for line in result.stdout.splitlines():
            s, path = line.split("\t", 1)
            self.assertNotEqual(path, "test/held-giant.test.ts")
            counts[s] += 1
        self.assertEqual(counts, {"1": 3, "2": 3}, result.stdout)

    def test_held_base_reds_are_left_to_the_batch_runs(self):
        """A pull request's shard drops the files red on the base for a day (CMUX_WEB_TEST_HELD_REDS) and runs the rest."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        held = temp / "held"
        held.write_text("test/fail.test.ts\ntest/gone.test.ts\n", encoding="utf-8")
        result, _, calls = self.run_runner(["test/a.test.ts", "test/fail.test.ts"],
                                           extra_env={"CMUX_WEB_TEST_HELD_REDS": str(held)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/a.test.ts"])
        self.assertIn("HELD RED test/fail.test.ts", result.stdout)
        out = temp / "head.json"
        result, _, calls = self.run_runner(["test/fail.test.ts"], extra_env={"CMUX_WEB_TEST_HELD_REDS": str(held),
                                                                             "CMUX_WEB_TEST_RESULTS": str(out)})
        self.assertEqual((result.returncode, calls), (0, []), result.stdout + result.stderr)
        self.assertTrue(out.exists())

    def test_a_focused_list_naming_no_test_file_fails(self):
        """A stale selection (a moved or deleted test) must not pass by running nothing."""
        result, _, calls = self.run_runner(["test/a.test.ts"], extra_env={"CMUX_WEB_TEST_FILES": "test/gone.test.ts"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("test/gone.test.ts", result.stderr)
        self.assertEqual(calls, [])

    def test_arguments_pick_files_dirs_and_name_filters(self):
        """`bun run test FILES` (webviews' test script) runs only the named files, one process each."""
        files = ["test/a.test.ts", "test/fail.test.ts", "src/b.test.tsx", "src/chips/c.test.tsx"]
        result, _, calls = self.run_runner(files, args=["./test/a.test.ts", "src/chips", "b.test"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./src/b.test.tsx", "./src/chips/c.test.tsx", "./test/a.test.ts"])

    def test_an_argument_matching_no_test_file_fails(self):
        result, _, calls = self.run_runner(["test/a.test.ts"], args=["test/a.test.ts", "gone"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("gone", result.stderr)
        self.assertEqual(calls, [])

    def test_a_bun_option_is_refused_with_the_single_file_command(self):
        result, _, calls = self.run_runner(["test/a.test.ts"], args=["--watch"])
        self.assertEqual(result.returncode, 2)
        self.assertIn("bun test FILE --watch", result.stderr)
        self.assertEqual(calls, [])

    def test_an_untracked_test_runs_outside_github_actions(self):
        """A new test runs under `bun run test` before it is staged, named or not, as bare `bun test` ran it;
        GitHub Actions keeps the git index list."""
        def add_untracked(web):
            (web / "test" / "new.test.ts").write_text("", encoding="utf-8")
            (web / ".gitignore").write_text("ignored.test.ts\n", encoding="utf-8")
            (web / "test" / "ignored.test.ts").write_text("", encoding="utf-8")
        self.web_hook = add_untracked
        result, _, calls = self.run_runner(["test/a.test.ts"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/a.test.ts", "./test/new.test.ts"])
        result, _, calls = self.run_runner(["test/a.test.ts"], args=["test/new.test.ts"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/new.test.ts"])
        result, _, calls = self.run_runner(["test/a.test.ts"], extra_env={"GITHUB_ACTIONS": "true"})
        self.assertEqual(calls, ["./test/a.test.ts"])

    def test_webviews_test_script_is_the_per_file_runner(self):
        """A single `bun test` over many files leaks globals between them: diff-viewer-git before
        access-chip-refused-mode fails 13 tests that pass alone and in CI."""
        scripts = json.loads((ROOT / "webviews" / "package.json").read_text(encoding="utf-8"))["scripts"]
        self.assertEqual(scripts["test"], "bash ../scripts/ci/run-webviews-tests.sh")

    def test_shards_cover_each_file_once(self):
        files = ["test/a.test.ts", "test/b.test.ts", "test/c.test.ts", "src/d.test.tsx", "src/e.test.tsx"]
        _, _, first = self.run_runner(files, shard=1, shard_count=2)
        _, _, second = self.run_runner(files, shard=2, shard_count=2)
        self.assertEqual(sorted(first + second), sorted(f"./{name}" for name in files))
        self.assertEqual(set(first) & set(second), set())

    def manifest(self, durations):
        path = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "durations.json"
        path.write_text(json.dumps(durations), encoding="utf-8")
        return str(path)

    def test_recorded_durations_split_the_shards_by_load(self):
        """Index mod 2 put both long files (10 s, 9 s) on shard 1 and both 1 s files on shard 2.
        Each plain file has a lane of its own, so the shards' wall times are their longest files:
        the two long ones must part."""
        files = ["test/a.test.ts", "test/b.test.ts", "test/c.test.ts", "test/d.test.ts"]
        manifest = self.manifest({"test/a.test.ts": 10, "test/b.test.ts": 1, "test/c.test.ts": 9, "test/d.test.ts": 1})
        shards = [self.run_runner(files, shard=n, shard_count=2, extra_env={"CMUX_WEB_TEST_DURATIONS": manifest})[2]
                  for n in (1, 2)]
        self.assertEqual(sorted(shards[0] + shards[1]), sorted(f"./{name}" for name in files))
        a = 0 if "./test/a.test.ts" in shards[0] else 1
        self.assertIn("./test/c.test.ts", shards[1 - a], shards)

    def test_a_new_file_moves_only_itself(self):
        known = {f"test/{name}.test.ts": seconds for name, seconds in zip("abcdefgh", (9, 8, 7, 5, 4, 3, 2, 1))}
        manifest = self.manifest(known)
        def split(files):
            return {name: n for n in (1, 2, 3)
                    for name in self.run_runner(files, shard=n, shard_count=3, extra_env={"CMUX_WEB_TEST_DURATIONS": manifest})[2]}
        before = split(list(known))
        after = split(list(known) + ["test/new.test.ts", "test/0-first.test.ts"])
        self.assertEqual({name: after[name] for name in before}, before)
        self.assertEqual(len(after), len(known) + 2)

    def test_the_split_weighs_files_on_the_pools_the_runner_really_has(self):
        """#32224 ran the shards at 8 jobs (2 dev-server files at once) while the split still counted
        8 at once: it set 81 dev-server files beside nothing and a 456 s alone file beside 3, shards
        of 8 and 40 min (run 41580824945). Seventeen 8 s dev-server files and a 24 s alone file: on
        8 dev lanes they balance as 17 against 1; on the runner's 2 they part 11 against 6 + 1."""
        files = [f"test/dev{index:02}.test.ts" for index in range(17)] + ["test/alone.test.ts"]
        contents = {name: "// cmux-web-test-alone\n// vite.config.acpmux-pane.mjs\n" if "alone" in name
                    else "// vite.config.acpmux-pane.mjs\n" for name in files}
        manifest = self.manifest({**{name: 8 for name in files}, "test/alone.test.ts": 24})
        def split(extra):
            env = {"CMUX_WEB_TEST_DURATIONS": manifest, **extra}
            return sorted(len(self.run_runner(files, contents=contents, shard=n, shard_count=2, extra_env=env)[2])
                          for n in (1, 2))
        self.assertEqual(split({"CMUX_WEB_TEST_JOBS": "8"}), [7, 11])  # 6 plain, 2 browser, 2 dev lanes
        self.assertEqual(split({"CMUX_WEB_TEST_JOBS": "8", "CMUX_WEB_TEST_DEV_JOBS": "8"}), [1, 17])

    def test_a_shard_with_a_head_start_gets_that_much_less_test_work(self):
        """Shard 1 runs the shard-independent checks (about 2 min) before its tests, and the split
        counted that as no load: shard 1 ended about 2 min after its siblings every run. Eight 10 s
        files on one lane each: even halves, until shard 1 starts 20 s in."""
        files = [f"test/{index}.test.ts" for index in range(8)]
        manifest = self.manifest({name: 10 for name in files})
        def split(extra):
            env = {"CMUX_WEB_TEST_DURATIONS": manifest, "CMUX_WEB_TEST_JOBS": "2", **extra}
            return [len(self.run_runner(files, shard=n, shard_count=2, extra_env=env)[2]) for n in (1, 2)]
        self.assertEqual(split({}), [4, 4])
        self.assertEqual(split({"CMUX_WEB_TEST_SHARD_HEAD_START": "1:20"}), [3, 5])

    def test_a_malformed_head_start_fails_the_split(self):
        """Every shard must split the same way: a head start no shard can read stops the run."""
        for value in ("1", "0:20", "3:20", "1:x", "a:1"):
            with self.subTest(value=value):
                result = subprocess.run(
                    [sys.executable, str(SHARDS), "assign",
                     "/dev/null", "/dev/null", "/dev/null", "1", "2"],
                    env={**os.environ, "CMUX_WEB_TEST_SHARD_HEAD_START": value}, capture_output=True, text=True)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("CMUX_WEB_TEST_SHARD_HEAD_START", result.stderr)

    def test_unrecorded_files_split_by_a_stable_hash_of_their_path(self):
        names = [f"test/{index}.test.ts" for index in range(40)]
        expected = {name: int.from_bytes(hashlib.sha256(name.encode()).digest()[:8], "big") % 4 + 1 for name in names}
        got = {name: n for n in (1, 2, 3, 4) for name in self.run_runner(names, shard=n, shard_count=4)[2]}
        self.assertEqual(got, {f"./{name}": shard for name, shard in expected.items()})

    def test_a_config_warms_on_its_shortest_file_and_the_rest_start_longest_first(self):
        """accent-glass-invariants warmed its config alone for 549 s of an 18.6 min shard: it came
        first in the index. With durations the shortest file warms, and the long ones start first."""
        pane = "// vite.config.acpmux-pane.mjs\n"
        files = ["test/a-long.test.ts", "test/b-short.test.ts", "test/c-mid.test.ts", "test/d-plain.test.ts", "test/e-plain.test.ts"]
        contents = {name: pane for name in files[:3]}
        manifest = self.manifest({"test/a-long.test.ts": 549, "test/b-short.test.ts": 2, "test/c-mid.test.ts": 90,
                                  "test/d-plain.test.ts": 1, "test/e-plain.test.ts": 30})
        result, _, _ = self.run_runner(files, contents=contents,
                                       extra_env={"CMUX_WEB_TEST_DURATIONS": manifest, "CMUX_WEB_TEST_JOBS": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        order = self.calls_file.read_text(encoding="utf-8").split()
        self.assertEqual(order, ["./test/e-plain.test.ts", "./test/d-plain.test.ts", "./test/b-short.test.ts",
                                 "./test/a-long.test.ts", "./test/c-mid.test.ts"])
        warm = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(warm[0][0], "./test/b-short.test.ts")
        self.assertEqual([entry[2] for entry in warm], ["cold", "warm", "warm"])

    def test_without_durations_the_order_is_the_git_index_order(self):
        pane = "// vite.config.acpmux-pane.mjs\n"
        files = ["test/a-long.test.ts", "test/b-short.test.ts"]
        result, _, _ = self.run_runner(files, contents={name: pane for name in files}, extra_env={"CMUX_WEB_TEST_JOBS": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls_file.read_text(encoding="utf-8").split(), ["./test/a-long.test.ts", "./test/b-short.test.ts"])

    def test_each_files_first_run_seconds_are_recorded(self):
        out = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())) / "out" / "shard.json"
        result, _, calls = self.run_runner(
            ["test/slow.test.ts", "test/a.test.ts", "test/hang.test.ts"],
            extra_env={"CMUX_WEB_TEST_DURATIONS_OUT": str(out), "CMUX_WEB_TEST_RETRIES": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)  # hang times out twice
        self.assertEqual(calls.count("./test/hang.test.ts"), 2)
        recorded = json.loads(out.read_text(encoding="utf-8"))
        self.assertEqual(set(recorded), {"test/slow.test.ts", "test/a.test.ts", "test/hang.test.ts"})
        self.assertGreaterEqual(recorded["test/slow.test.ts"], 2)
        self.assertLess(recorded["test/a.test.ts"], 2)
        self.assertGreaterEqual(recorded["test/hang.test.ts"], 2)

    def test_bounded_replay_pairs_only_independent_vite_seeds(self):
        for second, width, peak in [("vite.config.ts", "3", 2), ("vite.config.ts", "1", 1),
                                    ("vite.config.gallery-dev.ts", "3", 1),
                                    ("vite.config.ts\n// cmux-web-test-alone", "3", 1)]:
            files = ["test/a.test.ts", "test/b.test.ts"]
            contents = {files[0]: "createServer( // vite.config.gallery-dev.ts",
                        files[1]: 'spawn(vp, ["dev", "--port", port]); // ' + second}
            result, _, calls = self.run_runner(files, contents=contents, extra_env={
                "CMUX_WEB_TEST_DEV_JOBS": width, "CMUX_WEB_TEST_STOP_AT": str(int(time.time()) + 60)})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(calls, ["./" + f for f in files])
            self.assertEqual(max(map(int, self.peak.read_text().split())), peak, second)
            self.assertEqual(self.overlaps.read_text(), "")

    def test_dev_server_files_run_at_once_each_on_its_own_warm_vite_cache(self):
        # Every file that starts a dev server once ran one at a time after the rest (#19812): on
        # one node_modules/.vite two at once lost each other's optimized files, and editor-page
        # timed out beside ui-a11y and text-field-focus (#19746). That lane added 2.5 minutes. Each
        # file now has its own cache, copied from one warmed per config, so several run at once.
        default_server = 'spawn(vp, ["dev", "--port", String(port), "--strictPort"]);\n'
        settings_server = 'spawn(vp, [\n  "dev",\n  "--config",\n  "vite.config.settings-page.mjs",\n]);\n'
        gallery_server = 'import config from "../vite.config.gallery-dev.ts";\n'
        pane_server = 'spawn(vp, ["dev", "--config", "vite.config.acpmux-pane.mjs", "--port", String(port)]);\n'
        created_server = 'vite = await createServer({\n  configFile: path.join(webviews, "vite.config.ts"),\n'
        contents = {
            "test/editor-page.test.ts": default_server,
            "test/ui-a11y.test.ts": default_server,
            "test/text-field-focus.test.ts": default_server,
            "test/new-tab-typing.test.ts": created_server,
            "test/settings-scroll.test.ts": settings_server,
            "test/composer-mention.test.ts": gallery_server,
            "test/composer-send-stop.test.ts": gallery_server,
            "test/chat-find.test.ts": pane_server,
            "test/agent-history.test.ts": pane_server,
            "test/agent-pane-peer-chat.test.ts": pane_server,
        }
        files = [*contents, "test/a.test.ts", "src/b.test.tsx"]
        result, _, calls = self.run_runner(files, contents=contents)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in files))
        self.assertEqual(self.overlaps.read_text(encoding="utf-8"), "", output)
        runs = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(sorted(name for name, _, _ in runs), sorted(f"./{name}" for name in contents))
        caches = [cache for _, cache, _ in runs]
        self.assertEqual(len(set(caches)), len(caches), "each dev server file has its own Vite cache")
        self.assertNotIn(str(self.shared_cache), caches)
        # One file per config warms its cache first; every other file starts from a copy of it.
        self.assertEqual(sum(warm == "cold" for _, _, warm in runs), 4, runs)
        self.assertGreater(max(int(n) for n in self.peak.read_text(encoding="utf-8").split()), 1, output)

    def test_a_failed_warming_file_hands_warming_to_the_next_file_of_its_config(self):
        # One red pane file warmed first, and every other pane file then ran one at a time on a
        # cold cache: about 7 minutes of a 13-minute shard (react-apps-check 4/4, job 118973285057).
        pane_server = 'spawn(vp, ["dev", "--config", "vite.config.acpmux-pane.mjs", "--port", String(port)]);\n'
        contents = {f"test/agent-{name}.test.ts": pane_server
                    for name in ("a-fail", "history", "peer-chat", "steps", "subagents")}
        result, _, calls = self.run_runner(list(contents), contents=contents)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in contents), "each file runs once")
        runs = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([warm for _, _, warm in runs].count("cold"), 2,
                         f"the failed warmer and the one after it start cold, the rest warm: {runs}")
        self.assertGreater(max(int(n) for n in self.peak.read_text(encoding="utf-8").split()), 1, output)

    def test_warming_stops_after_the_attempt_limit_and_the_rest_run_one_at_a_time_cold(self):
        # A config whose warmers all fail must not try every file as a warmer: after
        # CMUX_WEB_TEST_WARM_ATTEMPTS failures its other files run one at a time on cold caches.
        pane_server = 'spawn(vp, ["dev", "--config", "vite.config.acpmux-pane.mjs", "--port", String(port)]);\n'
        contents = {f"test/agent-{name}-fail.test.ts": pane_server for name in ("a", "b", "c", "d")}
        result, _, calls = self.run_runner(list(contents), contents=contents,
                                           extra_env={"CMUX_WEB_TEST_WARM_ATTEMPTS": "2"})
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in contents), "each file runs once")
        self.assertIn("4 failed or timed out", output)
        runs = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([warm for _, _, warm in runs], ["cold"] * 4, runs)
        self.assertEqual(self.overlaps.read_text(encoding="utf-8"), "", output)
        self.assertEqual(max(int(n) for n in self.peak.read_text(encoding="utf-8").split()), 1, output)

    def test_a_file_that_loads_the_machine_runs_alone_after_the_others(self):
        # agent-pane-attach-huge-files (2 GB uploads) ran beside three composer files: they timed
        # out and its own typing read 85 ms (run 40732464791). It declares cmux-web-test-alone and
        # runs last, by itself, on its config's warm cache.
        pane_server = 'spawn(vp, ["dev", "--config", "vite.config.acpmux-pane.mjs", "--port", String(port)]);\n'
        contents = {f"test/agent-{name}.test.ts": pane_server for name in ("a", "b", "c", "d")}
        contents["test/agent-huge.test.ts"] = "// cmux-web-test-alone\n" + pane_server
        result, _, calls = self.run_runner(list(contents), contents=contents)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in contents), "each file runs once")
        runs = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(runs[-1][0], "./test/agent-huge.test.ts", runs)
        self.assertNotEqual(runs[-1][2], "cold", "it starts from its config's warm cache")
        self.assertGreater(max(int(n) for n in self.peak.read_text(encoding="utf-8").split()), 1, output)
        self.assertEqual(int(self.peak.read_text(encoding="utf-8").split()[-1]), 1, "it runs by itself")

    def peaks(self):
        def peak(path):
            return max((int(n) for n in path.read_text(encoding="utf-8").split()), default=0)
        return peak(self.pool_peak), peak(self.browser_peak)

    def test_browser_files_run_in_a_narrow_pool_beside_the_other_plain_files(self):
        """Started 32 at once with the jsdom files, longest first, 29 browser files (Chromium and
        WebKit each) shared one 32 vCPU shard: eight timed out and frame-timing plays failed, and
        every one passed alone on the base replay (job 123385326827 against 123394574731). The
        browser files get a quarter of the jobs; the other plain files run beside them on the rest."""
        browser = {f"test/pool-browser-{index}.test.ts": ('import { chromium } from "playwright";\n' if index % 2
                   else 'await requireBrowserLane("x", async () => {});\n') for index in range(8)}
        files = [*browser, *(f"test/pool-jsdom-{index}.test.ts" for index in range(8))]
        result, _, calls = self.run_runner(files, contents=browser)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in files))
        everything, browsers = self.peaks()
        self.assertEqual(browsers, 2, output)  # 8 jobs: a quarter for browsers
        self.assertGreater(everything, 2, "the jsdom files run beside the browser files")
        self.assertLessEqual(everything, 8, "both pools together stay inside the jobs")
        self.assertIn("6 at a time, beside 8 browser files 2 at a time", output)

    def test_browser_pool_width_can_be_set_and_one_job_runs_one_file_at_a_time(self):
        browser = {f"test/pool-browser-{index}.test.ts": 'import { webkit } from "playwright";\n' for index in range(6)}
        files = [*browser, "test/pool-jsdom-a.test.ts", "test/pool-jsdom-b.test.ts"]
        result, _, _ = self.run_runner(files, contents=browser, extra_env={"CMUX_WEB_TEST_BROWSER_JOBS": "3"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.peaks()[1], 3, result.stdout)
        # The base replay runs one file at a time: the two pools then run one after the other.
        result, _, calls = self.run_runner(files, contents=browser, extra_env={"CMUX_WEB_TEST_JOBS": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, sorted(f"./{name}" for name in files))
        self.assertEqual(self.peaks(), (1, 1), result.stdout)

    def test_the_warm_and_gallery_build_leave_half_the_stop_budget_to_the_files(self):
        """cmux#65070, job 141117153828: react-apps-base-check's first replay had 900 s to CMUX_WEB_TEST_STOP_AT, the
        React Compiler warm ran 310 s to an OOM kill and the gallery build the other 587 s, and all 34 head-red files
        were NOT RUN past the stop. Each preparation now takes at most half of what is left, so the files still run."""
        # The two preparations hang until their limit; the test files themselves pass at once.
        hang_prep = FAKE_BUN.replace('[ "$1" = test ] || exit 9',
                                     'case "$1" in scripts/warm-react-compiler-cache.mjs|run) sleep 60; exit 1 ;; esac\n'
                                     '[ "$1" = test ] || exit 9', 1)
        contents = {"test/gallery-browser.test.ts": 'import { chromium } from "playwright";\n// accentGlassInvariants\n',
                    "package.json": '{"scripts": {"gallery:build": "vite build"}}\n',
                    "scripts/warm-react-compiler-cache.mjs": "", "test/support/galleryStageServer.ts": ""}
        stop_at = int(time.time()) + 12
        result, elapsed, calls = self.run_runner(
            list(contents), contents=contents, fake_bun=hang_prep,
            extra_env={"CMUX_WEB_TEST_STOP_AT": str(stop_at), "CMUX_WEB_TEST_JOBS": "1"})
        output = result.stdout + result.stderr
        self.assertIn("warm-react-compiler-cache failed", output)
        self.assertIn("gallery-build failed or timed out", output)
        self.assertNotIn("NOT RUN", output)
        self.assertIn("./test/gallery-browser.test.ts", calls, output)
        self.assertEqual(result.returncode, 0, output)
        self.assertLess(elapsed, 30, output)

    def test_base_check_replays_the_base_at_the_head_shards_widths(self):
        """One file at a time, 34 head-red files could not finish in react-apps-base-check's 55 minutes (job
        141117153828); its base replay runs at react-apps-base-early's widths."""
        text = WORKFLOW.read_text(encoding="utf-8")
        compare = text.split("      - name: Run base reds and compare\n", 1)[1].split("        run: |\n", 1)[0]
        early = text.split("      - name: Run the base reds\n", 1)[1].split("        run: |\n", 1)[0]
        for name in ("CMUX_WEB_TEST_JOBS", "CMUX_WEB_TEST_DEV_JOBS", "CMUX_WEB_TEST_SIZED_FOR_VCPU"):
            width = [line.strip() for line in early.splitlines() if line.strip().startswith(name + ":")]
            self.assertEqual(len(width), 1, name)
            self.assertIn(width[0], compare, name)

    def test_browser_files_left_when_the_plain_pool_is_done_run_at_the_dev_server_width(self):
        """Shard 8 of run 46177265997 (8 vCPU, a 1-wide browser pool) ran its browser files one at a time for 26 min
        after the plain pool drained, three of its four slots idle. Once the plain pool is done the browser files left
        run at the dev server width; CMUX_WEB_TEST_BROWSER_ALONE_JOBS sets it, and a run of browser files alone gets it
        from the start."""
        if subprocess.run(["xargs", "--version"], capture_output=True, text=True).stdout.find("GNU findutils") < 0:
            self.skipTest("only GNU xargs takes more workers while it runs")
        browser = {f"test/pool-browser-{index}.test.ts": 'import { webkit } from "playwright";\n' for index in range(20)}
        files = [*browser, "test/pool-jsdom-a.test.ts"]
        result, _, calls = self.run_runner(files, contents=browser, extra_env={"CMUX_WEB_TEST_DEV_JOBS": "4"})
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, sorted(f"./{name}" for name in files), "each file runs once")
        everything, browsers = self.peaks()
        self.assertEqual(browsers, 4, output)
        self.assertLessEqual(everything, 8, output)
        self.assertIn("6 at a time, beside 20 browser files 2 at a time, 4 once the plain pool is done", output)
        self.assertIn("plain pool done: the browser files left run 4 at a time", output)
        result, _, _ = self.run_runner(files, contents=browser, extra_env={"CMUX_WEB_TEST_DEV_JOBS": "4",
                                                                           "CMUX_WEB_TEST_BROWSER_ALONE_JOBS": "2"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.peaks()[1], 2, result.stdout)
        result, _, calls = self.run_runner(list(browser), contents=browser, extra_env={"CMUX_WEB_TEST_DEV_JOBS": "3"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(calls), 20)
        self.assertEqual(self.peaks()[1], 3, result.stdout)

    def test_a_smaller_runner_runs_the_declared_widths_at_its_share_and_splits_the_same(self):
        """The 16 vCPU shards (8 jobs, 4 dev-server files) got 2 and 4 vCPU runners when the pool writer
        marked the large sizes dead: 8 files at once on 2 cores ran every shard of run 44249075431 (attempt 2)
        and shards 1, 4, 6 and 8 of run 44258208231 into the 40 min timeout. A runner with fewer cores than the
        declared size runs at that share of each width, and the split still reads the declared widths."""
        browser = {f"test/pool-browser-{index}.test.ts": 'import { webkit } from "playwright";\n' for index in range(6)}
        files = [*browser, *(f"test/pool-jsdom-{index}.test.ts" for index in range(6))]
        # Pool widths only: the browser files' widening once the plain pool is done has its own test.
        sized = {"CMUX_WEB_TEST_DEV_JOBS": "4", "CMUX_WEB_TEST_SIZED_FOR_VCPU": "16", "CMUX_WEB_TEST_BROWSER_ALONE_JOBS": "1"}
        for cores, peaks in (("16", (8, 2)), ("8", (4, 1)), ("4", (2, 1)), ("2", (1, 1))):
            result, _, calls = self.run_runner(files, contents=browser,
                                               extra_env={**sized, "CMUX_CI_CPU_BUDGET": cores})
            output = result.stdout + result.stderr
            self.assertEqual(result.returncode, 0, output)
            self.assertEqual(calls, sorted(f"./{name}" for name in files))
            everything, browsers = self.peaks()
            self.assertLessEqual(everything, peaks[0], f"{cores} cores: {output}")
            self.assertEqual(browsers, peaks[1], f"{cores} cores: {output}")
            if cores != "16":
                self.assertIn(f"this runner has {cores} of the 16 vCPU", output)
        manifest = self.manifest({name: 5 + index for index, name in enumerate(files)})
        def shard_files(cores):
            env = {**sized, "CMUX_WEB_TEST_DURATIONS": manifest, "CMUX_CI_CPU_BUDGET": cores}
            return [self.run_runner(files, contents=browser, shard=n, shard_count=2, extra_env=env)[2] for n in (1, 2)]
        self.assertEqual(shard_files("2"), shard_files("16"), "every shard picks the same files on any size")

    def test_a_file_can_declare_a_longer_limit_than_the_default(self):
        # editor-page runs 24 browser tests in two engines, about 115 s on the CI runner: the
        # 120 s default killed it mid-WebKit, and its later tests read "browser has been closed".
        # A file names its own limit on a header line; one without it keeps the default.
        contents = {
            "test/slow-declared.test.ts": "// cmux-web-test-timeout: 8\n",
            "test/slow-default.test.ts": "",
            # A declared limit never shortens a longer CMUX_WEB_TEST_FILE_TIMEOUT.
            "test/slow-shorter.test.ts": "// cmux-web-test-timeout: 1\n",
        }
        result, _, calls = self.run_runner(list(contents), contents=contents)
        output = result.stdout + result.stderr
        self.assertEqual(calls, sorted(f"./{name}" for name in contents))
        self.assertNotRegex(output, r"(FAIL|TIMEOUT)[^\n]*test/slow-declared\.test\.ts")
        self.assertRegex(output, r"TIMEOUT[^\n]*test/slow-default\.test\.ts \(limit 2s\)")
        self.assertIn("test/slow-declared.test.ts", output)
        self.assertRegex(output, r"TIMEOUT[^\n]*test/slow-shorter\.test\.ts \(limit 2s\)")

    def install_fake_playwright(self):
        """A fake webviews/node_modules/.bin/playwright that logs its install calls."""
        self.playwright_calls = None

        def hook(web):
            bin_dir = web / "node_modules" / ".bin"
            bin_dir.mkdir(parents=True, exist_ok=True)
            log = web.parent / "playwright-calls"
            log.write_text("", encoding="utf-8")
            script = bin_dir / "playwright"
            script.write_text('#!/usr/bin/env bash\nprintf \'%s|%s\\n\' "$*" "$PLAYWRIGHT_BROWSERS_PATH" >> "' + str(log)
                              + '"\n', encoding="utf-8")
            script.chmod(0o755)
            self.playwright_calls = log
        return hook

    def test_a_fleet_browser_run_installs_the_ci_engines_into_the_step_cache(self):
        """A fleet cmux-ci step passes CMUX_BROWSER_TESTS=1 to run the browser lane, which needs the
        engines CI installs (requireBrowserLane.ts); without it the lane skips everywhere but PR CI."""
        cache = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.web_hook = self.install_fake_playwright()
        result, _, calls = self.run_runner(["test/a.test.ts"], uname="Linux", extra_env={
            "CMUX_BROWSER_TESTS": "1", "CMUX_CI_CACHE_DIR": str(cache)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["./test/a.test.ts"])
        lines = self.playwright_calls.read_text(encoding="utf-8").splitlines()
        # WebKit from Playwright; Chromium is the system Chrome (ensure-system-chrome.sh), which
        # installs Chrome stable only on a host whose Chrome is missing or old.
        self.assertIn(len(lines), (1, 2), lines)
        args, browsers = lines[0].split("|")
        self.assertEqual(args, "install webkit")
        self.assertTrue(browsers.startswith(str(cache / "playwright")), browsers)
        self.assertEqual([line.split("|")[0] for line in lines[1:]], ["install --with-deps chrome"][: len(lines) - 1])

    def test_ci_and_plain_runs_install_no_engines(self):
        for env in ({}, {"CMUX_BROWSER_TESTS": "0"}, {"CMUX_BROWSER_TESTS": "1", "GITHUB_ACTIONS": "true"}):
            with self.subTest(env=env):
                self.web_hook = self.install_fake_playwright()
                result, _, _ = self.run_runner(["test/a.test.ts"], extra_env=env, uname="Linux")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.playwright_calls.read_text(encoding="utf-8"), "")

    def test_a_browser_file_that_ran_no_test_is_named_and_fails_the_browser_lane(self):
        """A browser file whose engine does not launch skips every test and exits 0, and the runner read it as
        PASS and kept its log out of the summary: a fleet step with CMUX_BROWSER_TESTS=1 printed 30 PASS files
        and "0 failed" while no browser test ran (2026-11-28; cmuxterm-hq docs/handbook/green-that-judged-nothing.md).
        The runner names each file that ran no test with its skip line, and fails a run that asked for the
        browser lane when an engine did not launch, unless CMUX_BROWSER_SKIP_UNLAUNCHABLE=1 keeps the skip."""
        files = ["test/ran-one.test.ts", "test/engine-skip.test.ts"]
        contents = {"test/engine-skip.test.ts": 'requireBrowserLane("b", () => {});\n'}
        reason = "b: skipping, webkit did not launch here (Executable does not exist)"
        # GITHUB_ACTIONS=true only keeps the runner from installing engines for CMUX_BROWSER_TESTS=1 here.
        lane = {"CMUX_BROWSER_TESTS": "1", "GITHUB_ACTIONS": "true"}
        for env, code in (({}, 0), (lane, 1), ({**lane, "CMUX_BROWSER_SKIP_UNLAUNCHABLE": "1"}, 0)):
            with self.subTest(env=env):
                result, _, calls = self.run_runner(files, contents=contents, extra_env=env, uname="Linux")
                output = result.stdout + result.stderr
                self.assertEqual(calls, sorted(f"./{name}" for name in files), output)
                self.assertEqual(result.returncode, code, output)
                self.assertIn(f"PASS test/engine-skip.test.ts (ran no test: {reason})", output)
                self.assertIn("ran no test (every test skipped; a pass that judged nothing): 1 of 2 files", output)
                self.assertIn(f"  RAN NONE test/engine-skip.test.ts: {reason}", output)
                self.assertNotIn("RAN NONE test/ran-one", output)
                failed = "browser lane asked for (CMUX_BROWSER_TESTS=1) but an engine did not launch"
                self.assertEqual(failed in output, code == 1, output)

    def test_a_mac_never_installs_engines_and_runs_the_lane_without_its_browser_files(self):
        """No Playwright on Macs (Lawrence, 2026-11-02): a Mac outside GitHub Actions installs no engine,
        even with CMUX_BROWSER_TESTS=1 (the fleet's step cache held 4.6 GB of them on 10 Macs). It says
        so in one line, then runs every file with the lane off and Playwright pointed at a folder that
        cannot hold an engine, so the browser files skip as they do without the variable."""
        browser_file = 'import { requireBrowserLane } from "./support/requireBrowserLane";\nrequireBrowserLane("x", () => {});\n'
        files = {"test/a.test.ts": "", "test/b-browser.test.ts": browser_file}
        for env in ({"CMUX_BROWSER_TESTS": "1"}, {}, {"CMUX_BROWSER_TESTS": "1", "CI": "true", "CMUX_CI_STEP_KEY": "k"}):
            with self.subTest(env=env):
                cache = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
                env_log = cache / "bun-env"
                self.web_hook = self.install_fake_playwright()
                result, _, calls = self.run_runner(list(files), contents=files, uname="Darwin", extra_env={
                    **env, "CMUX_CI_CACHE_DIR": str(cache), "BUN_ENV_LOG": str(env_log)})
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 0, output)
                self.assertEqual(self.playwright_calls.read_text(encoding="utf-8"), "")
                self.assertEqual(list(cache.glob("playwright*")), [])
                self.assertEqual(calls, sorted(f"./{name}" for name in files))
                seen = sorted(env_log.read_text(encoding="utf-8").splitlines())
                self.assertEqual(seen, [f"./{name}|unset|/var/empty/cmux-no-playwright-on-macs" for name in sorted(files)])
                notice = ("browser lane: not on a Mac (Lawrence's rule: no Playwright on Macs); "
                          "run it in CI or on a cloud VM")
                self.assertEqual(output.count(notice), 1 if env.get("CMUX_BROWSER_TESTS") == "1" else 0, output)

    def test_github_actions_on_a_mac_keeps_its_own_engines(self):
        """GitHub Actions installs the engines in the workflow, on any runner: the runner leaves its
        lane and its PLAYWRIGHT_BROWSERS_PATH alone and installs nothing itself."""
        cache = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        env_log = cache / "bun-env"
        self.web_hook = self.install_fake_playwright()
        result, _, _ = self.run_runner(["test/a.test.ts"], uname="Darwin", extra_env={
            "CMUX_BROWSER_TESTS": "1", "GITHUB_ACTIONS": "true", "PLAYWRIGHT_BROWSERS_PATH": "/ci/browsers",
            "BUN_ENV_LOG": str(env_log)})
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(self.playwright_calls.read_text(encoding="utf-8"), "")
        self.assertNotIn("not on a Mac", output)
        self.assertEqual(env_log.read_text(encoding="utf-8").splitlines(), ["./test/a.test.ts|1|/ci/browsers"])

    def test_no_test_files_is_an_error(self):
        result, _, _ = self.run_runner([])
        self.assertNotEqual(result.returncode, 0)

    def test_pure_non_dom_unit_tests_run_in_bounded_batches_and_impure_files_stay_isolated(self):
        """Pure non-DOM `bun:test` unit tests run in bounded batches while JSX/React/DOM/mock/env
        files keep 1-process-per-file isolation. CMUX_WEBVIEWS_NO_PURE_BATCH=1 disables batching."""
        batch_bun = """#!/usr/bin/env bash
[ "$1" = test ] || exit 9
shift
while [ "${1:-}" = --timeout ]; do shift 2; done
printf '%s\\n' "$*" >> "$BUN_INVOCATIONS"
printf 'bun test v1.3.0\\n'
count=0
for f in "$@"; do
  printf '%s\\n' "$f" >> "$BUN_CALLS"
  clean="${f#./}"
  printf '%s:\\n(pass) ok [1ms]\\n' "$clean"
  count=$((count + 1))
done
printf '\\n %d pass\\n 0 fail\\nRan %d tests across %d files.\\n' "$count" "$count" "$count"
"""
        pure_body = 'import { describe, expect, test } from "bun:test";\ntest("ok", () => expect(1 + 1).toBe(2));\n'
        pure_read_body = (
            'import { readFileSync } from "node:fs";\n'
            'import { expect, test } from "bun:test";\n'
            'test("reads", () => expect(typeof readFileSync).toBe("function"));\n'
        )
        pure_files = [f"test/pure-{i}.test.ts" for i in range(4)] + ["test/pure-readonly.test.ts"]
        impure_contents = {
            "test/jsx.test.tsx": pure_body,
            "test/react.test.ts": 'import { test } from "bun:test";\nimport React from "react";\n',
            "test/rtl.test.ts": 'import { test } from "bun:test";\nimport { screen } from "@testing-library/react";\n',
            "test/jsdom.test.ts": 'import { test } from "bun:test";\nimport { JSDOM } from "jsdom";\n',
            "test/happy.test.ts": 'import { test } from "bun:test";\n// happy-dom\n',
            "test/doc.test.ts": 'import { test } from "bun:test";\nconst x = document.body;\n',
            "test/win.test.ts": 'import { test } from "bun:test";\nconst w = window.innerWidth;\n',
            "test/render.test.ts": 'import { test } from "bun:test";\nrender(x);\n',
            "test/act.test.ts": 'import { test } from "bun:test";\nact(() => {});\n',
            "test/mock-mod.test.ts": 'import { test, mock } from "bun:test";\nmock.module("./a", () => ({}));\n',
            "test/vi-mock.test.ts": 'import { test } from "bun:test";\nvi.mock("./a");\n',
            "test/global.test.ts": 'import { test } from "bun:test";\nglobalThis.foo = 1;\n',
            "test/env.test.ts": 'import { test } from "bun:test";\nprocess.env.FOO = "1";\n',
            "test/proc-exit.test.ts": 'import { test } from "bun:test";\nprocess.exit(0);\n',
            "test/sqlite.test.ts": 'import { test } from "bun:test";\nimport { Database } from "bun:sqlite";\n',
            "test/fs-write.test.ts": 'import { test } from "bun:test";\nwriteFileSync("x", "y");\n',
            "test/bun-write.test.ts": 'import { test } from "bun:test";\nBun.write("x", "y");\n',
            "test/timer.test.ts": 'import { test } from "bun:test";\nsetTimeout(() => {}, 1);\n',
            "test/fetch.test.ts": 'import { test } from "bun:test";\nfetch("https://example.invalid");\n',
            "test/ws.test.ts": 'import { test } from "bun:test";\nconst s = WebSocket;\n',
            "test/console-patch.test.ts": 'import { test } from "bun:test";\nconsole.log = () => {};\n',
            "test/dyn-import.test.ts": 'import { test } from "bun:test";\nawait import("./a");\n',
            "test/custom-timeout.test.ts": '// cmux-web-test-timeout: 5\n' + pure_body,
            "test/no-bun-test.test.ts": '// stub without bun:test import\n',
        }
        contents = {
            **{f: pure_body for f in pure_files[:-1]},
            "test/pure-readonly.test.ts": pure_read_body,
            **impure_contents,
        }
        files = sorted(contents)
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        invocations = temp / "invocations"
        results_path = temp / "results.json"
        passed_out = temp / "passed.txt"
        durations_out = temp / "durations.json"
        result, _, calls = self.run_runner(
            files, contents=contents, fake_bun=batch_bun,
            extra_env={
                "BUN_INVOCATIONS": str(invocations),
                "CMUX_WEB_TEST_PURE_BATCH_SIZE": "3",
                "CMUX_WEB_TEST_RESULTS": str(results_path),
                "CMUX_WEB_TEST_PASSED_OUT": str(passed_out),
                "CMUX_WEB_TEST_DURATIONS_OUT": str(durations_out),
            },
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(calls, sorted(f"./{f}" for f in files))
        self.assertIn("pure unit test batching: 5 pure files in 2 batches (up to 3/batch)", output)
        runs = [line.split() for line in invocations.read_text(encoding="utf-8").splitlines() if line.strip()]
        batched = [run for run in runs if len(run) > 1]
        single = [run[0] for run in runs if len(run) == 1]
        self.assertEqual(sorted(len(run) for run in batched), [2, 3], runs)
        self.assertEqual(sorted(f for run in batched for f in run), sorted(f"./{f}" for f in pure_files), runs)
        self.assertEqual(sorted(single), sorted(f"./{f}" for f in impure_contents), runs)
        self.assertEqual(json.loads(results_path.read_text()), {f: True for f in files})
        self.assertEqual(sorted(passed_out.read_text().splitlines()), files)
        self.assertEqual(set(json.loads(durations_out.read_text())), set(files))
        # Kill-switch disables pure batching completely.
        invocations_off = temp / "invocations-off"
        result, _, calls = self.run_runner(
            files, contents=contents, fake_bun=batch_bun,
            extra_env={"BUN_INVOCATIONS": str(invocations_off), "CMUX_WEBVIEWS_NO_PURE_BATCH": "1"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        runs_off = [line.split() for line in invocations_off.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertTrue(all(len(run) == 1 for run in runs_off), runs_off)
        self.assertEqual(len(runs_off), len(files))

    def test_pure_batch_failure_automatically_falls_back_to_per_file_execution(self):
        """A pure batch that exits non-zero automatically reruns each file individually via --one,
        so real failures keep identical per-file diagnostics and cross-file batch flakes still pass."""
        fallback_bun = """#!/usr/bin/env bash
[ "$1" = test ] || exit 9
shift
while [ "${1:-}" = --timeout ]; do shift 2; done
printf '%s\\n' "$*" >> "$BUN_INVOCATIONS"
for f in "$@"; do printf '%s\\n' "$f" >> "$BUN_CALLS"; done
if [ "$#" -gt 1 ]; then
  if [ "${FAIL_BATCH_ONLY:-0}" = 1 ]; then
    echo "(fail) cross-file interaction in batch"
    exit 1
  fi
  for f in "$@"; do
    case "$f" in
      *fail*) echo "(fail) broken pure assertion"; exit 1 ;;
    esac
  done
  echo " 1 pass"; echo " 0 fail"; exit 0
fi
case "$1" in
  *fail*) echo "(fail) broken pure assertion"; echo " 0 pass"; echo " 1 fail"; echo "Ran 1 test across 1 file."; exit 1 ;;
  *) echo "(pass) ok"; echo " 1 pass"; echo " 0 fail"; echo "Ran 1 test across 1 file."; exit 0 ;;
esac
"""
        pure_body = 'import { expect, test } from "bun:test";\ntest("ok", () => expect(1).toBe(1));\n'
        files = ["test/pure-a.test.ts", "test/pure-b.test.ts", "test/pure-fail.test.ts", "test/pure-c.test.ts"]
        contents = {f: pure_body for f in files}
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        invocations = temp / "invocations"
        results_path = temp / "results.json"
        result, _, _ = self.run_runner(
            files, contents=contents, fake_bun=fallback_bun,
            extra_env={
                "BUN_INVOCATIONS": str(invocations),
                "CMUX_WEB_TEST_PURE_BATCH_SIZE": "4",
                "CMUX_WEB_TEST_RESULTS": str(results_path),
            },
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("BATCH FALLBACK", output)
        self.assertIn("FAIL test/pure-fail.test.ts", output)
        self.assertIn("(fail) broken pure assertion", output)
        runs = [line.split() for line in invocations.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(runs[0]), 4, runs)
        self.assertEqual(sorted(run[0] for run in runs[1:]), sorted(f"./{f}" for f in files), runs)
        self.assertEqual(json.loads(results_path.read_text()), {
            "test/pure-a.test.ts": True,
            "test/pure-b.test.ts": True,
            "test/pure-c.test.ts": True,
            "test/pure-fail.test.ts > broken pure assertion": False,
        })
        # Cross-file batch failure where every file passes individually: fallback makes the lane green.
        green_files = ["test/pure-a.test.ts", "test/pure-b.test.ts", "test/pure-c.test.ts"]
        invocations_flake = temp / "invocations-flake"
        result, _, _ = self.run_runner(
            green_files, contents={f: pure_body for f in green_files}, fake_bun=fallback_bun,
            extra_env={
                "BUN_INVOCATIONS": str(invocations_flake),
                "CMUX_WEB_TEST_PURE_BATCH_SIZE": "4",
                "FAIL_BATCH_ONLY": "1",
            },
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("BATCH FALLBACK", output)
        runs_flake = [line.split() for line in invocations_flake.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(runs_flake[0]), 3, runs_flake)
        self.assertEqual(sorted(run[0] for run in runs_flake[1:]), sorted(f"./{f}" for f in green_files), runs_flake)

    def test_pure_batch_fails_closed_on_early_exit_zero_and_all_skipped_files(self):
        """A batch that exits 0 without a complete closing tally or without at least one `(pass)`
        per file (for example: file 1 calls process.exit(0) skipping a failing file 2, or one file
        in the batch skips every test) must fail closed into per-file --one fallback."""
        pure_body = 'import { expect, test } from "bun:test";\ntest("ok", () => expect(1).toBe(1));\n'
        # (a) Early exit(0) in file 1 skips failing file 2 during batch run (no closing summary).
        early_exit_bun = """#!/usr/bin/env bash
[ "$1" = test ] || exit 9
shift
while [ "${1:-}" = --timeout ]; do shift 2; done
printf '%s\\n' "$*" >> "$BUN_INVOCATIONS"
for f in "$@"; do printf '%s\\n' "$f" >> "$BUN_CALLS"; done
if [ "$#" -gt 1 ]; then
  printf 'bun test v1.4.5\\n\\ntest/pure-early.test.ts:\\n(pass) exits early [1ms]\\n'
  exit 0
fi
case "$1" in
  *broken*)
    printf 'bun test v1.4.5\\n\\ntest/pure-broken.test.ts:\\n(fail) hidden failure [1ms]\\n\\n 0 pass\\n 1 fail\\nRan 1 test across 1 file.\\n'
    exit 1 ;;
  *)
    printf 'bun test v1.4.5\\n\\ntest/pure-early.test.ts:\\n(pass) exits early [1ms]\\n\\n 1 pass\\n 0 fail\\nRan 1 test across 1 file.\\n'
    exit 0 ;;
esac
"""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        inv_early = temp / "inv-early"
        results_early = temp / "results-early.json"
        files_early = ["test/pure-early.test.ts", "test/pure-broken.test.ts"]
        result, _, _ = self.run_runner(
            files_early, contents={f: pure_body for f in files_early}, fake_bun=early_exit_bun,
            extra_env={
                "BUN_INVOCATIONS": str(inv_early),
                "CMUX_WEB_TEST_PURE_BATCH_SIZE": "4",
                "CMUX_WEB_TEST_RESULTS": str(results_early),
            },
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("BATCH FALLBACK", output)
        self.assertIn("FAIL test/pure-broken.test.ts", output)
        self.assertIn("(fail) hidden failure", output)
        runs = [line.split() for line in inv_early.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(runs[0]), 2, runs)
        self.assertEqual(sorted(run[0] for run in runs[1:]), sorted(f"./{f}" for f in files_early), runs)
        self.assertEqual(json.loads(results_early.read_text()), {
            "test/pure-early.test.ts": True,
            "test/pure-broken.test.ts > hidden failure": False,
        })

        # (b) 1 passing file + 1 all-skipped file in a passing batch: must fall back and record ran-none.
        skip_bun = """#!/usr/bin/env bash
[ "$1" = test ] || exit 9
shift
while [ "${1:-}" = --timeout ]; do shift 2; done
printf '%s\\n' "$*" >> "$BUN_INVOCATIONS"
for f in "$@"; do printf '%s\\n' "$f" >> "$BUN_CALLS"; done
if [ "$#" -gt 1 ]; then
  printf 'bun test v1.4.5\\n\\ntest/pure-pass.test.ts:\\n(pass) ok [1ms]\\n\\ntest/pure-skipped.test.ts:\\n(skip) skipped case\\n\\n 1 pass\\n 1 skip\\n 0 fail\\nRan 2 tests across 2 files.\\n'
  exit 0
fi
case "$1" in
  *skipped*)
    printf 'bun test v1.4.5\\n\\ntest/pure-skipped.test.ts:\\n(skip) skipped case\\n\\n 0 pass\\n 1 skip\\n 0 fail\\nRan 1 test across 1 file.\\n'
    exit 0 ;;
  *)
    printf 'bun test v1.4.5\\n\\ntest/pure-pass.test.ts:\\n(pass) ok [1ms]\\n\\n 1 pass\\n 0 fail\\nRan 1 test across 1 file.\\n'
    exit 0 ;;
esac
"""
        inv_skip = temp / "inv-skip"
        files_skip = ["test/pure-pass.test.ts", "test/pure-skipped.test.ts"]
        result, _, _ = self.run_runner(
            files_skip, contents={f: pure_body for f in files_skip}, fake_bun=skip_bun,
            extra_env={
                "BUN_INVOCATIONS": str(inv_skip),
                "CMUX_WEB_TEST_PURE_BATCH_SIZE": "4",
            },
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("BATCH FALLBACK", output)
        self.assertIn("RAN NONE test/pure-skipped.test.ts:", output)
        self.assertNotIn("RAN NONE test/pure-pass.test.ts", output)
        runs_skip = [line.split() for line in inv_skip.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(runs_skip[0]), 2, runs_skip)
        self.assertEqual(sorted(run[0] for run in runs_skip[1:]), sorted(f"./{f}" for f in files_skip), runs_skip)

    def test_vite_cache_copy_uses_cow_reflink_with_clean_fallback(self):
        """Warm Vite dependency caches are cloned with CoW reflinks (`cp -cR` on Darwin,
        `cp --reflink=auto -R` on Linux), falling back cleanly to `cp -R` when CoW is unsupported."""
        system_cp = shutil.which("cp")
        pane_server = 'spawn(vp, ["dev", "--config", "vite.config.acpmux-pane.mjs", "--port", String(port)]);\n'
        contents = {"test/agent-a.test.ts": pane_server, "test/agent-b.test.ts": pane_server}
        for os_name, expected_flag in (("Darwin", "-cR"), ("Linux", "--reflink=auto")):
            with self.subTest(os_name=os_name):
                temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
                cp_log = temp / "cp-calls"
                cp_log.write_text("", encoding="utf-8")

                def install_fake_cp(web, log=cp_log):
                    fake_cp = web.parent / "bin" / "cp"
                    fake_cp.write_text(
                        "#!/usr/bin/env bash\n"
                        f'printf \'%s\\n\' "$*" >> "{log}"\n'
                        'if [ "$1" = -cR ] || [ "$1" = --reflink=auto ]; then\n'
                        '  exit 1\n'
                        'fi\n'
                        f'exec "{system_cp}" "$@"\n',
                        encoding="utf-8",
                    )
                    fake_cp.chmod(0o755)

                self.web_hook = install_fake_cp
                result, _, _ = self.run_runner(list(contents), contents=contents, uname=os_name)
                self.web_hook = None
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 0, output)
                cp_calls = cp_log.read_text(encoding="utf-8").splitlines()
                self.assertTrue(any(line.startswith(expected_flag + " ") for line in cp_calls), cp_calls)
                self.assertTrue(any(line.startswith("-R ") for line in cp_calls), cp_calls)
                runs = [line.split() for line in self.dev.read_text(encoding="utf-8").splitlines()]
                self.assertEqual([warm for _, _, warm in runs], ["cold", "warm"], runs)

    def test_r2_transform_cache_restore_and_fail_open_fallback(self):
        """When CMUX_VITE_TRANSFORM_CACHE is unset and browser/dev files run, the runner restores
        the pre-warmed React Compiler cache from R2 best-effort and fails open to a cold dir."""
        probe_bun = FAKE_BUN.replace(
            'printf \'%s\\n\' "$file" >> "$BUN_CALLS"',
            'printf \'%s\\n\' "$file" >> "$BUN_CALLS"\n'
            'if [ -n "${TRANSFORM_PROBE:-}" ]; then\n'
            '  has_seed=no; [ -f "${CMUX_VITE_TRANSFORM_CACHE:-}/prewarmed.json" ] && has_seed=yes\n'
            '  has_dir=no; [ -d "${CMUX_VITE_TRANSFORM_CACHE:-}" ] && has_dir=yes\n'
            '  printf \'%s|%s|%s\\n\' "${CMUX_VITE_TRANSFORM_CACHE:-}" "$has_dir" "$has_seed" >> "$TRANSFORM_PROBE"\n'
            'fi',
            1,
        )
        lock_bytes = b'{"lockfileVersion": 1, "name": "test"}\n'
        expected_lock_hash = hashlib.sha256(hashlib.sha256(lock_bytes).digest()).hexdigest()
        browser_file = 'import { chromium } from "playwright";\n'
        contents = {"test/browser-a.test.ts": browser_file, "bun.lock": lock_bytes.decode("utf-8")}
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        r2_log = temp / "r2-calls"
        r2_helper = temp / "fake-r2-cache.sh"
        gh_output = temp / "github-output"
        gh_output.write_text("", encoding="utf-8")
        r2_helper.write_text(
            "#!/usr/bin/env bash\n"
            f'printf \'%s|%s|%s|%s\\n\' "${{CI_CACHE_R2_PUBLIC_URL:-}}" "${{RUNNER_OS:-}}-${{RUNNER_ARCH:-}}" "${{GITHUB_OUTPUT:-}}" "$*" >> "{r2_log}"\n'
            'if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "cache-hit=true" >> "$GITHUB_OUTPUT"; fi\n'
            'if [ "${FAKE_R2_FAIL:-0}" = 1 ]; then exit 22; fi\n'
            'mkdir -p "$2"\n'
            'printf \'{"warm":true}\\n\' > "$2/prewarmed.json"\n'
            'echo "r2-cache: restored $3"\n',
            encoding="utf-8",
        )
        r2_helper.chmod(0o755)
        # 1. Unset CMUX_VITE_TRANSFORM_CACHE: restores pre-warmed cache from R2 without polluting GITHUB_OUTPUT.
        probe_hit = temp / "probe-hit"
        result, _, _ = self.run_runner(
            list(contents), contents=contents, fake_bun=probe_bun, uname="Linux",
            extra_env={
                "CMUX_VITE_TRANSFORM_CACHE": "",
                "CMUX_WEB_TEST_R2_CACHE_HELPER": str(r2_helper),
                "GITHUB_OUTPUT": str(gh_output),
                "TRANSFORM_PROBE": str(probe_hit),
            },
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        r2_lines = r2_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(r2_lines), 1, r2_lines)
        self.assertIn(f"web-bundles-compiler-v1-{expected_lock_hash}-", r2_lines[0])
        self.assertIn(f"agent-pane-compiler-v1-{expected_lock_hash}-", r2_lines[0])
        self.assertEqual(r2_lines[0].split("|")[2], "", r2_lines[0])
        self.assertEqual(gh_output.read_text(encoding="utf-8"), "")
        probe_line = probe_hit.read_text(encoding="utf-8").strip()
        cache_dir, has_dir, has_seed = probe_line.split("|")
        self.assertEqual(pathlib.Path(cache_dir).name, "vite-transforms", probe_line)
        self.assertEqual((has_dir, has_seed), ("yes", "yes"), probe_line)
        # 2. R2 failure: fails open cleanly to a cold directory and tests still pass.
        probe_fail = temp / "probe-fail"
        result, _, _ = self.run_runner(
            list(contents), contents=contents, fake_bun=probe_bun, uname="Linux",
            extra_env={
                "CMUX_VITE_TRANSFORM_CACHE": "",
                "CMUX_WEB_TEST_R2_CACHE_HELPER": str(r2_helper),
                "FAKE_R2_FAIL": "1",
                "TRANSFORM_PROBE": str(probe_fail),
            },
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("r2-transform-cache: restore unavailable", output)
        _, has_dir, has_seed = probe_fail.read_text(encoding="utf-8").strip().split("|")
        self.assertEqual((has_dir, has_seed), ("yes", "no"))
        # 3. Caller already set CMUX_VITE_TRANSFORM_CACHE or disabled R2 restore: helper not called.
        r2_log.write_text("", encoding="utf-8")
        preset_dir = temp / "preset-cache"
        preset_dir.mkdir()
        for extra in (
            {"CMUX_VITE_TRANSFORM_CACHE": str(preset_dir), "CMUX_WEB_TEST_R2_CACHE_HELPER": str(r2_helper)},
            {"CMUX_VITE_TRANSFORM_CACHE": "", "CMUX_WEB_TEST_R2_TRANSFORM_CACHE": "0",
             "CMUX_WEB_TEST_R2_CACHE_HELPER": str(r2_helper)},
        ):
            result, _, _ = self.run_runner(list(contents), contents=contents, fake_bun=probe_bun,
                                           uname="Linux", extra_env=extra)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(r2_log.read_text(encoding="utf-8"), "")

    def test_ci_runs_webviews_tests_per_file(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        step = text[text.index("      - name: Test webviews\n"):]
        step = step[: step.index("\n      - name:", 10)]
        # The step's wrapper runs this runner, then compares a pull request's reds with its base's.
        self.assertIn("scripts/ci/webviews-tests-new-reds.sh", step)
        self.assertIn('bash "$here/run-webviews-tests.sh"', (RUNNER.parent / "webviews-tests-new-reds.sh").read_text())
        self.assertNotIn("bun run test", step)


class ShardHelper(unittest.TestCase):
    def run_helper(self, *args):
        return subprocess.run([sys.executable, str(SHARDS), *args], capture_output=True, text=True, check=True)

    def test_merge_averages_with_the_prior_manifest_and_drops_bad_entries(self):
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (temp / "prior.json").write_text(json.dumps({"a": 10, "gone": 4, "bad": "x"}))
        (temp / "s1.json").write_text(json.dumps({"a": 20, "b": 5}))
        (temp / "s2.json").write_text(json.dumps({"c": -1, "d": True, "e": 7.25}))
        self.run_helper("merge", str(temp / "new" / "m.json"), str(temp / "prior.json"), str(temp / "s1.json"),
                        str(temp / "s2.json"), str(temp / "missing.json"))
        self.assertEqual(json.loads((temp / "new" / "m.json").read_text()), {"a": 15, "b": 5, "e": 7.2, "gone": 4})

    def test_record_keeps_each_files_first_run(self):
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (temp / "lines").write_text("12 test/a.test.ts\n3 test/b.test.ts\n40 test/a.test.ts\nnot a line\n")
        self.run_helper("record", str(temp / "lines"), str(temp / "out.json"))
        self.assertEqual(json.loads((temp / "out.json").read_text()), {"test/a.test.ts": 12, "test/b.test.ts": 3})

    def test_record_skips_a_failed_first_run(self):
        """A file that fails at once took 0 s; recording that halved its weight each run (772 files at 0 s on 11-27)."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (temp / "lines").write_text("0 FAIL test/broken.test.ts\n9 PASS test/broken.test.ts\n"
                                    "7 PASS test/a.test.ts\n120 TIMEOUT test/hang.test.ts\n5 test/old.test.ts\n")
        self.run_helper("record", str(temp / "lines"), str(temp / "out.json"))
        self.assertEqual(json.loads((temp / "out.json").read_text()),
                         {"test/a.test.ts": 7, "test/hang.test.ts": 120, "test/old.test.ts": 5})

    def test_zero_second_files_spread_over_the_shards(self):
        """A 0 s file grew no shard, so all of them went to one (run 45937345076: 1452 files on shard 2)."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        files = [f"test/z{index:02}.test.ts" for index in range(40)]
        (temp / "files").write_bytes(b"".join(name.encode() + b"\0" for name in files))
        (temp / "serial").write_bytes(b"")
        (temp / "d.json").write_text(json.dumps({name: 0 for name in files}))
        counts = []
        for shard in (1, 2, 3, 4):
            out = self.run_helper("assign", str(temp / "files"), str(temp / "serial"), str(temp / "d.json"),
                                  str(shard), "4", "1,1,1").stdout
            counts.append(len([item for item in out.split("\0") if item]))
        self.assertEqual(counts, [10, 10, 10, 10])

    def test_dev_server_files_recorded_at_a_second_weigh_as_their_plausible_siblings(self):
        """406 of 481 dev-server files held 1 s or less on 11-27 (the rest: median 19 s). At 1 s each the
        split thought them free beside a long plain file and left that shard none; at their siblings'
        20 s they cost as much there as anywhere."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        plain = [f"test/p{index}.test.ts" for index in range(4)]
        dev = [f"test/dev{index:02}.test.ts" for index in range(24)]
        durations = dict(zip(plain, (60, 30, 30, 30)))
        durations.update({name: (20 if index < 3 else 1) for index, name in enumerate(dev)})
        (temp / "files").write_bytes(b"".join(name.encode() + b"\0" for name in plain + dev))
        (temp / "serial").write_bytes(b"".join(name.encode() + b"\0" for name in dev))
        (temp / "d.json").write_text(json.dumps(durations))
        counts = []
        for shard in (1, 2, 3, 4):
            out = self.run_helper("assign", str(temp / "files"), str(temp / "serial"), str(temp / "d.json"),
                                  str(shard), "4", "1,1,1").stdout
            counts.append(len([item for item in out.split("\0") if "/dev" in item]))
        self.assertEqual(sum(counts), 24)
        self.assertGreaterEqual(min(counts), 4, counts)  # it was [0, 8, 8, 8]

    def test_the_split_weighs_dev_server_and_alone_files_by_how_few_run_at_once(self):
        """Seventeen dev-server files of 8 s on one config: one warms alone (8 s), sixteen share the
        8-wide pool (16 s), 24 s in all; an alone file of 24 s is as much. A seconds-sum split would
        put 8 dev files beside it (64 + 24 against 72 s)."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        files = [f"test/dev{index:02}.test.ts" for index in range(17)] + ["test/alone.test.ts"]
        (temp / "test").mkdir()
        for name in files:
            (temp / name).write_text("// cmux-web-test-alone\n" if "alone" in name else "// vite.config.acpmux-pane.mjs\n")
        (temp / "files").write_bytes(b"".join(name.encode() + b"\0" for name in files))
        (temp / "serial").write_bytes((temp / "files").read_bytes())
        (temp / "d.json").write_text(json.dumps({**{name: 8 for name in files}, "test/alone.test.ts": 24}))
        split = [subprocess.run([sys.executable, str(SHARDS), "assign", "files", "serial", "d.json", str(n), "2"],
                                cwd=temp, capture_output=True, check=True).stdout.split(b"\0")[:-1] for n in (1, 2)]
        self.assertEqual(sorted(len(shard) for shard in split), [1, 17], split)

    def test_the_split_takes_the_runners_widths_and_refuses_bad_ones(self):
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        files = [f"test/dev{index:02}.test.ts" for index in range(17)] + ["test/alone.test.ts"]
        (temp / "test").mkdir()
        for name in files:
            (temp / name).write_text("// cmux-web-test-alone\n" if "alone" in name else "// vite.config.acpmux-pane.mjs\n")
        (temp / "files").write_bytes(b"".join(name.encode() + b"\0" for name in files))
        (temp / "serial").write_bytes((temp / "files").read_bytes())
        (temp / "d.json").write_text(json.dumps({**{name: 8 for name in files}, "test/alone.test.ts": 24}))
        def split(*widths):
            return sorted(len(subprocess.run([sys.executable, str(SHARDS), "assign", "files", "serial", "d.json", str(n),
                                              "2", *widths], cwd=temp, capture_output=True, check=True).stdout.split(b"\0")[:-1])
                          for n in (1, 2))
        self.assertEqual(split(), [1, 17])  # the 32 vCPU widths: 8 dev lanes
        self.assertEqual(split("6,2,8"), [1, 17])
        self.assertEqual(split("6,2,2"), [7, 11])
        bad = subprocess.run([sys.executable, str(SHARDS), "assign", "files", "serial", "d.json", "1", "2", "6,2"],
                             cwd=temp, capture_output=True, text=True)
        self.assertEqual(bad.returncode, 2, bad.stderr)

    def test_the_plan_counts_each_configs_warming_file_alone(self):
        """One config with files of 100 s and 20 s: the 20 s file warms alone, then the 100 s one runs
        on the warm cache. 120 s, not the 100 s of an 8-lane pool."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        spec = importlib.util.spec_from_file_location("webviews_test_shards", SHARDS)
        shards = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(shards)
        for name in ("pane-a", "pane-b"):
            (temp / name).write_text("// vite.config.acpmux-pane.mjs\n")
        (temp / "gallery-c").write_text("// vite.config.gallery-dev.ts\n")
        plan = shards.ShardPlan()
        configs = {name: shards.vite_config(str(temp / name)) for name in ("pane-a", "pane-b", "gallery-c")}
        self.assertEqual(configs, {"pane-a": "pane", "pane-b": "pane", "gallery-c": "gallery"})
        plan.add("dev", 100_000, "pane")
        self.assertEqual(plan.wall(), 100_000)
        self.assertEqual(plan.wall("dev", 20_000, "pane"), 120_000)
        plan.add("dev", 20_000, "pane")
        self.assertEqual(plan.wall("dev", 5_000, "gallery"), 125_000)  # a second config warms alone too
        self.assertEqual(plan.wall("plain", 30_000), 150_000)


    def test_the_split_spreads_browser_files_by_how_few_run_at_once(self):
        """A 30 s plain file and 32 browser files of 10 s on two shards. Counted as plain files on 32
        lanes, all 32 browser files fit beside nothing on the other shard in 10 s, and they went there
        together (shard 1 of #27329's run held 34 of them). On 8 browser lanes they would take 40 s
        there, so the plain file's shard takes about half of them beside its 30 s file."""
        temp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (temp / "test").mkdir()
        browsers = [f"test/b{index:02}.test.ts" for index in range(32)]
        for name in browsers:
            (temp / name).write_text('import { chromium } from "playwright";\n')
        (temp / "test/plain.test.ts").write_text("")
        files = ["test/plain.test.ts", *browsers]
        (temp / "files").write_bytes(b"".join(name.encode() + b"\0" for name in files))
        (temp / "serial").write_bytes(b"")
        (temp / "d.json").write_text(json.dumps({**{name: 10 for name in browsers}, "test/plain.test.ts": 30}))
        split = [subprocess.run([sys.executable, str(SHARDS), "assign", "files", "serial", "d.json", str(n), "2"],
                                cwd=temp, capture_output=True, check=True).stdout.split(b"\0")[:-1] for n in (1, 2)]
        with_plain = next(shard for shard in split if b"test/plain.test.ts" in shard)
        without = next(shard for shard in split if b"test/plain.test.ts" not in shard)
        # Counted on 32 plain lanes, all 32 went beside nothing: (0, 32).
        self.assertEqual((len(with_plain) - 1, len(without)), (15, 17), split)

    def test_small_files_balance_total_work_under_a_tall_makespan(self):
        """A single 300 s file on shard 1 must not cause 100 small files to pile onto shard 2."""
        spec = importlib.util.spec_from_file_location("webviews_test_shards", SHARDS)
        shards = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(shards)
        files = ["tall-a", "tall-b", *[f"small-{i:03d}" for i in range(120)]]
        durations = {"tall-a": 300.0, "tall-b": 150.0, **{f"small-{i:03d}": 5.0 for i in range(120)}}
        split = shards.assign(files, set(), durations, 4, widths=(6, 2, 2))
        totals = [0.0] * 4
        for name, idx in zip(files, split):
            totals[idx] += durations[name]
        # Before this fix, shard 2 (150 s) absorbed nearly every 5 s file while shard 1 (300 s) stayed nearly empty.
        self.assertLessEqual(max(totals) - min(totals), 60.0, f"unbalanced shard totals: {totals}")

    def test_the_plan_runs_browser_files_beside_plain_files(self):
        spec = importlib.util.spec_from_file_location("webviews_test_shards", SHARDS)
        shards = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(shards)
        plan = shards.ShardPlan()
        plan.add("plain", 50_000)
        self.assertEqual(plan.wall("browser", 30_000), 50_000)  # beside the plain pool, not after it
        for _ in range(8):
            plan.add("browser", 30_000)
        self.assertEqual(plan.wall("browser", 30_000), 60_000)  # a ninth waits for a lane


class Workflow(unittest.TestCase):
    def test_every_shard_splits_by_the_one_manifest_web_subarea_scope_hands_it(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        scope = text[text.index("  web-subarea-scope:"):text.index("  web-typecheck:")]
        self.assertIn("restore-keys: webviews-test-durations-", scope)
        self.assertIn("name: webviews-test-durations\n", scope)
        self.assertIn("overwrite: true", scope[scope.index("name: webviews-test-durations\n"):][:200])
        shard = text[text.index("  react-apps-check-shard:"):text.index("  react-apps-base-check:")]
        download = shard[shard.index("      - name: Download the duration manifest"):]
        download = download[:download.index("\n      - name:", 10)]
        self.assertIn("name: webviews-test-durations\n", download)
        self.assertNotIn("continue-on-error", download)  # a shard never splits without it
        self.assertNotIn("webviews-test-durations-", shard.split("Download the duration manifest")[1].split("Test webviews")[0])  # no cache restore
        self.assertIn("CMUX_WEB_TEST_DURATIONS: ${{ runner.temp }}/webviews-durations/manifest.json", shard)
        self.assertIn("webviews_test_shards.py", shard[shard.index("cp ../scripts/ci/run-webviews-tests.sh"):][:200])
        upload = shard[shard.index("      - name: Upload this shard's durations"):]
        upload = upload[:upload.index("\n      - name:", 10)]
        self.assertIn("continue-on-error: true", upload)  # optional upkeep never fails a required shard
        self.assertIn("timeout-minutes:", upload)
        gate = shard[shard.index("      - name: Fail on the gate checks"):]
        self.assertIn("DURATIONS_UPLOAD: ${{ steps.durations-upload.outcome }}", gate)
        self.assertNotIn('"DURATIONS_UPLOAD|', gate)  # read as a warning, never one of the failing gates
        check = text[text.index("  react-apps-check:"):text.index("  webviews-test-durations:")]
        self.assertNotIn("durations", check)  # the required gate does no manifest upkeep
        upkeep = text[text.index("  webviews-test-durations:"):text.index("  diff-sidecar-check:")]
        self.assertIn("webviews_test_shards.py merge", upkeep)
        self.assertIn("key: webviews-test-durations-${{ github.run_id }}-${{ github.run_attempt }}", upkeep)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", upkeep)
        self.assertIn("timeout-minutes: 5", upkeep)


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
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


def _run_one_webviews_test(item: tuple[str, str]) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))

    # Schedule timer/timeout-heavy PerFileRunner cases first so stragglers start at t=0.
    work.sort(key=lambda item: (0 if item[0] == "PerFileRunner" else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))

    # Pre-warm shared read-only symlink farm before fork().
    path_without_timeout()

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_webviews_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()

    elapsed = time.perf_counter() - t0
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
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
        len(sys.argv) == 1
        and os.environ.get("TEST_WEBVIEWS_TESTS_PER_FILE_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
