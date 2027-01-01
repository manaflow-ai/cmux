#!/usr/bin/env python3
"""The broad Swift test pass runs as several processes, and every selected test falls in exactly one of them.

One swift test process ran every selected suite: its tests queued on one main thread, the windows they left open
piled up (3 -> 428 in run 40705037968) and the pass hit its limit with 466 tests unfinished.
scripts/cmux-next/swift-test-shards.py splits the selected targets by target and suite-name prefix.
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
from pathlib import Path

import yaml

# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "Packages" / "macOS" / "CmuxNext"
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next.yml"
SCRIPT = ROOT / "scripts" / "cmux-next" / "swift-test-shards.py"
sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import step_run  # noqa: E402

def load(name: str, path: Path):
    """A script as a module, registered in sys.modules first: a @dataclass reads its module from there
    (on Python 3.12 and 3.13 an unregistered module crashes the import)."""
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


shards = load("swift_test_shards", SCRIPT)


def matching(plan: list[dict], test_id: str) -> list[str]:
    """The shards that run `test_id`: their filter matches it and none of their skips does."""
    return [s["name"] for s in plan
            if re.search(s["filter"], test_id) and not any(re.search(k, test_id) for k in s.get("skip", []))]


class Plan(unittest.TestCase):
    def test_every_suite_of_every_target_is_in_exactly_one_shard(self) -> None:
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "all", 10)
        self.assertGreater(len(plan), 1)
        for target in shards.test_targets(PACKAGE / "Package.swift"):
            for suite in shards.suite_counts(PACKAGE / "Tests" / target):
                with self.subTest(suite=f"{target}.{suite}"):
                    self.assertEqual(len(matching(plan, f"{target}.{suite}/aTest()")), 1)

    def test_a_suite_the_sources_did_not_show_still_lands_in_exactly_one_shard(self) -> None:
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "all", 10)
        for name in ("Zz", "_Hidden", "lowercase", "S", "Sx9", "CmQ", "Ä"):
            with self.subTest(name=name):
                self.assertEqual(len(matching(plan, f"CmuxNextAppTests.{name}/aTest()")), 1)

    def test_the_cloud_suites_run_in_a_shard_of_their_own(self) -> None:
        # Run 40723548016, shard 4: three Cloud tests sat 300 s packed beside other suites, and pass alone.
        # The family later grew to 282 tests and its single own process deadlocked before the first test printed.
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "all", 10)
        cloud = [s for s in plan
                 if not s["skip"] and r"CmuxNextAppTests\.(?:Cloud" in s["filter"]]
        family = shards.suite_counts(PACKAGE / "Tests" / "CmuxNextAppTests")
        cloud_tests = sum(n for name, n in family.items() if name.startswith("Cloud"))
        expected_shards = max(1, (cloud_tests + shards.MIN_SHARD_TESTS - 1) // shards.MIN_SHARD_TESTS)
        self.assertEqual(len(cloud), expected_shards)
        self.assertEqual(sum(s["tests"] for s in cloud), cloud_tests)
        self.assertLess(max(s["tests"] for s in cloud), 1.5 * sum(s["tests"] for s in cloud) / len(cloud))
        for suite in ("CloudCodexDeviceRecoveryTests", "CloudWorkerMachineFilesTests", "CloudStartSessionTests"):
            with self.subTest(suite=suite):
                self.assertEqual(len(matching(plan, f"CmuxNextAppTests.{suite}/aTest()")), 1)
        self.assertEqual(len(matching(plan, "CmuxNextAppTests.ClipboardTests/aTest()")), 1)
        self.assertTrue(set(s["name"] for s in cloud).isdisjoint(matching(plan, "CmuxNextAppTests.ClipboardTests/aTest()")))
        self.assertEqual([s["skip"] for s in cloud], [[] for _ in cloud])

    def test_large_cloud_family_splits_across_own_shards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Package.swift").write_text('.testTarget(name: "CmuxNextAppTests")')
            (root / "Tests" / "CmuxNextAppTests").mkdir(parents=True)
            (root / "Tests" / "CmuxNextAppTests" / "CloudBigTests.swift").write_text(
                "".join(f"struct Cloud{c}Tests {{\n" + "    @Test func a() {}\n" * 40 + "}\n" for c in "ABCDE")
                + "struct ClipboardTests {\n    @Test func a() {}\n}\n")
            plan = shards.plan(root / "Tests", root / "Package.swift", "all", 4, measured={})
        cloud = [s for s in plan if not s["skip"] and r"CmuxNextAppTests\.(?:Cloud" in s["filter"]]
        self.assertEqual(len(cloud), 2)
        self.assertEqual(sum(s["tests"] for s in cloud), 200)
        self.assertEqual([s["skip"] for s in cloud], [[], []])

    def test_shards_are_balanced_and_the_largest_runs_first(self) -> None:
        """By seconds, not by test count: one suite can take as long as thousands of other tests."""
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "all", 10)
        seconds = [s["seconds"] for s in plan]
        self.assertEqual(seconds, sorted(seconds, reverse=True))
        packed = [s["seconds"] for s in plan if s["skip"]]
        self.assertLess(max(packed), 1.5 * sum(packed) / len(packed))
        # Nor does a shard of quick tests hold many more than the others: a process's windows pile up over its run.
        tests = [s["tests"] for s in plan if s["skip"]]
        self.assertLess(max(tests), 1.5 * sum(tests) / len(tests))

    def test_slow_suites_never_pile_up_in_one_shard(self) -> None:
        # Job 5a00a5b22e93: seven suites, 40 tests, were a third of the pass's time, and by count most of them fell in
        # two shards, which ran 27 minutes beside others of 4.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Package.swift").write_text('.testTarget(name: "ATests")')
            (root / "Tests" / "ATests").mkdir(parents=True)
            names = [a + b + "Tests" for a in "ABCDEFGH" for b in "abcdefgh"]
            (root / "Tests" / "ATests" / "X.swift").write_text(
                "".join(f"struct {n} {{\n" + "    @Test func a() {}\n" * 20 + "}\n" for n in names))
            slow = {f"ATests.{n}": 100.0 for n in ("AaTests", "AbTests", "BaTests", "CaTests")}
            plan = shards.plan(root / "Tests", root / "Package.swift", "all", 4, measured=slow)
        self.assertEqual([len(matching(plan, f"{suite}/a()")) for suite in slow], [1] * 4)
        self.assertEqual(len({matching(plan, f"{suite}/a()")[0] for suite in slow}), 4, plan)
        self.assertEqual(sum(s["tests"] for s in plan), 20 * len(names), "every test is still counted once")

    def test_every_measured_suite_exists(self) -> None:
        # A renamed or removed suite's seconds would weigh on nothing: refresh the file with `seconds`.
        measured = json.loads(shards.SUITE_SECONDS.read_text())
        self.assertGreater(len(measured), 20)
        counts = {t: shards.suite_counts(PACKAGE / "Tests" / t) for t in {k.split(".")[0] for k in measured}}
        gone = [k for k in measured if k.split(".")[1] not in counts[k.split(".")[0]]]
        self.assertLess(len(gone), len(measured) / 4, gone)

    def test_the_seconds_come_from_a_pass_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Package.swift").write_text('.testTarget(name: "ATests")\n.testTarget(name: "BTests")')
            for target in ("ATests", "BTests"):
                (root / "Tests" / target).mkdir(parents=True)
                (root / "Tests" / target / "X.swift").write_text(
                    "struct SlowTests {\n    @Test func a() {}\n    @Test(arguments: [1]) func b(_ n: Int) {}\n}\n")
            log = ("started shard 1 (~2 tests): ^(ATests\\.)\nstarted shard 2 (~2 tests, ~3 s): ^(BTests\\.)\n"
                   "::group::shard 2: exit 0 after 9 s\n✔ Test a() passed after 2.000 seconds.\n"
                   "::group::shard 1: exit 1 after 40 s\n✔ Test a() passed after 12.500 seconds.\n"
                   "✘ Test b(_:) with 1 test case failed after 7.100 seconds with 1 issue.\n")
            self.assertEqual(shards.seconds_from_log(root / "Tests", root / "Package.swift", log), {"ATests.SlowTests": 20})

    def test_every_test_of_every_target_is_counted_in_a_suite(self) -> None:
        # A `nonisolated struct` suite went uncounted: CmuxNextAgentPaneTests read as 737 tests of its 803.
        for target in shards.test_targets(PACKAGE / "Package.swift"):
            sources = (PACKAGE / "Tests" / target).rglob("*.swift")
            raw = sum(len(shards.TEST.findall(shards.source_code(p))) for p in sources)
            with self.subTest(target=target):
                self.assertEqual(sum(shards.suite_counts(PACKAGE / "Tests" / target).values()), raw)

    def test_a_test_named_in_a_comment_is_not_a_test(self) -> None:
        # SessionFixtureSize.swift (#40488) has no test and a doc comment that says `@Test(arguments:)`: the raw
        # count read it as a test in no suite (10633 != 10634), and a comment line inside a suite added to its size.
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "SomeTests"
            target.mkdir()
            (target / "Size.swift").write_text("/// A `@Test(arguments:)` list reads it.\nenum Size { case large }\n")
            (target / "A.swift").write_text("struct ASuite {\n    // @Test func old() {}\n    @Test func a() {}\n}\n")
            self.assertEqual(shards.suite_counts(target), {"ASuite": 1})
            self.assertEqual(shards.TEST.findall(shards.source_code(target / "Size.swift")), [])

    def test_a_free_test_function_runs_in_exactly_one_shard(self) -> None:
        # AgentPageOpsBtwTests.swift declares its @Test at file scope: Swift Testing names it Target.function().
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "SomeTests"
            target.mkdir()
            (target / "Free.swift").write_text('import Testing\n@Test("free")\nfunc freeOne() {}\n'
                                               "struct ASuite {\n    @Test func a() {}\n}\n")
            self.assertEqual(shards.suite_counts(target), {"freeOne": 1, "ASuite": 1})
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "all", 10)
        self.assertEqual(len(matching(plan, "CmuxNextAgentPaneTests.inlineBtwActionIsAllowlisted()")), 1)

    def test_one_target_whose_suites_share_a_long_prefix_still_splits_evenly(self) -> None:
        # Under a 4-character prefix cap, AgentPane* (489 tests) stayed one unit: shards of 489, 152, 49 and 47.
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "CmuxNextAgentPaneTests", 4)
        sizes = [s["seconds"] for s in plan]
        self.assertGreater(len(plan), 1)
        self.assertLess(max(sizes), 1.5 * sum(sizes) / len(sizes))
        for suite in shards.suite_counts(PACKAGE / "Tests" / "CmuxNextAgentPaneTests"):
            with self.subTest(suite=suite):
                self.assertEqual(len(matching(plan, f"CmuxNextAgentPaneTests.{suite}/aTest()")), 1)

    def test_only_the_selected_targets_and_never_an_excluded_one(self) -> None:
        plan = shards.plan(PACKAGE / "Tests", PACKAGE / "Package.swift", "CmuxNextFilesTests CmuxNextControlTests", 10,
                           {"CmuxNextControlTests"})
        self.assertEqual(matching(plan, "CmuxNextFilesTests.Any/aTest()"), ["shard 1"])
        self.assertEqual(matching(plan, "CmuxNextControlTests.Any/aTest()"), [])
        self.assertEqual(matching(plan, "CmuxNextAppTests.Any/aTest()"), [])

    def test_a_nonisolated_or_open_suite_is_its_own_suite(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "ATests"
            target.mkdir()
            (target / "X.swift").write_text("@MainActor struct ATests {\n    @Test func a() {}\n}\n"
                                            "nonisolated struct BTests {\n    @Test func b() {}\n    @Test func c() {}\n}\n"
                                            "@Suite private nonisolated final class CTests {\n    @Test func d() {}\n}\n")
            self.assertEqual(shards.suite_counts(target), {"ATests": 1, "BTests": 2, "CTests": 1})

    def test_a_small_selection_is_one_process(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Package.swift").write_text('.testTarget(\n    name: "ATests"\n)\n.testTarget(name: "BTests")\n')
            for target in ("ATests", "BTests"):
                (root / "Tests" / target).mkdir(parents=True)
                (root / "Tests" / target / "X.swift").write_text("struct XTests {\n    @Test func a() {}\n}\n")
            plan = shards.plan(root / "Tests", root / "Package.swift", "all", 8)
        self.assertEqual(len(plan), 1)
        self.assertEqual(matching(plan, "BTests.XTests/a()"), ["shard 1"])


FAKE_SWIFT_TEST = """#!/usr/bin/env bash
# A stand-in for swift-test-with-hang-sampler.sh: records when it opened the build database and when its
# helper started, and fails like SwiftPM when another start holds the database.
dir="$FAKE_DIR"; name="$(echo "$*" | tr -c 'A-Za-z0-9' _ | cut -c1-60)"
if { [ -n "${FAKE_LOCK_ONCE:-}" ] && [ ! -e "$dir/locked-$name" ]; } || ! mkdir "$dir/db" 2>/dev/null; then
  touch "$dir/locked-$name"
  echo "error: unable to attach DB: database is locked"; exit 1
fi
sleep 1; rmdir "$dir/db"
if [ -n "${FAKE_NO_TESTS:-}" ]; then
  echo "◇ Test run started."; echo "Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds"; exit 0
fi
echo "◇ Test run started."
echo "$name" >> "$dir/ran"
sleep 1
echo "✔ Test run with 1 test in 1 suite passed after 1 seconds."
"""


class Run(unittest.TestCase):
    def run_shards(self, count: int, at_once: int, lock_once: bool = False, left: float = 600,
                   spill: bool = False, no_tests: bool = False) -> tuple[int, list[str], Path]:
        tmp = Path(tempfile.mkdtemp())
        wrapper = tmp / "fake.sh"
        wrapper.write_text(FAKE_SWIFT_TEST)
        wrapper.chmod(0o755)
        plan = [{"name": f"shard {i}", "filter": f"^(T{i}\\.)", "tests": 1, "skip": []} for i in range(1, count + 1)]
        env = {"FAKE_DIR": str(tmp), "GITHUB_STEP_SUMMARY": ""}
        if lock_once:
            env["FAKE_LOCK_ONCE"] = "1"
        if no_tests:
            env["FAKE_NO_TESTS"] = "1"
        with mock.patch.dict("os.environ", env), mock.patch("sys.stdout"):
            status = shards.run(plan, at_once, str(wrapper), [], time.time() + left,
                                tmp / "spilled.json" if spill else None)
        ran = (tmp / "ran").read_text().split() if (tmp / "ran").exists() else []
        return status, ran, tmp

    def test_two_starts_never_hold_the_build_database_at_once(self) -> None:
        # Run 40734897241: three shards started together lost .build/build.db and ran no test.
        status, ran, _ = self.run_shards(3, 3)
        self.assertEqual(status, 0)
        self.assertEqual(len(ran), 3)

    def test_a_shard_that_exits_0_having_run_no_test_fails_loudly(self) -> None:
        # A shard whose filter matched nothing (its bundle gone or misnamed) prints "◇ Test run started." and
        # "Executed 0 tests", then exits 0: that is no pass.
        with mock.patch("builtins.print") as printed:
            status, ran, _ = self.run_shards(1, 1, no_tests=True)
        self.assertEqual((status, ran), (1, []))
        self.assertTrue(any("shard ran no test" in str(c) for c in printed.call_args_list))

    def test_a_shard_that_lost_the_database_before_any_test_runs_again_once(self) -> None:
        status, ran, _ = self.run_shards(2, 2, lock_once=True)
        self.assertEqual(status, 0)
        self.assertEqual(len(ran), 2)


    def test_a_shard_under_its_floor_spills_and_the_next_step_runs_it(self) -> None:
        # Run 41665450504: shard 13 took 867 s and shards 14 and 15 started with a 60 s limit and were cut short.
        status, ran, tmp = self.run_shards(2, 1, left=shards.SHARD_FLOOR_SECONDS - 5, spill=True)
        self.assertEqual((status, ran), (0, []))
        spilled = json.loads((tmp / "spilled.json").read_text())
        self.assertEqual([s["name"] for s in spilled["shards"]], ["shard 1", "shard 2"])
        with mock.patch.dict("os.environ", {"FAKE_DIR": str(tmp), "GITHUB_STEP_SUMMARY": ""}), mock.patch("sys.stdout"):
            status = shards.run_spilled(tmp / "spilled.json", str(tmp / "fake.sh"), time.time() + 600)
        self.assertEqual(status, 0)
        self.assertEqual(len((tmp / "ran").read_text().split()), 2)

    def test_a_pass_with_time_left_spills_nothing_and_a_missing_spill_file_fails(self) -> None:
        status, ran, tmp = self.run_shards(2, 1, spill=True)
        self.assertEqual((status, len(ran)), (0, 2))
        self.assertEqual(json.loads((tmp / "spilled.json").read_text())["shards"], [])
        with mock.patch("sys.stdout"):
            self.assertEqual(shards.run_spilled(tmp / "spilled.json", str(tmp / "fake.sh"), time.time() + 60), 0)
            self.assertEqual(shards.run_spilled(tmp / "missing.json", str(tmp / "fake.sh"), time.time() + 60), 1)


OVERRUN_SWIFT_TEST = """#!/usr/bin/env bash
# A stand-in for a shard that runs past its hang limit and ignores TERM: a wrapper still sampling and reporting,
# or a test helper that never exits.
trap '' TERM
echo "◇ Test run started."
echo "$*" >> "$FAKE_DIR/args"
echo "◇ Suite EarlyTests started."
[[ -n "${FAKE_PASSED:-}" ]] && echo "✔ Suite EarlyTests passed after 0.001 seconds."
[[ -n "${FAKE_FAILED:-}" ]] && echo "✘ Suite EarlyTests failed after 0.001 seconds with 1 issue."
echo "$$" >> "$FAKE_DIR/pids"
if [[ -n "${FAKE_LIMIT:-}" ]]; then
  echo "::error title=cmux-next swift test cut short::cut short by the whole-run limit (60 s)"; exit 143
fi
sleep "${FAKE_SLEEP:-30}"
"""


class Overrun(unittest.TestCase):
    """Run 48967827800, job 150616195132: the broad pass ran 40 m 32 s into its step's 40-minute timeout. The 2,280 s
    deadline was only read between shards, so one slow shard held the step until GitHub killed it, the spill file
    was never written, and the spilled step reran nothing (0 s)."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.wrapper = self.tmp / "overrun.sh"
        self.wrapper.write_text(OVERRUN_SWIFT_TEST)
        self.wrapper.chmod(0o755)
        self.plan = [{"name": "shard 1", "filter": "^(T1\\.)", "tests": 1, "skip": []}]
        self.env = {"FAKE_DIR": str(self.tmp), "GITHUB_STEP_SUMMARY": ""}

    def gone(self) -> None:
        for pid in (self.tmp / "pids").read_text().split():
            with self.subTest(pid=pid):
                self.assertTrue(process_gone.died(int(pid)), f"shard process {pid} outlived the run")

    def run_until(self, left: float, spill: Path | None) -> tuple[int, float]:
        began = time.time()
        with mock.patch.dict("os.environ", self.env), mock.patch("sys.stdout"), \
                mock.patch.object(shards, "SHARD_FLOOR_SECONDS", 0), \
                mock.patch.object(shards, "KILL_GRACE_SECONDS", 1, create=True):
            status = shards.run(self.plan, 1, str(self.wrapper), [], began + left, spill)
            self.printed = "".join(call.args[0] for call in sys.stdout.write.call_args_list if call.args)
        return status, time.time() - began

    def test_a_shard_still_running_past_the_deadline_is_ended_and_spilled_in_time(self) -> None:
        status, seconds = self.run_until(3, self.tmp / "spilled.json")
        self.assertLess(seconds, 20)
        self.assertEqual(status, 0)
        self.assertEqual([(s["name"], s["ran"]) for s in json.loads((self.tmp / "spilled.json").read_text())["shards"]],
                         [("shard 1", ["EarlyTests"])], "what it got to counts as run in the next step too")
        self.gone()

    def spilled_after(self, **env: str) -> dict:
        self.env.update(env)
        self.assertEqual(self.run_until(3, self.tmp / "spilled.json")[0], 0)
        [shard] = json.loads((self.tmp / "spilled.json").read_text())["shards"]
        return shard

    def test_the_next_step_leaves_out_what_passed_before_the_deadline(self) -> None:
        # Run 51798684256: shards 3, 6, 7, 8 and 9 started over in the spilled step and ended at the same suites again.
        self.plan[0]["suites"] = {"T1.EarlyTests": "EarlyTests", "T1.LateTests": "LateTests"}
        for ended_by in ({}, {"FAKE_LIMIT": "1"}):  # the pass, or the wrapper's own whole-run limit
            with self.subTest(ended_by=ended_by):
                shard = self.spilled_after(FAKE_PASSED="1", **ended_by)
                self.assertTrue(re.search(shard["skip"][0], "T1.EarlyTests/test()"))
                self.assertFalse(re.search(shard["skip"][0], "T1.LateTests/test()"))
                self.assertEqual(shards.never_ran(shard, []), ["T1.LateTests"])
        with mock.patch.dict("os.environ", {**self.env, "FAKE_LIMIT": "1"}), mock.patch("sys.stdout"):
            shards.run_spilled(self.tmp / "spilled.json", str(self.wrapper), time.time() + 60)
        self.assertIn("--skip " + shard["skip"][0], (self.tmp / "args").read_text().splitlines()[-1])
        self.gone()

    def test_a_shard_cut_off_is_no_verdict_in_either_step(self) -> None:
        self.env["GITHUB_STEP_SUMMARY"] = str(self.tmp / "summary.md")
        for limit in ("", "1"):  # the pass ends it, or the wrapper's own whole-run limit
            for spill, level, status in ((self.tmp / "spilled.json", "warning", 0), (None, "error", 1)):
                with self.subTest(limit=limit, level=level):
                    self.env["FAKE_LIMIT"] = limit
                    self.assertEqual(self.run_until(3, spill)[0], status)
                    self.assertIn(f"::{level} title=cmux-next swift test shard cut off, no verdict::shard 1", self.printed)
        rows = [line for line in (self.tmp / "summary.md").read_text().splitlines() if line.startswith("| shard 1 | 1 |")]
        self.assertEqual(sum(row.endswith("| cut off, no verdict |") for row in rows), 4, rows)
        self.gone()

    def test_a_suite_that_failed_before_the_deadline_runs_again(self) -> None:
        self.assertEqual(self.spilled_after(FAKE_FAILED="1")["skip"], [], "its red belongs to the step that ends the shard")
        self.gone()

    def test_a_suite_name_two_targets_share_runs_again(self) -> None:
        self.plan[0]["twice"] = {"EarlyTests": ["T1", "T2"]}
        self.assertEqual(self.spilled_after(FAKE_PASSED="1")["skip"], [])
        self.gone()

    def test_the_spilled_step_ends_a_shard_past_its_deadline_and_fails_it(self) -> None:
        self.plan[0]["suites"] = {"T1.EarlyTests": "EarlyTests", "T1.LateTests": "LateTests"}
        with mock.patch.object(shards, "report_never_ran", return_value=0) as report:
            status, seconds = self.run_until(3, None)
        self.assertLess(seconds, 20)
        self.assertEqual(status, 1)
        report.assert_called_once_with({"shard 1": ["T1.LateTests"]})
        self.gone()

    def test_a_pass_the_step_ends_still_writes_its_spill_file(self) -> None:
        # The step's own timeout signals the pass: the shards still running or not started go to the spill file.
        code = ("import importlib.util, sys, time; from pathlib import Path\n"
                f"spec = importlib.util.spec_from_file_location('s', {str(SCRIPT)!r})\n"
                "m = importlib.util.module_from_spec(spec); sys.modules['s'] = m; spec.loader.exec_module(m)\n"
                "plan = [{'name': f'shard {i}', 'filter': '^(T1)', 'tests': 1, 'skip': []} for i in (1, 2)]\n"
                f"sys.exit(m.run(plan, 1, {str(self.wrapper)!r}, [], time.time() + 900, Path({str(self.tmp / 'spilled.json')!r})))\n")
        proc = subprocess.Popen([sys.executable, "-c", code], env=dict(os.environ, **self.env, FAKE_SLEEP="600", FAKE_PASSED="1"),
                                stdout=subprocess.DEVNULL)
        deadline = time.time() + 15
        while not (self.tmp / "pids").exists() and time.time() < deadline:
            time.sleep(0.2)
        began = time.time()
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=20)
        self.assertLess(time.time() - began, 15)
        self.assertEqual([s["name"] for s in json.loads((self.tmp / "spilled.json").read_text())["shards"]],
                         ["shard 2", "shard 1"], "the one that never started gets its turn first")
        self.assertEqual([bool(s["skip"]) for s in json.loads((self.tmp / "spilled.json").read_text())["shards"]],
                         [False, True], "the shard that ran goes on after what it passed")
        self.gone()


HANGS_SWIFT_TEST = """#!/bin/bash
# A stand-in for one test process over suites A, B, C and D in that order, as the wrapper reports it. B hangs and C
# crashes; --skip leaves a suite out.
echo "$*" >> "$FAKE_DIR/args"
echo "◇ Test run started."
if [[ -n "${FAKE_BESIDE:-}" && " $* " != *" --no-parallel "* ]]; then
  # Tests side by side: A is done, B, C and D are open, and nothing says which of them hangs.
  printf '%s\\n' A B C D >> "$FAKE_DIR/ran"
  printf '◇ Suite %s started.\\n' A B C D
  echo "✔ Suite A passed after 0.001 seconds."
  echo "::error title=cmux-next swift test cut short::cut short by the stall rule (swift test exited 143)"; exit 143
fi
for suite in A B C D; do
  skipped=0; previous=""
  for arg in "$@"; do
    [[ "$previous" == --skip ]] && printf 'T1.%s/test()' "$suite" | grep -qE "$arg" && skipped=1
    previous="$arg"
  done
  [[ $skipped == 1 ]] && continue
  echo "$suite" >> "$FAKE_DIR/ran"
  echo "◇ Suite $suite started."
  if [[ "${FAKE_LIMIT:-}" == "$suite" ]]; then
    echo "::error title=cmux-next swift test cut short::cut short by the whole-run limit (60 s)"; exit 143
  fi
  case "$suite" in
    B) echo "::error title=cmux-next swift test cut short::cut short by the stall rule (swift test exited 143)"; exit 143 ;;
    C) echo "::error title=cmux-next swift test cut short::cut short by ${FAKE_CRASH:-the test process ending before its summary}"; exit 1 ;;
  esac
  echo "✔ Suite $suite passed after 0.001 seconds."
done
echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."
"""


class Hangs(unittest.TestCase):
    """Runs 51668109373 and 51659387795: a suite that hung or crashed took every later suite of its shard with it, so
    neither run could say how many tests were red."""

    def run_hangs(self, **env: str) -> tuple[int, list[str], str]:
        tmp = Path(tempfile.mkdtemp())
        wrapper = tmp / "hangs.sh"
        wrapper.write_text(HANGS_SWIFT_TEST)
        wrapper.chmod(0o755)
        plan = [{"name": "shard 1", "filter": "^(T1\\.)", "tests": 4, "skip": ["Heavy"],
                 "suites": {f"T1.{name}": name for name in ("A", "B", "C", "D", "HeavyTests", "OwnStep")}}]
        env = {"FAKE_DIR": str(tmp), "GITHUB_STEP_SUMMARY": str(tmp / "summary.md"), **env}
        with mock.patch.dict("os.environ", env), \
                mock.patch("builtins.print") as printed, mock.patch("sys.stdout"):
            status = shards.run(plan, 1, str(wrapper), ["--skip", "OwnStep"], time.time() + 600)
        self.summary = (tmp / "summary.md").read_text()
        self.assertTrue(all("--skip Heavy" in line for line in (tmp / "args").read_text().splitlines()))
        return status, (tmp / "ran").read_text().split(), "\n".join(str(c.args[0]) for c in printed.call_args_list if c.args)

    def run_step(self, *extra: str, **env: str) -> tuple[int, list[str], str]:
        tmp = Path(tempfile.mkdtemp())
        wrapper = tmp / "hangs.sh"
        wrapper.write_text(HANGS_SWIFT_TEST)
        wrapper.chmod(0o755)
        self.sources("T1").write_text("".join(f"struct {name} {{\n    @Test func test() {{}}\n}}\n" for name in "ABCD"))
        env = {"FAKE_DIR": str(tmp), "GITHUB_STEP_SUMMARY": str(tmp / "summary.md"), shards.ONE_AT_A_TIME: "", **env}
        with mock.patch.dict("os.environ", env), \
                mock.patch("builtins.print") as printed, mock.patch("sys.stdout"):
            status = shards.main(["one", "--name", "changed suites", "--tests-root", str(self.root / "Tests"), "--wrapper",
                                  str(wrapper), "--deadline", str(time.time() + 600), "--", *extra])
        return status, (tmp / "ran").read_text().split(), "\n".join(str(c.args[0]) for c in printed.call_args_list if c.args)

    def test_a_steps_one_process_goes_on_after_a_hang_and_a_crash(self) -> None:
        # The changed suites and the control package run in one process each: a hang there took the rest with it.
        status, ran, printed = self.run_step("--no-parallel", "--filter", "T1\\.", "--skip", "Heavy")
        self.assertEqual((status, ran), (1, ["A", "B", "C", "D"]))
        self.assertIn("suite hung::B hung in changed suites;", printed)
        self.assertIn("suite crashed::C crashed in changed suites after B;", printed)

    def test_a_hang_beside_other_tests_runs_the_unfinished_suites_again_one_at_a_time(self) -> None:
        status, ran, printed = self.run_step("--filter", "T1\\.", FAKE_BESIDE="1")
        self.assertEqual((status, ran), (143, ["A", "B", "C", "D", "B", "C", "D"]))
        self.assertIn("cut short with 1 of 4 suites done", printed)
        self.assertIn("suite hung::B hung in changed suites;", printed)
        self.assertIn("suite crashed::C crashed in changed suites after B;", printed)

    def test_a_hung_and_a_crashed_suite_are_named_and_the_rest_runs_once(self) -> None:
        status, ran, printed = self.run_hangs()
        self.assertEqual(status, 1)
        self.assertEqual(ran, ["A", "B", "C", "D"])
        self.assertIn("suite hung::B hung in shard 1;", printed)
        self.assertIn("suite crashed::C crashed in shard 1 after B;", printed)
        self.assertNotIn("never ran", printed + self.summary, "the shard got to every suite")

    def test_a_helper_ended_by_a_signal_loses_only_the_suite_that_crashed(self) -> None:
        # Runs 51715500832 and 51725974859: a test that died on signal 11 took 266 suites with it.
        status, ran, printed = self.run_hangs(FAKE_CRASH="a crash of the test helper (signal 11) (swift test exited 1)")
        self.assertEqual((status, ran), (1, ["A", "B", "C", "D"]))
        self.assertIn("suite crashed::C crashed in shard 1 after B;", printed)

    def test_the_suites_a_shard_never_got_to_are_a_red_of_their_own(self) -> None:
        # Not the suites a --skip leaves to another step (HeavyTests, OwnStep).
        status, ran, printed = self.run_hangs(FAKE_LIMIT="B")
        self.assertEqual((status, ran), (1, ["A", "B"]))
        self.assertIn("suites never ran::2 suites never ran,", printed)
        self.assertIn("shard 1: 2 (T1.C, T1.D)", printed)
        self.assertIn("### 2 Swift suites never ran", self.summary)

    def test_a_suite_counts_as_run_by_the_name_the_log_prints(self) -> None:
        self.sources("T1").write_text('@Suite("Shown name", .serialized) struct Titled {\n    @Test func a() {}\n}\n'
                                      "@Suite(.serialized) struct Plain {\n    @Test func b() {}\n}\n"
                                      "@Suite struct Skipped {\n    @Test func c() {}\n}\n"
                                      "final class Old: XCTestCase {\n    func testD() {}\n}\n"
                                      "struct Lost {\n    @Test func e() {}\n}\n")
        (self.root / "Tests" / "T1" / "Free.swift").write_text('@Test("free") func freeOne() {}\n@Test func freeTwo() {}\n')
        (self.root / "Tests" / "T1" / "Helper.swift").write_text("private actor NoSuite {\n    let a = 1\n}\n\n@MainActor @Test func freeThree() {}\nfunc testHelper() -> Int { 1 }\n")
        (self.root / "Tests" / "T1" / "Bench.swift").write_text("#if CMUX_BENCH && !DEBUG\n#if canImport(Darwin)\n#endif\nstruct Bench {\n    @Test func f() {}\n}\n#endif\n")
        (self.root / "Tests" / "T2").mkdir()
        planned = shards.plan(self.root / "Tests", self.root / "Package.swift", "all", 1, measured={})[0]
        log = "\n".join(['◇ Suite "Shown name" started.', "◇ Suite Plain started.", '➜ Suite Skipped skipped: "no screen"',
                         "Test Suite 'Old' started at 2026-12-25 06:00:00.000.", '◇ Test "free" started.',
                         "◇ Test freeTwo() started.", "◇ Test freeThree() started."])
        self.assertEqual(shards.never_ran(dict(planned, ran=sorted(shards.seen(log))), []), ["T1.Lost"])

    def test_a_shard_out_of_time_starts_no_second_run(self) -> None:
        status, ran, printed = self.run_hangs(FAKE_LIMIT="B")
        self.assertEqual((status, ran), (1, ["A", "B"]))
        self.assertNotIn("suite hung", printed)

    CUT = "cut short by the stall rule (swift test exited 143)"

    def test_only_the_suite_of_the_test_that_never_ended_is_left_out(self) -> None:
        # The suite around it is open too. Its other suites and tests run again.
        log = "\n".join(["◇ Suite Done started.", "◇ Test a() started.", "✔ Test a() passed after 0.1 seconds.",
                         "✔ Suite Done passed after 0.1 seconds.", "◇ Suite Outer started.", "◇ Suite Inner started.",
                         "◇ Test b(_:) started.", "◇ Test case passing 1 argument x → 1 to b(_:) started.",
                         "✔ Test b(_:) with 1 test case passed after 0.1 seconds.", "✔ Suite Inner passed after 0.1 seconds.",
                         "◇ Suite Stuck started.", "◇ Test c() started.", self.CUT])
        rest, how, lost = shards.after_cut({"name": "shard 1", "filter": "x", "tests": 9}, log)
        self.assertEqual((how, lost), ("hung", ["Stuck"]))
        skipped = [i for i in ("T.Done/a()", "T.Outer/Inner/b(_:)", "T.Outer/Stuck/c()", "T.Outer/d()", "T.StuckToo/e()")
                   if re.search(rest["skip"][-1], i)]
        self.assertEqual(skipped, ["T.Done/a()", "T.Outer/Inner/b(_:)", "T.Outer/Stuck/c()"])
        self.assertIsNone(shards.after_cut(rest, log), "a suite left out once already is not run a third time")

    def test_a_suite_name_two_targets_share_is_never_dropped_silently(self) -> None:
        # The log names no target. A finished one runs again; a hung one is named with both targets.
        twice = {"name": "shard 1", "filter": "x", "tests": 9, "twice": {"Same": ["T1", "T2"]}}
        ended = f"◇ Suite Same started.\n✔ Suite Same passed after 0.1 seconds.\n◇ Suite B started.\n◇ Test b() started.\n{self.CUT}"
        self.assertNotIn("Same", shards.after_cut(twice, ended)[0]["skip"][-1])
        for target in ("T1", "T2"):
            (self.sources(target)).write_text("@Suite struct Same {\n    @Test func a() {}\n}\n")
        planned = shards.plan(self.root / "Tests", self.root / "Package.swift", "all", 1, measured={})
        self.assertEqual(planned[0]["twice"], {"Same": ["T1", "T2"]})

    def sources(self, target: str) -> Path:
        if not hasattr(self, "root"):
            self.root = Path(tempfile.mkdtemp())
            (self.root / "Package.swift").write_text('.testTarget(name: "T1"), .testTarget(name: "T2")')
        (self.root / "Tests" / target).mkdir(parents=True)
        return self.root / "Tests" / target / "Same.swift"

    def test_a_cut_run_that_names_no_open_suite_is_not_run_again(self) -> None:
        cut = "cut short by the stall rule (swift test exited 143)"
        shard = {"name": "shard 1", "filter": "x", "tests": 1}
        self.assertIsNone(shards.after_cut(shard, f"◇ Suite A started.\n✘ Suite A failed after 1.0 seconds with 1 issue.\n{cut}"))
        self.assertIsNone(shards.after_cut(shard, f'◇ Suite "a shown name" started.\n{cut}'))


class Width(unittest.TestCase):
    def test_width_comes_from_the_runners_cores_and_memory(self) -> None:
        self.assertEqual(shards.width(14, 64), 3)  # cores bound it: a quarter, not half (run 40874507839)
        self.assertEqual(shards.width(16, 8), 2)  # memory bounds it
        self.assertEqual(shards.width(1, 2), 1)
        self.assertEqual(shards.width(10, 64, "2"), 2)


class Route(unittest.TestCase):
    def test_a_change_to_either_script_runs_every_swift_target(self) -> None:
        route = load("cmux_next_route_for_shards", ROOT / "scripts" / "ci" / "cmux_next_route.py")
        for path in ("scripts/cmux-next/swift-test-shards.py", "scripts/cmux-next/main-thread-heavy-suites.py"):
            with self.subTest(path=path):
                self.assertIn(path, route.FULL_INPUTS)


class Workflow(unittest.TestCase):
    def test_the_broad_pass_runs_the_shards(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-test"]["steps"]
        broad = next(s for s in steps if s.get("name", "").startswith("Run package tests (changed suites first"))
        self.assertIn("swift-test-shards.py run", step_run(broad))
        self.assertIn('--targets "$SWIFT_TARGETS"', step_run(broad))
        self.assertIn("--exclude CmuxNextControlTests", step_run(broad))
        self.assertNotIn("swift-test-with-hang-sampler.sh --skip-build ${filter", step_run(broad))

    def test_the_spilled_shards_run_in_the_next_step_after_a_red_broad_pass_too(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-test"]["steps"]
        names = [s.get("name", "") for s in steps]
        broad = next(i for i, n in enumerate(names) if n.startswith("Run package tests (changed suites first"))
        spill = steps[broad + 1]
        self.assertEqual(steps[broad]["id"], "broad-tests")
        self.assertIn('--spill "$RUNNER_TEMP/cmux-next-spilled-shards.json"', step_run(steps[broad]))
        self.assertIn('spilled --from "$RUNNER_TEMP/cmux-next-spilled-shards.json"', spill["run"])
        self.assertIn("steps.broad-tests.outcome == 'failure'", spill["if"])

    def test_every_shard_sees_the_same_tree_the_broad_pass_started_with(self) -> None:
        # Run 40932106119: shards that started after a CmuxNextDaemonTests suite fetched the same-tree cmux-tui ran
        # live-daemon suites the base's one process skipped. The tree is resolved once, after the changed-suites
        # pass, and only the broad pass gets it (the changed-suites pass keeps its own lookup and fetch).
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-test"]["steps"]
        broad = next(s for s in steps if s.get("name", "").startswith("Run package tests (changed suites first"))
        self.assertNotIn("CMUX_NEXT_TUI_TREE_PATH", broad.get("env", {}))
        run = step_run(broad)
        resolve = run.index('tree_path="$(../../../scripts/cmux-next/pin-cmux-tui.sh path')
        self.assertLess(run.index("SWIFT_PRIORITY_FILTER\" ]]; then"), resolve)
        self.assertLess(resolve, run.index('CMUX_NEXT_TUI_TREE_PATH="$tree_path" python3 ../../../scripts/cmux-next/swift-test-shards.py run'))
        self.assertIn("tree_path=/dev/null/no-same-tree-here", run)
        # Every live-daemon helper reads a set path that is no binary as none, without looking again.
        tests = ROOT / "Packages" / "macOS" / "CmuxNext" / "Tests"
        for helper in ("CmuxNextAppTests/FirstLaunchTests.swift",
                       "CmuxNextDaemonTests/IntegrationTests.swift"):
            with self.subTest(helper=helper):
                self.assertRegex((tests / helper).read_text(),
                                 r"\? URL\(fileURLWithPath: (?:path|resolved)\) : nil")


class SignalPolicy(unittest.TestCase):
    def test_the_sigpipe_handler_calls_only_async_signal_safe_functions(self) -> None:
        # A stack print (backtrace, backtrace_symbols_fd) in a signal handler can take a lock the interrupted
        # thread holds and deadlock the test process.
        source = (PACKAGE / "Tests" / "Support" / "CmuxNextTestExitTrace" / "CmuxNextTestSignalPolicy.c").read_text()
        body = re.search(r"static void sigpipe_caught\(int signal\) \{\n(.*?)\n\}", source, re.S).group(1)
        body = re.sub(r'"(?:[^"\\]|\\.)*"', '""', body)
        calls = set(re.findall(r"\b([A-Za-z_]\w*)\s*\(", body)) - {"if", "sizeof", "void"}
        self.assertLessEqual(calls, {"write", "atomic_fetch_add"})


if __name__ == "__main__":
    unittest.main()
