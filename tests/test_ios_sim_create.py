"""cmux-next-ios-sim.sh's sim_create: every simulator the step makes goes through it (hermetic).

On a build fleet worker that offers $CMUX_CI_SIM_CREATE (hq build-fleet/cmd/worker/sim_slim.go) the
worker makes the simulator, slim when the step declared its simulator features and the worker slims;
everywhere else it is the stock `simctl create` the step always ran.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest
import multiprocessing
import sys
import threading

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-ios-sim.sh"

FAKE = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["CALLS"], "a") as f:
    f.write(json.dumps({"tool": os.path.basename(sys.argv[0]), "args": sys.argv[1:]}) + "\n")
print("AAAAAAAA-0000-0000-0000-000000000001")
'''


def sim_create_block():
    script = SCRIPT.read_text()
    start = script.index("# sim_create NAME DEVICE_TYPE RUNTIME [SET]")
    return script[start:script.index("# --- end sim_create", start)]


class SimCreateTests(unittest.TestCase):
    def run_create(self, *args, helper=True):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-sim-create-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        binaries = root / "bin"
        binaries.mkdir()
        for name in ("xcrun", "cmux-ci-sim-create"):
            tool = binaries / name
            tool.write_text(FAKE)
            tool.chmod(0o755)
        calls = root / "calls.jsonl"
        harness = root / "create.sh"
        harness.write_text("set -euo pipefail\n" + sim_create_block() + '\nudid="$(sim_create "$@")"\necho "$udid"\n')
        env = {**os.environ, "PATH": f"{binaries}{os.pathsep}{os.environ['PATH']}", "CALLS": str(calls)}
        env.pop("CMUX_CI_SIM_CREATE", None)
        if helper:
            env["CMUX_CI_SIM_CREATE"] = str(binaries / "cmux-ci-sim-create")
        run = subprocess.run(["bash", str(harness), *args], env=env, text=True, capture_output=True, timeout=20)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "AAAAAAAA-0000-0000-0000-000000000001")
        return [json.loads(line) for line in calls.read_text().splitlines()]

    def test_the_worker_helper_makes_it_with_the_set(self):
        calls = self.run_create("cmux-next-ios-sim", "iPhone-17", "iOS-26-5", "/work/sims")
        self.assertEqual(calls, [{"tool": "cmux-ci-sim-create", "args": ["cmux-next-ios-sim", "iPhone-17", "iOS-26-5", "/work/sims"]}])

    def test_the_worker_helper_without_a_set_is_the_default_set(self):
        calls = self.run_create("cmux-next-ios-sim-test-k", "iPhone-17", "iOS-26-5")
        self.assertEqual(calls, [{"tool": "cmux-ci-sim-create", "args": ["cmux-next-ios-sim-test-k", "iPhone-17", "iOS-26-5"]}])

    def test_without_the_helper_it_is_the_stock_simctl_create(self):
        self.assertEqual(self.run_create("n", "t", "r", "/work/sims", helper=False),
                         [{"tool": "xcrun", "args": ["simctl", "--set", "/work/sims", "create", "n", "t", "r"]}])
        self.assertEqual(self.run_create("n", "t", "r", helper=False),
                         [{"tool": "xcrun", "args": ["simctl", "create", "n", "t", "r"]}])

    def run_flaky(self, failures, *args):
        """sim_create with a stock simctl whose first FAILURES creates fail as CoreSimulator's stuck
        creation does, leaving a device of that name behind (and one of another name, never touched)."""
        tmp = tempfile.TemporaryDirectory(prefix="cmux-sim-create-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        binaries = root / "bin"
        binaries.mkdir()
        (binaries / "xcrun").write_text(r'''#!/usr/bin/env python3
import json, os, sys
calls = os.environ["CALLS"]
with open(calls, "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
args = [a for a in sys.argv[1:] if a not in ("simctl",)]
if "--set" in args:
    i = args.index("--set"); del args[i:i + 2]
if args[0] == "create":
    n = sum(1 for line in open(calls) if '"create"' in line)
    if n <= int(os.environ["FAILURES"]):
        print("Device was allocated but was stuck in creation state.", file=sys.stderr)
        sys.exit(1)
    print("AAAAAAAA-0000-0000-0000-000000000001")
elif args[:3] == ["list", "-j", "devices"]:
    print(json.dumps({"devices": {"rt": [{"name": os.environ["NAME"], "udid": "STUCK-1"},
                                          {"name": "another-step", "udid": "OTHER-1"}]}}))
''')
        (binaries / "xcrun").chmod(0o755)
        calls = root / "calls.jsonl"
        harness = root / "create.sh"
        harness.write_text("set -euo pipefail\n" + sim_create_block() + '\nudid="$(sim_create "$@")"\necho "$udid"\n')
        env = {**os.environ, "PATH": f"{binaries}{os.pathsep}{os.environ['PATH']}", "CALLS": str(calls),
               "FAILURES": str(failures), "NAME": args[0]}
        env.pop("CMUX_CI_SIM_CREATE", None)
        run = subprocess.run(["bash", str(harness), *args], env=env, text=True, capture_output=True, timeout=20)
        return run, [json.loads(line) for line in calls.read_text().splitlines()]

    def test_a_stuck_creation_is_deleted_by_its_name_and_tried_again(self):
        run, calls = self.run_flaky(1, "cmux-next-ios-sim", "iPhone-17", "iOS-26-5", "/work/sims")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "AAAAAAAA-0000-0000-0000-000000000001")
        creates = [c for c in calls if "create" in c]
        self.assertEqual(len(creates), 2)
        deletes = [c for c in calls if "delete" in c]
        self.assertEqual(deletes, [["simctl", "--set", "/work/sims", "delete", "STUCK-1"]])

    def test_a_stuck_creation_in_the_default_set_deletes_only_that_name(self):
        run, calls = self.run_flaky(2, "cmux-next-ios-sim-test-k", "iPhone-17", "iOS-26-5")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(len([c for c in calls if "create" in c]), 3)
        self.assertEqual([c for c in calls if "delete" in c], [["simctl", "delete", "STUCK-1"]] * 2)

    def test_three_failed_creations_fail_the_step(self):
        run, calls = self.run_flaky(3, "cmux-next-ios-sim", "iPhone-17", "iOS-26-5", "/work/sims")
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(len([c for c in calls if "create" in c]), 3)
        self.assertIn("could not create cmux-next-ios-sim in 3 attempts", run.stderr)

    def test_runtime_path_missing_restarts_idle_core_simulator_service(self):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-sim-create-runtime-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        binaries = root / "bin"
        binaries.mkdir()
        (binaries / "xcrun").write_text(r'''#!/usr/bin/env python3
import json, os, sys
calls = os.environ["CALLS"]
with open(calls, "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
args = [a for a in sys.argv[1:] if a != "simctl"]
if args[:1] == ["create"]:
    n = sum(1 for line in open(calls) if '"create"' in line)
    if n == 1:
        print("runtime path not found", file=sys.stderr)
        raise SystemExit(1)
    print("AAAAAAAA-0000-0000-0000-000000000001")
''')
        (binaries / "xcrun").chmod(0o755)
        (binaries / "pgrep").write_text("#!/bin/sh\nexit 1\n")
        (binaries / "pgrep").chmod(0o755)
        (binaries / "launchctl").write_text(r'''#!/bin/sh
printf '%s\n' "$*" >>"$LAUNCHCTL_CALLS"
exit 0
''')
        (binaries / "launchctl").chmod(0o755)
        (binaries / "sleep").write_text("#!/bin/sh\nexit 0\n")
        (binaries / "sleep").chmod(0o755)
        calls = root / "calls.jsonl"
        launchctl_calls = root / "launchctl.txt"
        harness = root / "create.sh"
        harness.write_text("set -euo pipefail\n" + sim_create_block() + '\nudid="$(sim_create "$@")"\necho "$udid"\n')
        env = {**os.environ, "PATH": f"{binaries}{os.pathsep}{os.environ['PATH']}",
               "CALLS": str(calls), "LAUNCHCTL_CALLS": str(launchctl_calls)}
        env.pop("CMUX_CI_SIM_CREATE", None)
        run = subprocess.run(["bash", str(harness), "cmux-next-ios-sim", "iPhone-17", "iOS-26-5"],
                             env=env, text=True, capture_output=True, timeout=20)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "AAAAAAAA-0000-0000-0000-000000000001")
        self.assertEqual(json.loads(calls.read_text().splitlines()[0])[:2], ["simctl", "create"])
        self.assertIn("user/", launchctl_calls.read_text())
        self.assertIn("retrying", run.stderr)

    def test_the_steps_iphone_is_made_before_the_build(self):
        script = SCRIPT.read_text()
        self.assertIn("sim_name=cmux-next-ios-sim\n", script)
        made = script.index('udid="$(sim_create "$sim_name" ')
        self.assertLess(made, script.index("# --- Build ---"))
        self.assertLess(script.index("# --- end sim_create"), made)

    def test_every_simulator_the_step_makes_goes_through_sim_create(self):
        script = SCRIPT.read_text()
        outside = script.replace(sim_create_block(), "")
        creates = [line for line in outside.splitlines() if re.search(r"\bsimctl\b.*\bcreate\b", line) and not line.lstrip().startswith("#")]
        self.assertEqual(creates, [])
        self.assertEqual(len(re.findall(r'\$\((?:CMUX_CI_SIM_WARM_OK=1 )?sim_create ', outside)), 4)



    def test_kit_test_udid_opts_into_warm_pool(self):
        script = SCRIPT.read_text()
        self.assertIn(
            'test_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "cmux-next-ios-sim-test-${CMUX_CI_STEP_KEY:-local}" "$device_type" "$runtime")"',
            script,
        )


class LaunchBootOverlapTests(unittest.TestCase):
    def test_launch_boot_starts_before_build_and_joins_before_launch(self):
        src = SCRIPT.read_text(encoding="utf-8")
        created = src.index("udid=\"$(sim_create \"$sim_name\"")
        started = src.index("sim_boot_and_wait --set \"$sims\" \"$udid\" >\"$work/launch-sim-boot.log\" 2>&1 &")
        build = src.index("# --- Build ---")
        joined = src.index("if [[ -n \"${launch_boot_pid:-}\" ]]; then", build)
        launch_install = src.index("simctl install \"$udid\" \"$app\"")
        self.assertLess(created, started)
        self.assertLess(started, build)
        self.assertLess(build, joined)
        self.assertLess(joined, launch_install)

    def test_cleanup_stops_in_flight_launch_boot_before_tearing_down_sims(self):
        src = SCRIPT.read_text(encoding="utf-8")
        cleanup_start = src.index("cleanup() {")
        cleanup_body = src[cleanup_start : src.index("sim_delete_named(", cleanup_start)]
        stop_boot = cleanup_body.index("if [[ -n \"${launch_boot_pid:-}\" ]]; then")
        shutdown_sims = cleanup_body.index("xcrun simctl --set \"$sims\" shutdown all")
        self.assertLess(stop_boot, shutdown_sims)

    def test_settled_launch_screenshot_reuses_settle_png(self):
        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("mv -f \"$settle_png\" \"$out/screens/launch.png\"", src)

    def test_overlap_runtime_and_fallback_behavior(self):
        """Exercise the exact join/fallback/cleanup semantics in bash."""
        with tempfile.TemporaryDirectory(prefix="ios-sim-boot-overlap-") as tmp:
            root = Path(tmp)
            harness = root / "harness.sh"
            harness.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
work="$1"
mode="$2"
sims="$work/sims"
udid="SIM-1234"
calls="$work/calls.log"
sim_boot_and_wait() {
  echo "boot:$*" >> "$calls"
  if [[ "$mode" == fail_once && ! -f "$work/failed-once" ]]; then
    : > "$work/failed-once"
    echo "transient boot error" >&2
    return 1
  fi
  if [[ "$mode" == ok ]]; then
    : > "$work/boot-started"
    i=0
    while [[ ! -f "$work/build-started" ]]; do
      i=$((i + 1))
      (( i < 200 )) || { echo "boot barrier timeout" >&2; return 99; }
      sleep 0.05
    done
  fi
  echo "booted" >> "$calls"
}
launch_boot_pid=""
sim_boot_and_wait --set "$sims" "$udid" >"$work/launch-sim-boot.log" 2>&1 &
launch_boot_pid=$!
# Simulated build running concurrently with boot (deterministic 2-way rendezvous barrier).
if [[ "$mode" == ok ]]; then
  : > "$work/build-started"
  i=0
  while [[ ! -f "$work/boot-started" ]]; do
    i=$((i + 1))
    (( i < 200 )) || { echo "build barrier timeout" >&2; exit 99; }
    sleep 0.05
  done
fi
if [[ -n "${launch_boot_pid:-}" ]]; then
  launch_boot_rc=0
  wait "$launch_boot_pid" || launch_boot_rc=$?
  launch_boot_pid=""
  [[ ! -s "$work/launch-sim-boot.log" ]] || cat "$work/launch-sim-boot.log" >&2
  if [[ $launch_boot_rc -ne 0 ]]; then
    sim_boot_and_wait --set "$sims" "$udid"
  fi
else
  sim_boot_and_wait --set "$sims" "$udid"
fi
""",
                encoding="utf-8",
            )
            r1 = subprocess.run(["bash", str(harness), str(root / "ok"), "ok"], capture_output=True, text=True)
            self.assertNotEqual(r1.returncode, 0)  # ok dir does not exist yet
            (root / "ok").mkdir()
            r1 = subprocess.run(["bash", str(harness), str(root / "ok"), "ok"], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue((root / "ok/boot-started").exists() and (root / "ok/build-started").exists())
            calls_ok = (root / "ok/calls.log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(calls_ok.count(f"boot:--set {root}/ok/sims SIM-1234"), 1)

            (root / "retry").mkdir()
            r2 = subprocess.run(["bash", str(harness), str(root / "retry"), "fail_once"], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("transient boot error", r2.stderr)
            calls_retry = (root / "retry/calls.log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(calls_retry.count(f"boot:--set {root}/retry/sims SIM-1234"), 2)

    def test_fleet_sim_create_overlaps_create_and_boot_with_build(self):
        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("launch_sim_create_once()", src)
        self.assertIn('if [[ -n "${CMUX_CI_SIM_CREATE:-}" && -x "${CMUX_CI_SIM_CREATE}" && "${CMUX_IOS_SIM_PREBOOT_LAUNCH:-1}" != 0 ]]; then', src)
        self.assertIn("printf '%s\\n' \"$udid\" >\"$work/launch-sim-udid\"", src)
        self.assertIn('if [[ -z "$udid" && -s "$work/launch-sim-udid" ]]; then', src)

        with tempfile.TemporaryDirectory(prefix="ios-sim-create-overlap-") as tmp:
            root = Path(tmp)
            harness = root / "harness.sh"
            harness.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
work="$1"
mode="$2"
calls="$work/calls.log"
udid=""
launch_sim_create_once() {
  echo "create" >> "$calls"
  if [[ "$mode" == fail_create && ! -f "$work/failed-create" ]]; then
    : > "$work/failed-create"
    return 1
  fi
  if [[ "$mode" == ok ]]; then
    : > "$work/create-started"
    i=0
    while [[ ! -f "$work/build-started" ]]; do
      i=$((i + 1))
      (( i < 200 )) || { echo "create barrier timeout" >&2; return 99; }
      sleep 0.05
    done
  fi
  udid="FLEET-SIM-9999"
}
sim_boot_and_wait() {
  echo "boot:$*" >> "$calls"
}
launch_boot_pid=""
(
  launch_sim_create_once || exit $?
  printf '%s\n' "$udid" >"$work/launch-sim-udid"
  sim_boot_and_wait --set "$work/sims" "$udid"
) >"$work/launch-sim-boot.log" 2>&1 &
launch_boot_pid=$!
# Simulated build overlapped with fleet CMUX_CI_SIM_CREATE slim+boot (deterministic 2-way barrier).
if [[ "$mode" == ok ]]; then
  : > "$work/build-started"
  i=0
  while [[ ! -f "$work/create-started" ]]; do
    i=$((i + 1))
    (( i < 200 )) || { echo "build barrier timeout" >&2; exit 99; }
    sleep 0.05
  done
fi
launch_boot_rc=0
wait "$launch_boot_pid" || launch_boot_rc=$?
launch_boot_pid=""
if [[ -z "$udid" && -s "$work/launch-sim-udid" ]]; then
  udid="$(cat "$work/launch-sim-udid")"
fi
if [[ -z "$udid" ]]; then
  launch_sim_create_once
  sim_boot_and_wait --set "$work/sims" "$udid"
elif [[ $launch_boot_rc -ne 0 ]]; then
  sim_boot_and_wait --set "$work/sims" "$udid"
fi
echo "UDID=$udid"
""",
                encoding="utf-8",
            )
            (root / "ok").mkdir()
            r1 = subprocess.run(["bash", str(harness), str(root / "ok"), "ok"], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn("UDID=FLEET-SIM-9999", r1.stdout)
            self.assertTrue((root / "ok/create-started").exists() and (root / "ok/build-started").exists())

            (root / "fallback").mkdir()
            r2 = subprocess.run(["bash", str(harness), str(root / "fallback"), "fail_create"], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("UDID=FLEET-SIM-9999", r2.stdout)
            calls = (root / "fallback/calls.log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(calls.count("create"), 2)

    def test_mode_test_captures_app_log_and_shuts_down_launch_sim_before_tests(self):
        src = SCRIPT.read_text(encoding="utf-8")
        early_shutdown = src.index('simctl shutdown "$udid" >/dev/null 2>&1 || true')
        kit_tests = src.index('test_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create ')
        ui_tests = src.index('# --- UI tests (test ui=...)')
        self.assertLess(early_shutdown, kit_tests)
        self.assertLess(early_shutdown, ui_tests)
        self.assertIn('if [[ "${app_log_captured:-0}" -eq 0 ]]; then', src)

    def test_app_zip_overlaps_and_cleans_up_safely(self):
        src = SCRIPT.read_text(encoding="utf-8")
        cleanup_start = src.index("cleanup() {")
        cleanup_body = src[cleanup_start : src.index("sim_delete_named(", cleanup_start)]
        self.assertIn('if [[ -n "${app_zip_pid:-}" ]]; then', cleanup_body)
        start_zip = src.index('ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$app_zip_path" &')
        wait_zip = src.index('wait "$app_zip_pid"', start_zip)
        self.assertLess(start_zip, src.index('simctl install "$udid" "$app"'))
        self.assertLess(src.index('# --- UI tests (test ui=...)'), wait_zip)
        self.assertIn('"$mode" != screen-proof', src)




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
        and os.environ.get('TEST_IOS_SIM_CREATE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()

