#!/usr/bin/env python3
"""scripts/bench/benchlib/baselines.py and `cmux-bench for-paths --run --repeats 3 --baselines`.

Leo, 2026-11-27: "A PR fetches only the baselines for its own areas, which takes milliseconds. A wall-clock result
blocks only if it's more than ~15% worse on 3 repeats. If the baseline is missing, no Mac is free or the
infrastructure is flaky, the check posts a warning and passes."

  - only its own areas: a pull request's fetch asks a local HTTP store for exactly its areas' objects, nothing
    else, and 20 areas come back in well under a second;
  - the rule: 3 of 3 repeats over 115% of the baseline regresses; 2 of 3, or fewer than 3 measurements, passes;
  - fail open: a missing object, an unreachable store, a broken object or a failing bench warns and exits 0;
  - end to end: `baselines record` writes what `for-paths --baselines` reads, and the CLI exits 1 only on the
    3-of-3 regression.
"""
from __future__ import annotations

import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import functools
import multiprocessing
import unittest
import unittest.mock
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/bench"))

from benchlib import baselines as bl  # noqa: E402
from benchlib import relevance as rel  # noqa: E402

CLI = ROOT / "scripts/bench/cmux-bench"
MCLASS = "test-class"


class Store:
    """A static HTTP server over a directory that records every path it was asked for."""

    def __init__(self, root: Path):
        asked: list[str] = []
        self.asked = asked

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *a, **k):
                super().__init__(*a, directory=str(root), **k)

            def do_GET(self):  # noqa: N802
                asked.append(self.path)
                super().do_GET()

            def log_message(self, *a):
                pass

        class Server(http.server.ThreadingHTTPServer):
            # socketserver's listen backlog is 5 and fetch() opens up to 16 connections at once: on a loaded runner
            # whose accept thread falls behind, the kernel can drop the extra SYNs and a client retries only after
            # its 1 s SYN timeout (bench-relevance-map once read "20 areas took 1039 ms"). A real store has no such cap.
            request_queue_size = 64

        self.server = Server(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def result(cmd: str, areas: list[str], reps: list[float]) -> dict:
    return {"cmd": cmd, "areas": areas, "status": "ok", "repeats_s": reps, "seconds": sorted(reps)[len(reps) // 2]}


class Rule(unittest.TestCase):
    def test_three_of_three_over_regresses(self):
        self.assertEqual(bl.judge([1.2, 1.3, 1.16], 1.0), bl.REGRESSED)

    def test_one_fast_repeat_passes(self):
        self.assertEqual(bl.judge([1.2, 1.3, 1.10], 1.0), bl.PASSED)

    def test_exactly_fifteen_percent_passes(self):
        self.assertEqual(bl.judge([1.15, 1.15, 1.15], 1.0), bl.PASSED)

    def test_same_runner_rule_needs_every_repeat_over_the_noise_band(self):
        self.assertTrue(bl.slower_than_base([1.5, 1.5, 1.5], [1.0, 1.0, 1.0]))
        self.assertFalse(bl.slower_than_base([1.2, 1.2, 1.2], [1.0, 1.0, 1.0]))  # under the 1.25x floor
        self.assertFalse(bl.slower_than_base([1.5, 1.5, 1.5], [1.0, 1.6, 0.7]))  # a noisy base widens the band
        self.assertFalse(bl.slower_than_base([0.2332, 0.2338, 0.2221], [0.2357, 0.2185, 0.238]))  # cmux#84455 A/B
        self.assertFalse(bl.slower_than_base([9.0, 9.0], [1.0, 1.0, 1.0]))  # too few repeats

    def test_fewer_than_three_repeats_never_regresses(self):
        self.assertEqual(bl.judge([5.0, 5.0], 1.0), bl.NO_MEASURE)

    def test_no_baseline_passes(self):
        self.assertEqual(bl.judge([5.0, 5.0, 5.0], None), bl.NO_BASELINE)

    def test_tightest_area_baseline_wins(self):
        docs = bl.documents([result("a", ["X"], [2.0, 2.0, 2.0])], MCLASS, "s")
        docs.update(bl.documents([result("a", ["Y"], [1.0, 1.0, 1.0])], MCLASS, "s"))
        self.assertEqual(bl.lookup(docs, ["X", "Y"], "a"), (1.0, "Y"))


class Fetch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        results = [result(f"bench {i}", [f"Area {i}"], [1.0 + i, 1.1 + i, 1.2 + i]) for i in range(40)]
        bl.write_dir(bl.documents(results, MCLASS, "abc"), self.root)
        self.store = Store(self.root)

    def tearDown(self):
        self.store.close()
        self.tmp.cleanup()

    def test_fetches_only_its_own_areas_in_milliseconds(self):
        want = [f"Area {i}" for i in range(0, 40, 2)]
        docs, missing, took = bl.fetch(want, MCLASS, self.store.url)
        self.assertEqual(sorted(docs), sorted(want))
        self.assertEqual(missing, {})
        self.assertEqual(sorted(self.store.asked), sorted(f"/{bl.object_path(a, MCLASS)}" for a in want))
        self.assertLess(took, 1.0, f"20 areas took {took * 1000:.0f} ms")
        self.assertEqual(bl.lookup(docs, ["Area 4"], "bench 4"), (5.1, "Area 4"))

    def test_missing_area_is_a_reason_not_an_error(self):
        docs, missing, _ = bl.fetch(["Area 1", "Nope"], MCLASS, self.store.url)
        self.assertEqual(list(docs), ["Area 1"])
        self.assertEqual(missing, {"Nope": "no baseline recorded"})

    def test_stale_baseline_is_no_baseline(self):
        # cmux#83625 / cmux#79628: the pull request's class was last recorded 2026-11-29 (0.124 s) and kept gating
        # 17 days later, after the recorder moved to another runner label.
        path = self.root / bl.object_path("Area 1", MCLASS)
        doc = json.loads(path.read_text())
        doc["recorded_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - (bl.MAX_AGE_H + 1) * 3600))
        path.write_text(json.dumps(doc))
        docs, missing, _ = bl.fetch(["Area 1", "Area 2"], MCLASS, self.store.url)
        self.assertEqual(list(docs), ["Area 2"])
        self.assertIn("older than 72 h", missing["Area 1"])
        doc.pop("recorded_at")
        path.write_text(json.dumps(doc))
        _, missing, _ = bl.fetch(["Area 1"], MCLASS, self.store.url)
        self.assertIn("recorded_at", missing["Area 1"])

    def test_nightly_records_on_the_pull_request_jobs_label(self):
        # The Linux recorder measures on the exact runs-on the pull request bench job runs on, so each record fills
        # the class a pull request reads; only the upload job holds the bucket key on an owned runner.
        import re
        wf = ROOT / ".github/workflows"
        pr = re.search(r"^    runs-on: (.+)$", (wf / "bench-relevance-pr.yml").read_text(), re.M).group(1)
        nightly = (wf / "bench-baselines-nightly.yml").read_text()
        measure = nightly.split("\n  measure:\n", 1)[1].split("\n  record:\n", 1)[0]
        self.assertEqual(re.search(r"^    runs-on: (.+)$", measure, re.M).group(1), pr)
        self.assertNotIn("secrets.", measure)

    def test_unreachable_store_fails_open(self):
        docs, missing, took = bl.fetch(["Area 1"], MCLASS, "http://127.0.0.1:9", timeout=1.0)
        self.assertEqual(docs, {})
        self.assertIn("unreachable", missing["Area 1"])
        self.assertLess(took, 3.0)

    def test_broken_object_fails_open(self):
        (self.root / bl.object_path("Area 2", MCLASS)).write_text("{not json")
        docs, missing, _ = bl.fetch(["Area 2"], MCLASS, self.store.url)
        self.assertEqual(docs, {})
        self.assertEqual(missing["Area 2"], "baseline object is not JSON")

    def test_record_keeps_only_fully_measured_benches(self):
        rows = [result("full", ["A"], [1.0, 2.0, 3.0]), result("short", ["A"], [1.0])]
        doc = bl.documents(rows, MCLASS, "s")["A"]
        self.assertEqual([e["cmd"] for e in doc["benches"].values()], ["full"])
        self.assertEqual(next(iter(doc["benches"].values()))["value_s"], 2.0)


MAP = """
[[area]]
name = "Fake area"
paths = ["fake/**"]
benches = []
tests = []
run = ["sh {bench} {state}"]
"""

# Prints the next value of $VALUES (comma-separated) on each call, by a counter file beside the state.
BENCH = """
state="$1"
n=0
[ -f "$state" ] && read -r n < "$state"
printf "%s\n" "$((n + 1))" > "$state"
IFS=,
set -- $VALUES
shift "$((n % $#))"
printf "bench_seconds=%s\n" "$1"
"""


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_RESULTS = {}
_FORK_CLASSES = {}


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(classes, max_workers: int = 8):
    items = []
    cls_map = {}
    for cls in classes:
        cls_map[cls.__name__] = cls
        for name, val in sorted(cls.__dict__.items()):
            if getattr(val, "_is_fork_case", False):
                items.append((cls.__name__, name))
    if not items:
        return {}
    prev_classes = dict(_FORK_CLASSES)
    _FORK_CLASSES.update(cls_map)
    try:
        workers = min(_usable_cpus(), len(items), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    out = pool.map(_run_fork_case, items)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(out)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(item) for item in items)
    finally:
        _FORK_CLASSES.clear()
        _FORK_CLASSES.update(prev_classes)


def setUpModule():
    _FORK_RESULTS.update(_run_cases_in_fork_pool([MacFleetLog, MacFleetDetached, BaseWorktreeTests], max_workers=8))


class EndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._git_tmp = tempfile.TemporaryDirectory(prefix="cmux-bench-e2e-repo-")
        cls.addClassCleanup(cls._git_tmp.cleanup)
        cls._git_repo = Path(cls._git_tmp.name)
        (cls._git_repo / "fake").mkdir()
        (cls._git_repo / "fake" / "x.py").write_text("x = 1\n", encoding="utf-8")
        subprocess.run(["git", "init", "-q"], cwd=cls._git_repo, check=True, timeout=60)
        subprocess.run(["git", "config", "user.email", "t@t"], cwd=cls._git_repo, check=True, timeout=60)
        subprocess.run(["git", "config", "user.name", "t"], cwd=cls._git_repo, check=True, timeout=60)
        subprocess.run(["git", "add", "."], cwd=cls._git_repo, check=True, timeout=60)
        subprocess.run(
            ["git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init"],
            cwd=cls._git_repo,
            check=True,
            timeout=60,
        )
        shutil.rmtree(cls._git_repo / ".git" / "hooks", ignore_errors=True)
        _FORK_RESULTS.update(_run_cases_in_fork_pool([cls], max_workers=8))

    def setUp(self):
        if not getattr(self, "_running_in_pool", False):
            if (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
                self.tmp = None
                return
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        bench = self.dir / "bench.py"
        bench.write_text(BENCH)
        self.state = self.dir / "state"
        self.map = self.dir / "map.toml"
        self.map.write_text(MAP.format(bench=bench, state=self.state))
        self.store = self.dir / "store"
        self.git_repo = self.dir / "repo"
        shutil.copytree(self._git_repo, self.git_repo)
        self.env = {**os.environ, "CMUX_BENCH_MACHINE_CLASS": MCLASS, "CMUX_BENCH_REPO_ROOT": str(self.git_repo)}

    def tearDown(self):
        if self.tmp is not None:
            self.tmp.cleanup()

    def cli(self, *args: str, values: str, stdin: str = "") -> subprocess.CompletedProcess[str]:
        self.state.unlink(missing_ok=True)
        return subprocess.run([sys.executable, "-I", str(CLI), *args], input=stdin, text=True, capture_output=True,
                              env={**self.env, "VALUES": values}, cwd=self.git_repo, timeout=60)

    def record(self, values: str):
        res = self.cli("baselines", "record", "--out", str(self.store), "--map", str(self.map), values=values)
        self.assertEqual(res.returncode, 0, res.stderr)

    def check(self, values: str) -> subprocess.CompletedProcess[str]:
        return self.cli("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3",
                        "--baselines", str(self.store), values=values, stdin="fake/x.py\n")

    @_fork_case
    def test_record_then_compare(self):
        self.record("1.0,0.9,1.1")  # median 1.0
        ok = self.check("1.10,1.05,1.12")
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertIn("within-baseline", ok.stdout)
        noise = self.check("1.5,1.4,1.10")  # one repeat inside 15%: noise, passes
        self.assertEqual(noise.returncode, 0, noise.stdout + noise.stderr)
        # Over the nightly value with no base measured on this runner: a warning, not a red (the red needs the
        # same-runner base: test_over_the_nightly_baseline_is_red_only_when_slower_than_base_on_this_runner).
        slow = self.check("1.3,1.25,1.2")
        self.assertEqual(slow.returncode, 0, slow.stdout + slow.stderr)
        self.assertIn("base-not-measured", slow.stdout)
        self.assertIn("::warning title=Bench vs base::", slow.stderr)

    @_fork_case
    def test_missing_baseline_warns_and_passes(self):
        res = self.check("9,9,9")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("no baseline recorded", res.stderr)
        self.assertIn("fail open", res.stderr)

    @_fork_case
    def test_unreachable_store_warns_and_passes(self):
        res = self.cli("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3",
                       "--baselines", "http://127.0.0.1:9", values="9,9,9", stdin="fake/x.py\n")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("unreachable", res.stderr)

    @_fork_case
    def test_over_the_nightly_baseline_is_red_only_when_slower_than_base_on_this_runner(self):
        """cmux#81588: a TOML-only change was red at 0.39-0.50 s against a 0.22 s nightly baseline while the base
        measured 0.33-0.54 s on one fleet host. Over the nightly baseline, the bench runs at --base-ref on the same
        runner: as slow as base is a notice and exits 0; more than 15% slower than base stays red."""
        self.record("1.0,1.0,1.0")
        args = ("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                str(self.store), "--base-ref", "HEAD")
        # Head repeats come first, then the base's.
        slow_runner = self.cli(*args, values="1.5,1.5,1.5,1.45,1.5,1.55", stdin="fake/x.py\n")
        self.assertEqual(slow_runner.returncode, 0, slow_runner.stdout + slow_runner.stderr)
        self.assertIn("over-nightly-base-too", slow_runner.stdout)
        self.assertIn("this runner is slow, not the change", slow_runner.stderr)
        slow_change = self.cli(*args, values="1.5,1.5,1.5,1.0,1.0,1.0", stdin="fake/x.py\n")
        self.assertEqual(slow_change.returncode, 1, slow_change.stdout + slow_change.stderr)
        self.assertIn("regressed", slow_change.stdout)
        # Without --base-ref the base is not measured: the nightly value from another host warns, never a red.
        bare = self.cli(*args[:-2], values="1.5,1.5,1.5", stdin="fake/x.py\n")
        self.assertEqual(bare.returncode, 0, bare.stdout + bare.stderr)
        self.assertIn("base-not-measured", bare.stdout)
        self.assertIn("::warning title=Bench vs base::", bare.stderr)
        # Inside the baseline, no base is checked out.
        fast = self.cli(*args, values="1.0,1.0,1.0", stdin="fake/x.py\n")
        self.assertEqual(fast.returncode, 0, fast.stdout + fast.stderr)
        self.assertNotIn("compare with HEAD on this runner", fast.stderr)

    @_fork_case
    def test_other_machine_class_compares_with_base_on_this_runner(self):
        """cmux#65157: a baseline from another CPU in the same pool is never the yardstick. A pull request on a
        machine class the nightly did not record finds no baseline, runs the bench at --base-ref on its own runner
        and compares with that: slower than base is a notice and exits 0, never a red."""
        rec = self.cli("baselines", "record", "--out", str(self.store), "--map", str(self.map), values="0.5,0.5,0.5")
        self.assertEqual(rec.returncode, 0, rec.stderr)
        # Recorded under test-class; this run is another CPU.
        self.env["CMUX_BENCH_MACHINE_CLASS"] = "test-class-other-cpu"
        args = ("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                str(self.store), "--base-ref", "HEAD")
        # Head repeats come first (2 s each), then the base's (1 s each): the 0.5 s cross-host value is not used.
        slow = self.cli(*args, values="2,2,2,1,1,1", stdin="fake/x.py\n")
        self.assertEqual(slow.returncode, 0, slow.stdout + slow.stderr)
        self.assertIn("slower-than-base", slow.stdout)
        self.assertIn("at base, this runner", slow.stdout)
        self.assertIn("::notice title=Bench vs base::", slow.stderr)
        self.assertNotIn("0.500", slow.stdout)
        same = self.cli(*args, values="1,1,1,1,1,1", stdin="fake/x.py\n")
        self.assertEqual(same.returncode, 0, same.stdout + same.stderr)
        self.assertIn("within-baseline", same.stdout)
        # Without --base-ref it is the old fail-open warning, still no cross-host compare.
        bare = self.cli(*args[:-2], values="2,2,2", stdin="fake/x.py\n")
        self.assertEqual(bare.returncode, 0, bare.stdout + bare.stderr)
        self.assertIn("no baseline recorded", bare.stderr)

    @_fork_case
    def test_report_prints_the_same_runner_base_beside_head_and_nightly(self):
        """(a) The line names the head's repeats, the nightly value and the base measured on this runner, with the
        limit above which it would be red."""
        self.record("1.0,1.0,1.0")
        args = ("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                str(self.store), "--base-ref", "HEAD")
        res = self.cli(*args, values="1.5,1.5,1.5,1.45,1.5,1.55", stdin="fake/x.py\n")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("baseline 1.000 s", res.stdout)
        self.assertIn("base 1.500 s on this runner (repeats 1.450, 1.500, 1.550; red above", res.stdout)
        self.assertIn("repeats 1.500, 1.500, 1.500", res.stdout)

    @_fork_case
    def test_within_the_base_noise_band_is_not_red(self):
        """(b) cmux#84455: the self-bench measured 0.166-0.177 s against a 0.124 s nightly value from another host;
        a head inside its same-runner base's noise band (here 20% over a steady base, under the 1.25x floor)
        passes with a notice."""
        self.record("0.124,0.124,0.124")
        args = ("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                str(self.store), "--base-ref", "HEAD")
        res = self.cli(*args, values="0.169,0.177,0.166,0.142,0.140,0.145", stdin="fake/x.py\n")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("over-nightly-base-too", res.stdout)
        beyond = self.cli(*args, values="0.200,0.210,0.205,0.142,0.140,0.145", stdin="fake/x.py\n")
        self.assertEqual(beyond.returncode, 1, beyond.stdout + beyond.stderr)
        self.assertIn("by more than its noise band", beyond.stderr)

    @_fork_case
    def test_base_commit_missing_warns_and_passes(self):
        """(c) The base cannot be checked out on this runner (the commit is not in the checkout): over the nightly
        value is a warning naming why, never a red."""
        self.record("1.0,1.0,1.0")
        res = self.cli("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                       str(self.store), "--base-ref", "0" * 40, values="2,2,2", stdin="fake/x.py\n")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("base-not-measured", res.stdout)
        self.assertIn("could not be checked out on this runner", res.stderr)
        self.assertIn("::warning title=Bench vs base::", res.stderr)

    @_fork_case
    def test_unknown_base_ref_fails_open(self):
        res = self.cli("for-paths", "--stdin", "--map", str(self.map), "--run", "--repeats", "3", "--baselines",
                       str(self.store), "--base-ref", "no-such-ref-xyz", values="9,9,9", stdin="fake/x.py\n")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("no worktree at no-such-ref-xyz", res.stderr)


class MachineClass(unittest.TestCase):
    def test_cpu_model_is_in_the_key(self):
        """One pool label hands out different CPUs: the key carries the model, so two CPUs never share a baseline."""
        env = {k: v for k, v in os.environ.items() if k != "CMUX_BENCH_MACHINE_CLASS"}
        with unittest.mock.patch.dict(os.environ, env, clear=True):
            with unittest.mock.patch.object(bl, "cpu_model", return_value="AMD EPYC 9454P 48-Core Processor"):
                a = bl.machine_class()
            with unittest.mock.patch.object(bl, "cpu_model", return_value="Intel(R) Xeon(R) Platinum 8375C"):
                b = bl.machine_class()
            with unittest.mock.patch.object(bl, "cpu_model", return_value=""):
                c = bl.machine_class()
        self.assertNotEqual(a, b)
        self.assertIn("amd-epyc-9454p", a)
        self.assertTrue(c.endswith("-cpu-unknown"), c)
        for k in (a, b, c):
            self.assertEqual(len(bl.slug(k)), len(k))  # object_path does not truncate it (48 chars)
            self.assertLessEqual(len(k), 48)


class MacFleetLog(unittest.TestCase):
    """record-mac-fleet: SidebarChiefLagTests run 3 times in one fleet step; its log lines become the sidebar
    areas' objects under the fleet class, fetch reads them back, and a log with no bench line exits 1."""

    LINES = "\n".join(
        f"SIDEBAR-CHIEF-LAG ticks before n=1104 frames=120 p50_ms=1.0 p95_ms=9.90 max_ms=5 over16ms=0\n"
        f"SIDEBAR-CHIEF-LAG ticks after n=1104 frames=120 p50_ms=1.5 p95_ms={t} max_ms=9 over16ms=0 chiefs=5\n"
        f"SIDEBAR-CHIEF-LAG scroll after n=1104 frames=60 p50_ms=4.0 p95_ms={s} max_ms=12 over16ms=0\n"
        f"SIDEBAR-CHIEF-LAG remap after n=1104 full_pass_ms={r} avatar_calls=1104"
        for t, s, r in ((3.0, 8.0, 40.0), (3.2, 8.4, 42.0), (2.9, 8.1, 39.0)))

    @_fork_case
    def test_log_lines_become_the_sidebar_baselines(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "step.log"
            log.write_text("cmux-ci: step abcdef123 queued\n" + self.LINES + "\n")
            env = {**os.environ, "CMUX_BENCH_MACHINE_CLASS": "macos-arm64-fleet-light"}
            out = Path(tmp) / "out"
            got = subprocess.run([sys.executable, "-I", str(CLI), "baselines", "from-log", str(log), "--out", str(out),
                                  "--sha", "abc"], capture_output=True, text=True, env=env)
            self.assertEqual(got.returncode, 0, got.stderr)
            docs, missing, _ = bl.fetch(["Sidebar row feed and flush"], "macos-arm64-fleet-light", str(out))
            self.assertEqual(missing, {})
            benches = docs["Sidebar row feed and flush"]["benches"]
            ticks = benches[bl.bench_id("SidebarChiefLagTests ticks after p95_ms")]
            self.assertEqual(ticks["repeats_s"], [0.003, 0.0032, 0.0029])  # the "after" line only, in seconds
            self.assertEqual(ticks["value_s"], 0.003)
            self.assertEqual(len(benches), 3)

    @_fork_case
    def test_a_log_with_no_bench_line_is_red(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "step.log"
            log.write_text("error: build failed\n")
            got = subprocess.run([sys.executable, "-I", str(CLI), "baselines", "from-log", str(log), "--out",
                                  str(Path(tmp) / "out")], capture_output=True, text=True)
            self.assertEqual(got.returncode, 1)
            self.assertFalse((Path(tmp) / "out").exists())


STUB_CURL = r"""#!/usr/bin/env bash
# GET serves $STORE/<object key>; PUT --upload-file copies the file there (the R2 bucket as a directory).
up="" url=""
while [ $# -gt 0 ]; do
  case "$1" in --upload-file) up="$2"; shift ;; --config|-H|-o|-w|--max-time|--retry|--retry-delay|--aws-sigv4|-X) shift ;;
    http*) url="$1" ;; esac
  shift
done
key="${url%%\?*}"; key="${key##*/bench-baselines/}"
if [ -n "$up" ]; then mkdir -p "$(dirname "$STORE/$key")"; cp "$up" "$STORE/$key"; cat /dev/stdin >/dev/null; printf 200; exit 0; fi
[ -f "$STORE/$key" ] && cat "$STORE/$key" || exit 22
"""

STUB_CLIENT = r"""#!/usr/bin/env bash
echo "$*" >> "$STORE/calls"
case "$1" in
  run) echo "cmux-ci: step 0123456789abcdef01234567 (light, key k) detached; check run \"x\" on r@abc carries its verdict" >&2
       echo '{"id": "0123456789abcdef01234567", "log_url": "u", "report_check": {}}' ;;
  status) cat "$STORE/status.json" ;;
  log) cat "$STORE/step.log" ;;
esac
"""


class MacFleetDetached(unittest.TestCase):
    """baselines-mac-fleet.sh: the Mac step is submitted detached (never --background, which the light queue starved:
    every run cancelled unrun at 1200 s) and its id kept in R2; a later run records its log once it ended."""

    PENDING = "v1/macos-arm64-fleet-light/_pending.json"

    def run_script(self, store: Path):
        bindir = store / "bin"
        bindir.mkdir(exist_ok=True)
        (bindir / "curl").write_text(STUB_CURL)
        (bindir / "cmux-ci").write_text(STUB_CLIENT)
        for f in ("curl", "cmux-ci"):
            (bindir / f).chmod(0o755)
        out = store / "gh_output"
        out.write_text("")
        env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "STORE": str(store),
               "CMUX_CI_CLIENT": str(bindir / "cmux-ci"), "CI_CACHE_R2_PUBLIC_URL": "https://x/bench-baselines",
               "CI_CACHE_R2_ENDPOINT": "https://r2", "CI_CACHE_R2_BUCKET": "bench-baselines",
               "AWS_ACCESS_KEY_ID": "a", "AWS_SECRET_ACCESS_KEY": "s", "CMUX_BENCH_MACHINE_CLASS": "macos-arm64-fleet-light",
               "GITHUB_SHA": "f" * 40, "GITHUB_OUTPUT": str(out), "RUNNER_TEMP": str(store)}
        got = subprocess.run(["bash", str(ROOT / "scripts/bench/baselines-mac-fleet.sh")], capture_output=True,
                             text=True, env=env, cwd=ROOT)
        calls = (store / "calls").read_text() if (store / "calls").exists() else ""
        return got, out.read_text(), calls

    @_fork_case
    def test_no_pending_step_submits_one_detached_and_keeps_its_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            got, out, calls = self.run_script(store)
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertIn("--detach", calls)
            self.assertIn("--report-check", calls)
            self.assertNotIn("--background", calls)
            self.assertEqual(json.loads((store / self.PENDING).read_text())["id"], "0123456789abcdef01234567")
            self.assertNotIn("log=", out)

    @_fork_case
    def test_a_queued_step_keeps_its_place(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            (store / self.PENDING).parent.mkdir(parents=True)
            (store / self.PENDING).write_text('{"id": "aaaaaaaaaaaa", "sha": "abc", "deadline": "90m"}')
            (store / "status.json").write_text('{"id": "aaaaaaaaaaaa", "state": "queued"}')
            got, out, calls = self.run_script(store)
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertNotIn("run ", calls)
            self.assertNotIn("cancel ", calls)
            self.assertIn("is queued", got.stdout)
            self.assertNotIn("log=", out)

    @_fork_case
    def test_a_queued_step_with_no_deadline_is_resubmitted_with_one(self):
        # A step queued with no deadline sat behind every light job: a710b319 was still queued 16 h after its submit.
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            (store / self.PENDING).parent.mkdir(parents=True)
            (store / self.PENDING).write_text('{"id": "aaaaaaaaaaaa", "sha": "abc"}')
            (store / "status.json").write_text('{"id": "aaaaaaaaaaaa", "state": "queued"}')
            got, out, calls = self.run_script(store)
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertIn("cancel aaaaaaaaaaaa", calls)
            self.assertIn("--deadline 90m", calls)
            kept = json.loads((store / self.PENDING).read_text())
            self.assertEqual((kept["id"], kept["deadline"]), ("0123456789abcdef01234567", "90m"))

    @_fork_case
    def test_an_ended_step_hands_its_log_and_sha_on_and_clears_the_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            (store / self.PENDING).parent.mkdir(parents=True)
            (store / self.PENDING).write_text('{"id": "aaaaaaaaaaaa", "sha": "' + "b" * 40 + '"}')
            (store / "status.json").write_text('{"id": "aaaaaaaaaaaa", "state": "done", "exit_code": 0}')
            (store / "step.log").write_text(MacFleetLog.LINES + "\n")
            got, out, calls = self.run_script(store)
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertNotIn("run ", calls)
            self.assertIn(f"log={store / 'mac-bench.log'}", out)
            self.assertIn("sha=" + "b" * 40, out)
            self.assertIn("SIDEBAR-CHIEF-LAG", (store / "mac-bench.log").read_text())
            self.assertEqual(json.loads((store / self.PENDING).read_text())["id"], "")

    @_fork_case
    def test_a_cancelled_step_is_submitted_again(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            (store / self.PENDING).parent.mkdir(parents=True)
            (store / self.PENDING).write_text('{"id": "aaaaaaaaaaaa"}')
            (store / "status.json").write_text('{"id": "aaaaaaaaaaaa", "state": "cancelled"}')
            got, out, calls = self.run_script(store)
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertIn("--detach", calls)
            self.assertEqual(json.loads((store / self.PENDING).read_text())["id"], "0123456789abcdef01234567")


class BaseWorktreeTests(unittest.TestCase):
    """cmux#79375: JS/TS benches run `cd webviews && bun ...` in a sparse HEAD^1 worktree that lacked node_modules."""

    def _load_cli(self):
        from importlib.machinery import SourceFileLoader
        from importlib.util import module_from_spec, spec_from_loader

        loader = SourceFileLoader("cmux_bench_cli", str(CLI))
        mod = module_from_spec(spec_from_loader("cmux_bench_cli", loader))
        loader.exec_module(mod)
        return mod

    @_fork_case
    def test_base_dirs_includes_cd_target_and_base_worktree_links_node_modules(self):
        cli = self._load_cli()
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            (repo / "webviews" / "bench").mkdir(parents=True)
            (repo / "scripts").mkdir()
            (repo / "docs").mkdir()
            (repo / "webviews" / "bench" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "scripts" / "s.txt").write_text("s\n", encoding="utf-8")
            (repo / "docs" / "d.txt").write_text("d\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "config", "user.email", "t@t"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "config", "user.name", "t"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "add", "."], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init"], cwd=repo, check=True, timeout=60)
            # Untracked node_modules in main checkout (not committed).
            nm = repo / "webviews" / "node_modules" / "pkg"
            nm.mkdir(parents=True)
            sentinel = nm / "index.js"
            sentinel.write_text("module.exports = 42;\n", encoding="utf-8")

            plan = {"areas": [{"paths": ["Packages/Foo.swift"], "run": ["cd webviews && bun bench/a.ts"]}]}
            with unittest.mock.patch.object(rel, "ROOT", repo):
                dirs = cli._base_dirs(plan)
                self.assertIn("webviews", dirs)
                # The bench tooling reads ci/steps.toml: a base without ci/ measured a smaller map (cmux#84455).
                self.assertIn("ci", dirs)
                tmp, why = cli._base_worktree("HEAD", dirs)
                self.assertIsNotNone(tmp, why)
                try:
                    linked = Path(tmp) / "webviews" / "node_modules"
                    self.assertTrue(linked.is_symlink())
                    self.assertEqual((linked / "pkg" / "index.js").read_text(encoding="utf-8"), "module.exports = 42;\n")
                finally:
                    subprocess.run(["git", "worktree", "remove", "--force", tmp], cwd=repo, check=True, timeout=60)
                # Removing the sparse worktree must leave the main checkout's node_modules intact.
                self.assertEqual(sentinel.read_text(encoding="utf-8"), "module.exports = 42;\n")

    @_fork_case
    def test_webviews_base_prepares_its_own_inputs_and_dependencies(self):
        cli = self._load_cli()
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            tracked = {
                "scripts/cmux-next/web-bundle-key.py": 'print("webviews\\n:(glob)schemas/**/*.json")\n',
                "docs/d.txt": "docs\n",
                "webviews/package.json": '{"name":"fixture","scripts":{"postinstall":"generate"}}\n',
                "webviews/bun.lock": "base lock\n",
                "schemas/design/scale.json": '{"version":"base"}\n',
            }
            for name, value in tracked.items():
                file = repo / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(value, encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "config", "user.email", "t@t"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "config", "user.name", "t"], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "add", "."], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "-c", "commit.gpgsign=false", "commit", "-qm", "base"], cwd=repo, check=True, timeout=60)
            (repo / "webviews/bun.lock").write_text("head lock\n", encoding="utf-8")
            (repo / "schemas/design/scale.json").write_text('{"version":"head"}\n', encoding="utf-8")
            (repo / "scripts/cmux-next/web-bundle-key.py").write_text('print("webviews")\n', encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True, timeout=60)
            subprocess.run(["git", "-c", "commit.gpgsign=false", "commit", "-qm", "head"], cwd=repo, check=True, timeout=60)
            head_modules = repo / "webviews/node_modules"
            head_modules.mkdir()
            (head_modules / "sentinel").write_text("head", encoding="utf-8")
            real_run = subprocess.run
            installs = []
            fail_install = False

            def run(args, *pos, **kwargs):
                if args[:2] == ["bun", "install"]:
                    cwd = Path(kwargs["cwd"])
                    installs.append(cwd)
                    self.assertEqual(args, ["bun", "install", "--frozen-lockfile"])
                    self.assertEqual((cwd / "bun.lock").read_text(), "base lock\n")
                    self.assertEqual((cwd.parent / "schemas/design/scale.json").read_text(), '{"version":"base"}\n')
                    self.assertFalse((cwd / "node_modules").exists())
                    if fail_install:
                        return subprocess.CompletedProcess(args, 1, "", "fixture install failed\n")
                    (cwd / "node_modules").mkdir()
                    (cwd / "generated.json").write_text("base", encoding="utf-8")
                    return subprocess.CompletedProcess(args, 0, "", "")
                return real_run(args, *pos, **kwargs)

            with unittest.mock.patch.object(rel, "ROOT", repo), unittest.mock.patch.object(subprocess, "run", run):
                tmp, why = cli._base_worktree("HEAD^1", ["docs", "scripts", "webviews"])
                self.assertIsNotNone(tmp, why)
                try:
                    base = Path(tmp)
                    self.assertEqual(installs, [base / "webviews"])
                    self.assertEqual((base / "webviews/generated.json").read_text(), "base")
                    self.assertFalse((base / "webviews/node_modules").is_symlink())
                finally:
                    real_run(["git", "worktree", "remove", "--force", tmp], cwd=repo, check=True, timeout=60)
                fail_install = True
                tmp, why = cli._base_worktree("HEAD^1", ["docs", "scripts", "webviews"])
                self.assertIsNone(tmp)
                self.assertIn("fixture install failed", why)
                self.assertEqual(len(installs), 2)
                self.assertFalse(installs[-1].parent.exists())
                # Non-webview benches do not pay for preparation.
                tmp, why = cli._base_worktree("HEAD^1", ["docs", "scripts"])
                self.assertIsNotNone(tmp, why)
                try:
                    self.assertEqual(len(installs), 2)
                finally:
                    real_run(["git", "worktree", "remove", "--force", tmp], cwd=repo, check=True, timeout=60)
            self.assertEqual((head_modules / "sentinel").read_text(), "head")

    @_fork_case
    def test_report_runs_surfaces_base_detail_when_base_run_failed(self):
        import contextlib
        import io

        cli = self._load_cli()
        out, err = io.StringIO(), io.StringIO()
        results = [{
            "cmd": "cd webviews && bun bench/x.ts",
            "areas": ["New Tab (web)"],
            "status": rel.REGRESSED,
            "seconds": 47.0,
            "budget_s": None,
            "baseline_s": 39.9,
            "baseline_area": "New Tab (web)",
            "verdict": bl.REGRESSED,
            "repeats_s": [50.0, 46.0, 47.0],
            "detail": "",
            "base_detail": "base run error missing module",
        }]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cli._report_runs(results, markdown=True, as_json=False)
        self.assertEqual(rc, 1)
        self.assertIn("base run error missing module", out.getvalue())
        self.assertIn("base run error missing module", err.getvalue())

    @_fork_case
    def test_error_tail_skips_bun_version_footer(self):
        stderr = (
            "error: Cannot find module '../reactCompiler.mjs' from '/tmp/bench/run.ts'\n"
            "\n"
            "Bun v1.4.4 (Linux x64)\n"
        )
        got = rel._error_tail(stderr)
        self.assertIn("Cannot find module", got)
        self.assertNotIn("Bun v1.4.4", got)


if __name__ == "__main__":
    unittest.main(verbosity=2)
