#!/usr/bin/env python3
"""Exercise `cmux-next-ios-sim.sh test ui=... profile` without Xcode or a simulator.

Run on Linux: python3 -I tests/test_ios_sim_ui_profile.py
The script's real argument parsing, profile block and UI test block run against fake Apple
tools (xcrun simctl/xctrace, xcodebuild, pgrep, ditto); the summarizer
(scripts/ci/ios_sim_time_profile.py) runs on an export shaped like xctrace's, ids and refs
included. The assertions cover calls and retained evidence.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
SUMMARIZER = ROOT / "scripts/ci/ios_sim_time_profile.py"
SIMULATOR = "ui-profile-test-simulator"

# Two launches of the app (pids 101 and 202, as a UI test relaunches it) and a test runner.
# Values appear once with id= and later as ref=, as xctrace export writes them.
TABLE = """<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[9]'><schema name="time-profile"><col><mnemonic>time</mnemonic><name>Sample Time</name></col></schema>
<row><sample-time id="1" fmt="00:00.001">1000000</sample-time><thread id="2" fmt="Main Thread 0x1 (CmuxMobileApp, pid: 101)"><tid id="3" fmt="0x1">1</tid><process id="4" fmt="CmuxMobileApp (101)"><pid id="5" fmt="101">101</pid></process></thread><core id="6" fmt="CPU 0">0</core><thread-state id="7" fmt="Running">Running</thread-state><weight id="8" fmt="1.00 ms">1000000</weight><backtrace id="9"><frame id="10" name="ListLayout.measure" addr="0x10"><binary id="11" name="CmuxMobileApp"/></frame><frame id="12" name="ListView.body.getter" addr="0x20"><binary ref="11"/></frame><frame id="13" name="main" addr="0x30"><binary ref="11"/></frame></backtrace></row>
<row><sample-time id="14" fmt="00:00.002">2000000</sample-time><thread ref="2"/><core ref="6"/><thread-state ref="7"/><weight ref="8"/><backtrace ref="9"/></row>
<row><sample-time id="15" fmt="00:00.003">3000000</sample-time><thread id="16" fmt="Main Thread 0x2 (CmuxMobileApp, pid: 202)"><tid id="17" fmt="0x2">2</tid><process id="18" fmt="CmuxMobileApp (202)"><pid id="19" fmt="202">202</pid></process></thread><core ref="6"/><thread-state ref="7"/><weight id="20" fmt="2.00 ms">2000000</weight><backtrace id="21"><frame id="22" name="JSONDecoder.decode" addr="0x40"><binary ref="11"/></frame><frame ref="12"/><frame ref="13"/></backtrace></row>
<row><sample-time id="23" fmt="00:00.004">4000000</sample-time><thread id="24" fmt="Thread 0x3 (CmuxMobileApp, pid: 202)"><tid id="25" fmt="0x3">3</tid><process ref="18"/></thread><core ref="6"/><thread-state ref="7"/><weight ref="8"/><backtrace id="26"><frame id="27" name="worker_loop" addr="0x50"><binary ref="11"/></frame></backtrace></row>
<row><sample-time id="28" fmt="00:00.005">5000000</sample-time><thread id="29" fmt="Main Thread 0x4 (CmuxMobileAppUITests-Runner, pid: 303)"><tid id="30" fmt="0x4">4</tid><process id="31" fmt="CmuxMobileAppUITests-Runner (303)"><pid id="32" fmt="303">303</pid></process></thread><core ref="6"/><thread-state ref="7"/><weight ref="8"/><sentinel/></row>
</node></trace-query-result>
"""

FAKE_TOOL = r'''#!/usr/bin/env python3
import json, os, pathlib, signal, sys, time, zipfile
tool = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ["CALLS"], "a", encoding="utf-8") as log:
    log.write(json.dumps({"tool": tool, "args": args}) + "\n")
notices = pathlib.Path(os.environ["NOTICES"])

if tool == "pgrep":
    # The app's process: there from the UI test run's start (the app launch), unless PGREP=none.
    assert args[:2] == ["-n", "-f"], args
    if os.environ.get("PGREP") == "none" or not (notices / "app-launched").exists():
        sys.exit(1)
    print("4242")
elif tool == "xcodebuild" and args[0] == "build-for-testing":
    print("fake build")
    sys.exit(int(os.environ.get("BUILD_STATUS", "0")))
elif tool == "xcodebuild":
    pathlib.Path(args[args.index("-resultBundlePath") + 1]).mkdir()
    (notices / "app-launched").write_text("")
    # The run lasts until the recorder attached to the app is in its final state (up to 5 s).
    for _ in range(100):
        if (notices / "recorder-settled").exists():
            break
        time.sleep(0.05)
    time.sleep(0.2)
    print("fake UI tests ran")
    sys.exit(int(os.environ.get("UI_STATUS", "0")))
elif tool == "ditto":
    src, dst = map(pathlib.Path, args[-2:])
    with zipfile.ZipFile(dst, "w") as z:
        for path in src.rglob("*"):
            z.write(path, path.relative_to(src.parent))
elif tool == "xcrun" and args[:2] == ["xctrace", "record"]:
    # XCTRACE: ok, exits (fails at once), never-starts (no started line, deaf to SIGINT),
    # stuck-save (saves only RunIssues.storedata, as c80f7e85 and 0b372df5).
    mode = os.environ.get("XCTRACE", "ok")
    print("Starting recording with the Time Profiler template. Attaching to process 4242.", flush=True)
    settled = notices / "recorder-settled"
    if mode == "exits":
        print("Cannot start", file=sys.stderr)
        settled.write_text("")
        sys.exit(1)
    trace = pathlib.Path(args[args.index("--output") + 1])
    if mode == "never-starts":
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        settled.write_text("")
        while True:
            time.sleep(0.05)
    def stop(*_):
        (trace / "Trace1.run").mkdir(parents=True)
        (trace / "Trace1.run/RunIssues.storedata").write_text("issues")
        if mode != "stuck-save":
            (trace / "fixture").write_text("trace")
        print("Output file saved as: " + str(trace))
        print("Timeline modification failed -- dylibs overlap by 0x10:")
        print("    0x1-0x2 [0x1] (1-2) /Library/Developer/CoreSimulator/UIKitCore")
        sys.exit(0)
    signal.signal(signal.SIGINT, stop)
    print("Ctrl-C to stop the recording", flush=True)
    settled.write_text("")
    while True:
        time.sleep(0.05)
elif tool == "xcrun" and args[:2] == ["xctrace", "export"]:
    trace = pathlib.Path(args[args.index("--input") + 1])
    output = pathlib.Path(args[args.index("--output") + 1])
    if not (trace / "fixture").exists():
        print("Export failed: Document Missing Template Error", file=sys.stderr)
        sys.exit(10)
    if "--toc" in args:
        schema = os.environ.get("TOC_SCHEMA", "time-profile")
        output.write_text(f'<trace-toc><run number="1"><data><table schema="{schema}"/></data></run></trace-toc>')
    else:
        assert args[args.index("--xpath") + 1] == '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]', args
        output.write_text(os.environ.get("TABLE_TEXT") or os.environ["TABLE"])
elif tool == "xcrun" and args[0] == "simctl":
    if args[1] == "create":
        print("ui-profile-test-simulator")
    elif args[1] in ("boot", "bootstatus", "shutdown", "delete"):
        pass
    elif args[1] == "ui" and args[3] == "appearance":
        # sim_boot_appearance's prime: what the device shows, kept per run; light until changed.
        look = pathlib.Path(os.environ["NOTICES"]) / "appearance"
        if len(args) > 4:
            look.write_text(args[4])
        else:
            print(look.read_text() if look.exists() else "light")
    elif args[1] == "spawn" and args[3:5] == ["defaults", "write"]:
        (pathlib.Path(os.environ["NOTICES"]) / "keyboard-intro").write_text("1")
    elif args[1] == "spawn" and args[3:5] == ["defaults", "read"]:
        intro = pathlib.Path(os.environ["NOTICES"]) / "keyboard-intro"
        print(intro.read_text() if intro.exists() else "0")
    elif args[1] == "io" and args[3] == "recordVideo":
        signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
        pathlib.Path(args[-1]).write_bytes(b"mp4")
        while True:
            time.sleep(0.05)
    else:
        sys.exit("unexpected simctl: " + repr(args))
else:
    sys.exit("unexpected tool: " + tool + " " + repr(args))
'''


class SummarizerTests(unittest.TestCase):
    def test_refs_resolve_and_launches_group_by_process(self):
        with tempfile.TemporaryDirectory() as tmp:
            table = Path(tmp) / "table.xml"
            table.write_text(TABLE)
            md, js = Path(tmp) / "s.md", Path(tmp) / "s.json"
            run = subprocess.run([sys.executable, "-I", str(SUMMARIZER), str(table), "--markdown", str(md), "--json", str(js)],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run.returncode, 0, run.stderr)
            summary = json.loads(js.read_text())
            self.assertEqual(summary["rows"], 5)
            app = summary["processes"][0]
            self.assertEqual(app["process"], "CmuxMobileApp")
            self.assertEqual(app["pids"], ["101", "202"])
            self.assertEqual(app["samples"], 4)
            self.assertEqual(app["cpu_ms"], 5.0)
            self.assertEqual(app["main_thread_samples"], 3)
            self.assertEqual(app["main_thread_ms"], 4.0)
            self.assertEqual(app["main_thread_self"], [{"symbol": "JSONDecoder.decode", "ms": 2.0},
                                                       {"symbol": "ListLayout.measure", "ms": 2.0}])
            total = {r["symbol"]: r["ms"] for r in app["main_thread_total"]}
            self.assertEqual(total, {"main": 4.0, "ListView.body.getter": 4.0, "JSONDecoder.decode": 2.0,
                                     "ListLayout.measure": 2.0})
            self.assertNotIn("worker_loop", total)
            runner = summary["processes"][1]
            self.assertEqual((runner["process"], runner["main_thread_samples"], runner["main_thread_self"]),
                             ("CmuxMobileAppUITests-Runner", 1, []))
            self.assertIn("## CmuxMobileApp: main thread, 4.0 ms", md.read_text())
            self.assertIn("CmuxMobileApp: main thread 4.0 ms of 5.0 ms CPU; top self JSONDecoder.decode 2.0 ms", run.stdout)

    def test_an_empty_table_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            table = Path(tmp) / "table.xml"
            table.write_text("<trace-query-result><node/></trace-query-result>")
            run = subprocess.run([sys.executable, "-I", str(SUMMARIZER), str(table), "--markdown", f"{tmp}/m", "--json", f"{tmp}/j"],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run.returncode, 1)


class ProfileRouteTests(unittest.TestCase):
    def run_route(self, *args, timeout=60, **env):
        temporary = tempfile.TemporaryDirectory(prefix="cmux-ui-profile-route-")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        out, work, binaries, notices = root / "artifacts", root / "work", root / "bin", root / "notices"
        for path in (out, work, binaries, notices):
            path.mkdir(parents=True)
        # The checkout's own scripts (the time profile summary, the filter and launch checks the block runs after
        # the tests, the stale-module retry), read in place: a helper the block gains needs no copy here.
        (root / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
        # The libs the boot helpers source, from beside route.sh as the script sources them from beside itself.
        (root / "lib").mkdir()
        for lib in SCRIPT.parent.glob("lib/ios-sim-*.sh"):
            (root / "lib" / lib.name).write_text(lib.read_text())
        for name in ("xcodebuild", "xcrun", "pgrep", "ditto"):
            tool = binaries / name
            tool.write_text(FAKE_TOOL)
            tool.chmod(0o755)
        script = SCRIPT.read_text()
        # The real selection parsing, then the real profile and UI test blocks.
        parse = script[script.index("# test's optional selection"):script.index("run_kit=1")]
        start = script.index("# --- UI test profile")
        end = script.index("# --- Chief layout benchmark", start)
        harness = root / "route.sh"
        harness.write_text(
            'set -euo pipefail\n'
            'mode=test; work="$WORK"; out="$OUT"; summary="$out/SUMMARY.md"\n'
            'device_type="test-device"; runtime="test-runtime"\n'
            # What the script sets before this block on a local run: no reducemotion=1, no ux-parity base, an
            # iPhone (no iPad family override), no UI prebuild beside a Demo build and no products from another host.
            'reduce_motion=0; parity_base=""; base_app=""; family_settings=(); ui_prebuild_status=""; ui_xctestrun=""\n'
            'dd_root="$WORK/dd"; bundle_id="dev.cmux.test"; root="$PWD"\n'
            'note() { printf "%s\\n" "$*" | tee -a "$summary"; }\n'
            # keep_test_logs BASE BUNDLE NAME: the tests tree a run that passed leaves, one case per -only-testing item,
            # as xcresulttool writes it, for the filter check after the run (ios_sim_test_filter.py).
            'keep_test_logs() {\n'
            '  [[ -d "$2" ]] || return 0\n'
            '  python3 -I -c \'import json, sys\n'
            'suites = [s.split("/")[-1] for s in sys.argv[2:]]\n'
            'kids = [{"nodeType": "Test Suite", "name": s, "children": [{"nodeType": "Test Case", "name": "test()", "result": "Passed"}]} for s in suites]\n'
            'json.dump({"testNodes": [{"nodeType": "UI test bundle", "name": "CmuxMobileAppUITests", "children": kids}]}, open(sys.argv[1], "w"))\n'
            '\' "$out/$3-tests.json" ${ui_suites[@]+"${ui_suites[@]}"}\n'
            '}\n'
            # The script's own sim_create (stock here: no worker helper in the env) and the boot helpers after it
            # (sim_boot_and_wait, sim_boot_reduce_motion, sim_boot_appearance and the libs they source): the UI
            # block calls them, and without them every run here ended "sim_boot_appearance: command not found"
            # from #74404 (2026-12-04) on.
            + script[script.index("# sim_create NAME"):script.index("\n# xcodegen: a pinned release")] + "\n"
            # The compilation cache settings the UI block asks for (off here: CMUX_IOS_SIM_COMPILATION_CACHE=0).
            + script[script.index("ios_sim_compilation_cache_settings() {"):script.index("# ios_sim_dd_guard DIR")]
            # The UI build helper (stale-module retry) and the step log's compile group, which the block calls.
            + script[script.index("ui_build_for_testing() {"):script.index("\n", script.index("compile_close() {")) + 1]
            + parse + script[start:end]
            + 'if [[ "${ui_status:-0}" -ne 0 ]]; then exit "$ui_status"; fi\n'
            + script[script.index('if [[ "${profile_status:-0}"'):].split("\n", 1)[0] + "\n"
        )
        calls = root / "calls.jsonl"
        process = subprocess.run(
            ["bash", str(harness), "test", *args], cwd=root, text=True, capture_output=True, timeout=timeout,
            env={**os.environ, "PATH": f"{binaries}{os.pathsep}{os.environ['PATH']}", "CALLS": str(calls),
                 "NOTICES": str(notices), "TABLE": TABLE, "WORK": str(work), "OUT": str(out),
                 "CMUX_CI_STEP_KEY": "route-test", "CMUX_XCTRACE_KERNEL": "1", "CMUX_IOS_SIM_COMPILATION_CACHE": "0", "CMUX_IOS_SIM_BOOT_LOCK_DIR": str(root / "boot.d"), **env}, stdin=subprocess.DEVNULL
        )
        recorded = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        return process, recorded, out, work

    def records(self, calls):
        return [c["args"] for c in calls if c["tool"] == "xcrun" and c["args"][:2] == ["xctrace", "record"]]

    def test_profile_records_the_ui_run_on_the_host_and_keeps_the_summary(self):
        process, calls, out, work = self.run_route("ui=PairingFlowUITests", "profile")
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        tools = [(c["tool"], c["args"][:2]) for c in calls]
        boot = tools.index(("xcrun", ["simctl", "boot"]))
        record = tools.index(("xcrun", ["xctrace", "record"]))
        builds = [(i, c["args"][0]) for i, c in enumerate(calls) if c["tool"] == "xcodebuild"]
        # Built before the recording starts, so the profile holds the tests and not the compiler.
        self.assertEqual([action for _, action in builds], ["build-for-testing", "test-without-building"])
        self.assertLess(boot, record)
        # The device is booted and primed (appearance, keyboard intro) before the recording, by the script's helper.
        prime = [i for i, c in enumerate(calls) if c["tool"] == "xcrun" and c["args"][:2] == ["simctl", "ui"]]
        self.assertTrue(prime and boot < prime[0] and prime[-1] < record, calls)
        self.assertLess(builds[0][0], record)
        # Attached once the test run has launched the app, never before.
        self.assertLess(builds[1][0], record)
        [args] = self.records(calls)
        # The instrument alone, on the host: the template's os_log stop and --device both hang.
        self.assertNotIn("--device", args)
        self.assertNotIn("--template", args)
        self.assertEqual(args[args.index("--instrument") + 1], "Time Profiler")
        # The app alone: every host process for 100 s was 1.4 GB that did not save in 800 s (b9de5b4d).
        self.assertNotIn("--all-processes", args)
        self.assertEqual(args[args.index("--attach") + 1], "4242")
        [pattern] = {c["args"][2] for c in calls if c["tool"] == "pgrep"}
        self.assertIn("/" + SIMULATOR + "/", pattern)
        self.assertIn("CmuxMobileApp[.]app/CmuxMobileApp", pattern)
        summary = json.loads((out / "ui-profile-summary.json").read_text())
        self.assertEqual(summary["processes"][0]["process"], "CmuxMobileApp")
        self.assertTrue((out / "ui-profile-summary.md").is_file())
        self.assertIn('schema="time-profile"', (out / "ui-profile-toc.xml").read_text())
        log = (out / "ui-profile.log").read_text()
        self.assertIn("Output file saved as", log)
        self.assertNotIn("dylibs overlap", log)
        self.assertNotIn("0x1-0x2", log)
        with zipfile.ZipFile(out / "ui-profile.trace.zip") as z:
            self.assertIn("ui-profile.trace/fixture", z.namelist())
        text = (out / "SUMMARY.md").read_text()
        self.assertIn("waiting for the app's launch (Time Profiler, attached to the app)", text)
        self.assertIn("UI test profile: saved in", text)
        self.assertIn("5 samples", text)
        self.assertIn("CmuxMobileApp: main thread 4.0 ms", text)
        self.assertIn("ui-profile.trace.zip", text)
        self.assertIn("- appearance (UI test simulator): primed for XCUIDevice.appearance, simctl reads light", text)
        self.assertIn("- keyboard (UI test simulator): slide-to-type intro marked shown", text)
        self.assertNotIn("FAILED", text)
        self.assertFalse((work / "ui-profile.trace").exists())
        self.assertIn(["simctl", "delete", SIMULATOR], [c["args"] for c in calls if c["tool"] == "xcrun"])

    def test_profile_and_video_together(self):
        process, calls, out, _ = self.run_route("ui=A", "video", "profile")
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        self.assertEqual([c["args"][:2] for c in calls if c["args"][:2] == ["simctl", "boot"]], [["simctl", "boot"]])
        self.assertTrue((out / "ui-video.mp4").is_file())
        self.assertTrue((out / "ui-profile-summary.json").is_file())

    def test_an_app_that_never_launches_fails_the_step_and_records_nothing(self):
        process, calls, out, _ = self.run_route("ui=A", "profile", PGREP="none", timeout=60)
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        self.assertEqual(self.records(calls), [])
        text = (out / "SUMMARY.md").read_text()
        self.assertIn("UI test profile: FAILED, the app never launched, nothing was recorded", text)
        self.assertIn("UI tests", text)
        self.assertFalse((out / "ui-profile-summary.json").exists())

    def test_a_recording_that_never_starts_is_stopped_and_fails_the_step(self):
        # The recorder really ignores SIGINT; it is stopped with TERM at once, not waited on.
        process, calls, out, _ = self.run_route("ui=A", "profile", XCTRACE="never-starts", timeout=60)
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        self.assertTrue(any(c["tool"] == "xcodebuild" for c in calls))
        text = (out / "SUMMARY.md").read_text()
        self.assertIn("UI test profile: FAILED, xctrace did not start recording the app", text)
        self.assertIn("attaching", (out / "ui-profile.log").read_text())
        self.assertIn("UI tests", text)
        self.assertFalse((out / "ui-profile-summary.json").exists())

    def test_an_xctrace_that_exits_fails_the_step(self):
        process, _, out, _ = self.run_route("ui=A", "profile", XCTRACE="exits")
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        self.assertIn("FAILED, xctrace did not start recording the app", (out / "SUMMARY.md").read_text())
        self.assertIn("Cannot start", (out / "ui-profile.log").read_text())

    def test_a_trace_without_samples_fails_loudly_and_keeps_the_evidence(self):
        # As c80f7e85 and 0b372df5 (2026-11-14): the bundle held only RunIssues.storedata.
        process, _, out, _ = self.run_route("ui=A", "profile", XCTRACE="stuck-save")
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        text = (out / "SUMMARY.md").read_text()
        self.assertIn("UI test profile: FAILED, the trace has no time-profile table", text)
        self.assertIn("Document Missing Template Error", (out / "ui-profile.log").read_text())
        self.assertTrue((out / "ui-profile.trace.zip").is_file())

    def test_a_toc_without_the_table_fails(self):
        process, _, out, _ = self.run_route("ui=A", "profile", TOC_SCHEMA="kdebug")
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        self.assertIn("no time-profile table", (out / "SUMMARY.md").read_text())
        self.assertTrue((out / "ui-profile-toc.xml").is_file())

    def test_a_table_with_no_rows_fails(self):
        process, _, out, _ = self.run_route("ui=A", "profile",
                                            TABLE_TEXT="<trace-query-result><node/></trace-query-result>")
        self.assertEqual(process.returncode, 1, process.stdout + process.stderr)
        self.assertIn("FAILED, the time-profile table has no samples", (out / "SUMMARY.md").read_text())

    def test_a_ui_build_failure_records_nothing_and_fails(self):
        process, calls, out, _ = self.run_route("ui=A", "profile", BUILD_STATUS="65")
        self.assertEqual(process.returncode, 65, process.stdout + process.stderr)
        self.assertEqual(self.records(calls), [])
        self.assertEqual([c["args"][0] for c in calls if c["tool"] == "xcodebuild"], ["build-for-testing"])
        self.assertIn("FAILED, the UI tests did not build", (out / "SUMMARY.md").read_text())

    def test_without_profile_the_ui_run_is_one_xcodebuild_test(self):
        process, calls, _, _ = self.run_route("ui=A")
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        self.assertEqual([c["args"][0] for c in calls if c["tool"] == "xcodebuild"], ["test"])

    def test_a_failing_ui_run_still_keeps_the_profile(self):
        process, _, out, _ = self.run_route("ui=A", "profile", UI_STATUS="65")
        self.assertEqual(process.returncode, 65, process.stdout + process.stderr)
        self.assertIn("exit 65", (out / "SUMMARY.md").read_text())
        self.assertTrue((out / "ui-profile-summary.json").is_file())

    def test_profile_without_ui_is_refused_before_any_work(self):
        process, calls, _, _ = self.run_route("only=A/B", "profile")
        self.assertEqual(process.returncode, 2)
        self.assertIn("give it ui=", process.stderr)
        self.assertEqual(calls, [])

    def test_without_profile_nothing_is_recorded(self):
        process, calls, out, _ = self.run_route("ui=A", "video")
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        self.assertEqual(self.records(calls), [])
        self.assertFalse(any(c["tool"] == "pgrep" for c in calls))
        self.assertFalse((out / "ui-profile-summary.json").exists())


if __name__ == "__main__":
    unittest.main()
