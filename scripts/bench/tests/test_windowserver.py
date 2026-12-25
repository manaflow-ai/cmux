from __future__ import annotations

import ast
import copy
import json
import multiprocessing
import os
import plistlib
import subprocess
import threading
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benchlib.registry import load_all  # noqa: E402
from benches.windowserver import BENCH  # noqa: E402
from importlib.util import module_from_spec, spec_from_file_location  # noqa: E402

_spec = spec_from_file_location("windowserver_harness", BENCH_DIR.parent / "cmux-next" / "windowserver-bench.py")
assert _spec and _spec.loader
_harness = module_from_spec(_spec)
_spec.loader.exec_module(_harness)
from bench_launch import account_home, tag_of  # noqa: E402
import windowserver_gpu as gpu_module  # noqa: E402


def context() -> Context:
    return Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "d" * 40}, host_role="fleet",
                   timestamp="2026-11-20T00:00:00Z", args={})


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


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


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class WindowServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is WindowServerTest:
            _ensure_fork_pool()

    def scenario_fixture(self, scenario):
        if scenario in ("idle", "spinner"):
            phases = [("static", "shown")] if scenario == "idle" else [
                (phase, state) for phase in ("static", "loading") for state in ("shown", "parked", "restored")]
            return {"phases": [{"phase": phase, "workspace_state": state, "window_server_cpu_percent": 1.0}
                               for phase, state in phases]}
        cells = {"typing": [("agentpane", phase, "light") for phase in ("idle", "load")],
                 "glass-blur": [("home", "idle", "light/blur-" + mode)
                                for mode in ("none", "frosted", "glass", "glassClear")],
                 "many-panes": [("terminal", "idle", "stress")]}[scenario]
        return {"runs": [{"surface": surface, "phase": phase, "session": session, "keys": 40, "measured": 40,
                          "complete": True, "clear": {"verified": True}, "streams": [1, 2] if phase == "load" else [],
                          "pane": "fg", "stream_successes": {"bg1": 1, "bg2": 2} if phase == "load" else {},
                          "cpu_pct": {"window_server": 1.0}} for surface, phase, session in cells]}

    @_fork_case("WindowServerTest")
    def test_requires_complete_scenario_matrix(self):
        for scenario in _harness.SCENARIOS:
            report = self.scenario_fixture(scenario)
            key = "phases" if scenario in ("idle", "spinner") else "runs"
            rows = report[key]
            self.assertEqual(len(_harness.validate_report(scenario, report, 40)), len(rows))
            for index in range(len(rows)):
                with self.subTest(scenario=scenario, missing=index):
                    partial = copy.deepcopy(report)
                    partial[key].pop(index)
                    with self.assertRaisesRegex(RuntimeError, "coverage"):
                        _harness.validate_report(scenario, partial, 40)
            duplicate = copy.deepcopy(report)
            duplicate[key].append(rows[0])
            with self.assertRaisesRegex(RuntimeError, "coverage"):
                _harness.validate_report(scenario, duplicate, 40)

    @_fork_case("WindowServerTest")
    def test_report_locates_each_blur_launch_csv(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            report = root / "report.json"
            child = self.scenario_fixture("glass-blur")
            paths = ["typing.csv", "launch-b/typing.csv", "launch-c/typing.csv", "launch-d/typing.csv"]
            for row, csv in zip(child["runs"], paths):
                row["probe_csv"] = csv
            argv = ["bench", "--app", "/fake.app", "--out", str(root / "runs"), "--json", str(report),
                    "--scenarios", "glass-blur"]
            with patch.object(sys, "argv", argv), patch.object(
                    _harness, "run_scenario", return_value=_harness.validate_report("glass-blur", child, 40)):
                self.assertEqual(_harness.main(), 0)
            rows = json.loads(report.read_text())["runs"]
            self.assertEqual([row.get("probe_csv") for row in rows],
                             ["runs/round-1/glass-blur/" + csv for csv in paths])

    @_fork_case("WindowServerTest")
    def test_rejects_invalid_rows_and_child_failures(self):
        for field in ("launch_failures", "surface_failures", "failures", "error", "skipped"):
            report = self.scenario_fixture("glass-blur")
            report[field] = ["failure"]
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                _harness.validate_report("glass-blur", report, 40)
        for change in ({"complete": False}, {"error": "lost focus"}, {"skipped": True}, {"measured": 39},
                       {"keys": 39}, {"clear": {"verified": False}}, {"streams": []},
                       {"mode_missing": ["stream"]}, {"cpu_pct": {"window_server": float("nan")}}):
            report = self.scenario_fixture("typing")
            report["runs"][1].update(change)
            with self.subTest(change=change), self.assertRaises(RuntimeError):
                _harness.validate_report("typing", report, 40)
        report = self.scenario_fixture("typing")
        report["runs"][1]["frame_timing"] = {"valid": False, "load_source": "mock_stream"}
        self.assertEqual(_harness.validate_report("typing", report, 40)[1]["frame_timing"],
                         report["runs"][1]["frame_timing"])

    @_fork_case("WindowServerTest")
    def test_typing_needs_two_distinct_successful_background_streams(self):
        for proof in ({}, {"bg1": 2}, {"fg": 1, "bg1": 1}, {"bg1": 1, "bg2": 0},
                      {"bg1": 1, "bg2": True}, {"": 1, "bg1": 1}):
            report = self.scenario_fixture("typing")
            report["runs"][1]["stream_successes"] = proof
            with self.subTest(proof=proof), self.assertRaisesRegex(RuntimeError, "stream"):
                _harness.validate_report("typing", report, 40)

    @_fork_case("WindowServerTest")
    def test_zero_exit_partial_child_is_rejected_in_production(self):
        for scenario in ("glass-blur", "typing", "spinner"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _, report_path = _harness.scenario_command(scenario, "fake.app", root, 20, 5, 40)
                report_path.parent.mkdir(parents=True, exist_ok=True)
                report = self.scenario_fixture(scenario)
                key = "phases" if scenario == "spinner" else "runs"
                report[key].pop()
                report_path.write_text(json.dumps(report))
                process = Mock(stdout=[], wait=Mock(return_value=0))
                with patch.object(_harness.subprocess, "Popen", return_value=process), self.assertRaisesRegex(
                        RuntimeError, "coverage"):
                    _harness.run_scenario(scenario, "fake.app", root, 20, 5, 40)

    def production_functions(self, filename, names, namespace):
        path = BENCH_DIR.parent / "cmux-next" / filename
        tree = ast.parse(path.read_text())
        body = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
        exec(compile(ast.Module(body=body, type_ignores=[]), str(path), "exec"), namespace)
        return namespace

    @_fork_case("WindowServerTest")
    def test_browser_log_uses_app_home_when_shell_home_is_redirected(self):
        # Evaluate only the log path. Running the whole script would launch a tagged app.
        path = BENCH_DIR.parent / "cmux-next/browser-idle-cost-live.py"
        assignment = next(node for node in ast.parse(path.read_text()).body
                          if isinstance(node, ast.Assign) and any(
                              isinstance(target, ast.Name) and target.id == "CEF_LOG" for target in node.targets))
        namespace = {"os": os, "account_home": account_home, "INFO": {"CFBundleIdentifier": "app.dev.bench"}}
        with patch.dict(os.environ, HOME="/isolated"), patch("bench_launch.pwd.getpwuid",
                                                            return_value=SimpleNamespace(pw_dir="/account")):
            exec(compile(ast.Module(body=[assignment], type_ignores=[]), str(path), "exec"), namespace)
        self.assertEqual(namespace["CEF_LOG"], "/account/Library/Application Support/app.dev.bench/Chromium/cef.log")

    @_fork_case("WindowServerTest")
    def test_retained_workspace_cycle_and_invalid_evidence(self) -> None:
        focused = ["source"]
        invalid = [None]

        def rpc(method):
            shown = focused[0] == "source"
            if method == "snapshot.get":
                entries = [{"id": "source", "key": "key-a"}, {"id": "other", "key": "key-b"}]
                if invalid[0] == "missing-key":
                    del entries[1]["key"]
                if invalid[0] == "empty-key":
                    entries[0]["key"] = ""
                if invalid[0] == "duplicate-key":
                    entries[1]["key"] = "key-a"
                if invalid[0] == "duplicate-id":
                    entries.append({"id": "other", "key": "key-c"})
                if invalid[0] == "missing-id":
                    entries.pop()
                focus = "wrong" if invalid[0] == "focus" else focused[0]
                return {"topology": {"focus": {"workspace": focus}, "workspaces": entries}}
            if method == "debug.themes":
                workspaces = [{"workspace": "key-a", "shown": shown}, {"workspace": "key-b", "shown": not shown}]
                if invalid[0] == "evicted":
                    workspaces = workspaces[1:]
                if invalid[0] == "split":
                    return {"windows": [{"window_number": n, "workspaces": [entry]}
                                        for n, entry in enumerate(workspaces, 7)]}
                if invalid[0] == "shown":
                    workspaces[0]["shown"] = not shown
                return {"windows": [{"window_number": 7, "workspaces": workspaces}]}
            self.assertEqual(method, "debug.surfaces")
            status = {"parked_workspaces": 1, "hibernated_workspaces": 0, "workspaces_hibernated_total": 0,
                      "hibernation": {"pressure": "normal", "page_phases": {
                          "front": "mountedVisible" if shown else "mountedHidden", "loading": "mountedHidden"}}}
            if invalid[0] == "hibernated":
                status["workspaces_hibernated_total"] = 1
            if invalid[0] == "missing":
                del status["parked_workspaces"]
            if invalid[0] == "page":
                status["hibernation"]["page_phases"]["front"] = "hibernated"
            if invalid[0] == "pressure":
                status["hibernation"]["pressure"] = "critical"
            if invalid[0] == "loading":
                status["hibernation"]["page_phases"]["loading"] = "mountedVisible"
            return status

        switches = []

        def switch(workspace):
            switches.append(workspace)
            focused[0] = workspace

        namespace = self.production_functions("browser-idle-cost-live.py", {
            "cycle_evidence", "measure_workspace_cycle"}, dict(
                rpc=rpc,
                never_lock=threading.Lock(), never_connections=set(),
                _readable=lambda fds, timeout: fds if invalid[0] == "request" else [],
                switch_workspace=switch, opts=SimpleNamespace(settle_s=0), time=Mock(),
                measure=lambda pid, phase: {"phase": phase}))
        rows = []
        for phase in ("static", "loading"):
            if phase == "loading":
                namespace["never_connections"].add(object())
            rows.extend(namespace["measure_workspace_cycle"](1, phase, "source", "other", "front",
                                                            "loading" if phase == "loading" else None))
        self.assertEqual(switches, ["source", "other", "source"] * 2)
        self.assertEqual([row["workspace_state"] for row in rows], ["shown", "parked", "restored"] * 2)
        evidence = rows[4]["evidence"]["before"]
        self.assertEqual(evidence["focused_workspace"], "other")
        self.assertEqual(evidence["workspace_keys"], {"source": "key-a", "other": "key-b"})
        self.assertEqual(evidence["mounted_workspaces"], {"key-a": False, "key-b": True})
        normalized = _harness.extract_runs("spinner", {"phases": rows})
        self.assertEqual(normalized[4]["visibility"], "parked")
        self.assertEqual(normalized[4]["evidence"], rows[4]["evidence"])
        for problem in ("evicted", "split", "shown", "hibernated", "missing", "page", "request", "focus",
                        "pressure", "loading", "missing-key", "empty-key", "duplicate-key", "duplicate-id", "missing-id"):
            with self.subTest(problem=problem):
                invalid[0] = problem
                with self.assertRaises(RuntimeError):
                    namespace["cycle_evidence"]("source", "source", "other", "front", True, "loading")

    @_fork_case("WindowServerTest")
    def test_scenario_commands_and_material_readback(self) -> None:
        spinner, _ = _harness.scenario_command("spinner", "test.app", Path("out"), 20, 5, 40)
        self.assertIn("--workspace-cycle", spinner)
        idle, _ = _harness.scenario_command("idle", "test.app", Path("out"), 20, 5, 40)
        for command in (idle, spinner):
            self.assertIn("CMUX_NEXT_TEST_WINDOW_SCREEN=0", command)
        glass, _ = _harness.scenario_command("glass-blur", "test.app", Path("out"), 20, 5, 40)
        self.assertEqual(glass[glass.index("--backdrops") + 1], "blur-none,blur-frosted,blur-glass,blur-glassClear")
        path = BENCH_DIR.parent / "cmux-next/typing-frame-bench.py"
        body = [node for node in ast.parse(path.read_text()).body if
                (isinstance(node, ast.Assign) and any(isinstance(target, ast.Name) and target.id == "BACKDROPS"
                                                     for target in node.targets)) or
                (isinstance(node, ast.Expr) and isinstance(node.value, ast.Call) and
                 isinstance(node.value.func, ast.Attribute) and isinstance(node.value.func.value, ast.Name) and
                 node.value.func.value.id == "BACKDROPS")]
        namespace = {}
        exec(compile(ast.Module(body=body, type_ignores=[]), str(path), "exec"), namespace)
        for material in ("none", "frosted", "glass", "glassClear"):
            self.assertEqual(namespace["BACKDROPS"]["blur-" + material],
                             {"background": "none", "backgroundOpacity": 0.85, "backgroundBlur": material})
        backdrop = {"blending": "false", "glassOverlay": "", "glassTint": "#112233ff"}
        namespace = self.production_functions("typing-frame-bench.py", {"backdrop_evidence"}, {
            "rpc": lambda method: {"windows": [{"window_number": 7, "backdrop": backdrop}]}})
        self.assertEqual(namespace["backdrop_evidence"]()[0]["backdrop"], backdrop)
        backdrop["blending"] = "true"
        with self.assertRaises(RuntimeError):
            namespace["backdrop_evidence"]()

    @_fork_case("WindowServerTest")
    def test_app_provenance_hashes_actual_binary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "cmux"}))
            executable = app / "Contents/MacOS/cmux"
            executable.write_bytes(b"before")
            before = _harness.provenance(str(app), "a" * 40)
            executable.write_bytes(b"after")
            after = _harness.provenance(str(app), "b" * 40)
            self.assertNotEqual(before["executable_sha256"], after["executable_sha256"])
            self.assertEqual(before["harness_sha256"], after["harness_sha256"])
            self.assertEqual(after["declared_app_source_sha"], "b" * 40)

    @_fork_case("WindowServerTest")
    def test_wrapper_prepares_ghostty_only_when_building(self) -> None:
        wrapper = BENCH_DIR.parent / "measure/windowserver-cost.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app, output = root / "existing app.app", root / "output"
            app.mkdir()
            (root / "scripts").mkdir()
            # The retry helper imports sibling modules in CI. Keep its import path intact.
            (root / "scripts/ci").symlink_to(BENCH_DIR.parent / "ci", target_is_directory=True)
            for name, source in {
                "git": '''#!/bin/sh
while [ "$1" = -c ]; do shift 2; done
case "$*" in
    "rev-parse --show-toplevel") echo "$FAKE_ROOT" ;;
    "rev-parse HEAD") echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
    "submodule update --init --depth 1 "*)
        shift 5
        if [ "$1" = -- ]; then shift; fi
        for sub in "$@"; do
            echo "$sub" >> attempts
            case "$sub:$FAILURE" in
                ghostty-next:refused) echo "fatal: not our ref" >&2; exit 128 ;;
                ghostty-next:dropped) echo "fatal: early EOF" >&2; exit 128 ;;
            esac
            if [ -z "$FAILURE" ] && [ ! -e "$sub.interrupted" ]; then
                touch "$sub.interrupted"
                echo "fatal: early EOF" >&2
                exit 128
            fi
            mkdir -p "$sub"
        done ;;
    *) exit 1 ;;
esac
''',
                "scripts/reload.sh": '''#!/bin/sh
test -d ghostty && test -d ghostty-next || exit 1
app="$PWD/cmux DEV $2.app"
mkdir "$app"
echo "App path:"
echo "  $app"
''',
                "python3": '''#!/bin/sh
case "$1" in
    *git_fetch_retry.py) retry="$1"; shift; exec "$REAL_PYTHON" -B "$retry" --backoff 0 "$@" ;;
esac
printf "%s\\n" "$@" > "$FAKE_ROOT/args"
printf "{}" > "$FAKE_ROOT/output/report.json"
''',
            }.items():
                path = root / name
                path.write_text(source)
                path.chmod(0o755)
            command = ["bash", str(wrapper), f"--app={app}", f"--out={output}"]
            env = {**os.environ, "FAKE_ROOT": tmp, "REAL_PYTHON": sys.executable, "FAILURE": "",
                   "PATH": tmp + os.pathsep + os.environ["PATH"]}
            rejected = subprocess.run(command, env=env, capture_output=True, text=True)
            self.assertEqual(rejected.returncode, 2)
            accepted = subprocess.run(command + ["--app-source-sha=" + "a" * 40, "--vdisplay=120"],
                                      env=env, capture_output=True, text=True)
            self.assertEqual(accepted.returncode, 0, accepted.stderr)
            args = (root / "args").read_text().splitlines()
            self.assertEqual(args[args.index("--app") + 1], str(app))
            self.assertEqual(args[args.index("--app-source-sha") + 1], "a" * 40)
            self.assertEqual(args[args.index("--vdisplay") + 1], "120")
            self.assertFalse((root / "ghostty-next").exists())
            attempts = root / "attempts"
            self.assertFalse(attempts.exists())
            build = ["bash", str(wrapper), f"--out={output}"]
            for failure, tries in (("refused", 1), ("dropped", 3)):
                with self.subTest(failure=failure):
                    failed = subprocess.run(build, env={**env, "FAILURE": failure}, capture_output=True, text=True)
                    self.assertNotEqual(failed.returncode, 0)
                    self.assertTrue(attempts.is_file(), failed.stderr)
                    self.assertEqual(attempts.read_text().splitlines(), ["ghostty"] + ["ghostty-next"] * tries)
                    self.assertFalse((root / "cmux DEV windowserver887.app").exists())
                    attempts.write_text("")
            built = subprocess.run(build, env=env, capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            self.assertEqual(attempts.read_text().splitlines(), ["ghostty", "ghostty", "ghostty-next", "ghostty-next"])
            args = (root / "args").read_text().splitlines()
            self.assertEqual(tag_of(args[args.index("--app") + 1]), "windowserver887")
            self.assertEqual(args[args.index("--vdisplay") + 1], "0")

    @_fork_case("WindowServerTest")
    def test_pair_wrapper_validates_arms_and_preserves_receipts(self) -> None:
        wrapper = BENCH_DIR.parent / "measure/windowserver-cost-pair.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/measure").mkdir(parents=True)
            files = {
                "git": '#!/bin/sh\nprintf "%s\\n" "$FAKE_ROOT"\n',
                "scripts/measure/app-at-commit.sh": '''measure_remove_scratch() {
python3 - "$1" <<'PY'
import shutil, sys
shutil.rmtree(sys.argv[1])
PY
}
measure_app_at_commit() {
echo "built exact source $1" >&2
while [[ $# -gt 0 && "$1" != --keep-app ]]; do shift; done
mkdir "$2"
printf '%s\\n' "$2"
}
''',
                "scripts/measure/windowserver-cost.sh": '''#!/usr/bin/env python3
import json, os, pathlib, sys
args = dict(item[2:].split("=", 1) for item in sys.argv[1:])
assert args["vdisplay"] == "120"
failed = os.environ.get("FAIL_FIXED") and args["out"].endswith("fixed")
report = {"app": args["app"], "verdict": "failed" if failed else "passed",
          "failures": [], "harness_exit_code": int(bool(failed)),
          "provenance": {"declared_app_source_sha": args["app-source-sha"], "executable_sha256": "binary",
                         "harness_sha256": {"probe": "identical"}}}
(pathlib.Path(args["out"]) / "report.json").write_text(json.dumps(report))
''',
            }
            for name, source in files.items():
                path = root / name
                path.write_text(source)
                path.chmod(0o755)
            env = {**os.environ, "FAKE_ROOT": tmp, "PATH": tmp + os.pathsep + os.environ["PATH"]}
            command = ["bash", str(wrapper), "--baseline-ref=" + "a" * 40, "--fixed-ref=" + "b" * 40, "--vdisplay=120"]
            for extra in (["--unknown=yes"], ["--fixed-ref=short"]):
                bad = subprocess.run(command + extra, env=env, capture_output=True, text=True)
                self.assertEqual(bad.returncode, 2, bad.stderr)
            for fail in (False, True):
                output = root / ("failed" if fail else "passed")
                run = subprocess.run(command + [f"--out={output}"],
                                     env={**env, "FAIL_FIXED": "yes" if fail else ""}, capture_output=True, text=True)
                self.assertEqual(run.returncode, int(fail), run.stderr)
                self.assertEqual("WINDOWSERVER-PAIR-PASS" in run.stdout, not fail)
                for arm, sha in (("baseline", "a" * 40), ("fixed", "b" * 40)):
                    receipt = json.loads((output / arm / "build-receipt.json").read_text())
                    self.assertEqual(receipt["declared_source_sha"], sha)
                    self.assertIn(sha, (output / arm / "build.log").read_text())
                    report = json.loads((output / arm / "report.json").read_text())
                    self.assertEqual(report["app"], receipt["app"])
                    scenario_cmd, _ = _harness.scenario_command("typing", report["app"], output, 20, 5, 40)
                    self.assertEqual(tag_of(scenario_cmd[scenario_cmd.index("--app") + 1]), f"ws887{arm}")

    @_fork_case("WindowServerTest")
    def test_registered(self) -> None:
        self.assertIs(load_all()["windowserver"], BENCH)

    @_fork_case("WindowServerTest")
    def test_fleet_display_for_stress_and_explicit_overrides(self) -> None:
        for args, rate in (({}, "120"), ({"vdisplay": "0"}, "0"),
                           ({"scenarios": "idle"}, "0"), ({"scenarios": "idle", "vdisplay": "60"}, "60")):
            ctx = context()
            ctx.args.update(args)
            with self.subTest(args=args), patch.object(ctx, "fleet_step") as step, patch.object(BENCH, "ingest"):
                BENCH.run(ctx)
                self.assertIn(f"--vdisplay={rate}", step.call_args.kwargs["args"])
                self.assertEqual(step.call_args.kwargs["step_class"], "exclusive")

    @_fork_case("WindowServerTest")
    def test_extract_gpu_is_aggregate_only(self) -> None:
        report = {"phases": [{"phase": "static", "window_server_cpu_percent": 1.0,
                              "classes": {"app": {"cpu_percent": 2.0}, "gpu": {"cpu_percent": 3.0}}}]}
        report["phases"][0]["gpu"] = {"available": True, "device_utilization_percent": 4.0}
        rows = _harness.extract_runs("spinner", report)
        self.assertEqual([row["phase"] for row in rows], ["static"])
        self.assertEqual(rows[0]["gpu"]["device_utilization_percent"], 4.0)

    @_fork_case("WindowServerTest")
    def test_typing_report_cpu_keys_and_gpu(self) -> None:
        for key in ("cpu_pct", "cpu_percent"):
            with self.subTest(key=key):
                gpu = {"available": True, "device_utilization_percent": 4.0}
                row = _harness.extract_runs("typing", {"runs": [{
                    key: {"app": 2.0, "window_server": 3.0}, "gpu": gpu,
                }]})[0]
                self.assertEqual(row["window_server_cpu_percent"], 3.0)
                self.assertEqual(row["app_cpu_percent"], 2.0)
                self.assertEqual(row["gpu"], gpu)

    @_fork_case("WindowServerTest")
    def test_spinner_labels_only_loading_as_background(self) -> None:
        report = {"phases": [{"phase": phase} for phase in ("static", "loading")]}
        idle = _harness.extract_runs("idle", report)
        spinner = _harness.extract_runs("spinner", report)
        self.assertEqual([(r["surface"], r["visibility"]) for r in idle],
                         [("browser-tabs", "shown"), ("browser-tabs", "shown")])
        self.assertEqual([(r["surface"], r["visibility"]) for r in spinner],
                         [("browser-tabs", "shown"), ("tab-strip", "background-loading-tab")])

    @_fork_case("WindowServerTest")
    def test_gpu_stats_accept_numeric_plist_values(self) -> None:
        payload = plist_bytes = b'''<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><array><dict><key>PerformanceStatistics</key><dict><key>Device Utilization %</key><real>12.5</real><key>Renderer Utilization %</key><integer>9</integer><key>In use system memory</key><integer>1048576</integer></dict></dict></array></plist>'''
        import subprocess
        proc = subprocess.CompletedProcess([], 0, stdout=payload, stderr=b"")
        self.assertEqual(_harness.read_gpu_stats(proc)["Device Utilization %"], 12.5)
        summary = _harness.summarize_gpu([_harness.read_gpu_stats(proc)])
        self.assertEqual(summary["in_use_system_memory_mb"], 1.0)

    @_fork_case("WindowServerTest")
    def test_ingest_shapes_scenarios_and_gpu(self) -> None:
        report = {"schema": "cmux-windowserver/v1", "host": "bench-mac", "runs": [
            {"scenario": "spinner", "phase": "loading", "round": 1, "window_server_cpu_percent": 4.25,
             "app_cpu_percent": 2.0, "cef_gpu_cpu_percent": 1.0,
             "gpu": {"available": True, "device_utilization_percent": 8.5, "renderer_utilization_percent": 4.0}},
            {"scenario": "glass-blur", "phase": "idle", "round": 1, "window_server_cpu_percent": None,
             "gpu": {"available": False}},
        ]}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            path.write_text(json.dumps(report), encoding="utf-8")
            ctx = context()
            BENCH.ingest(ctx, path)
        rows = {(row["metric"], row["labels"].get("scenario")): row for row in ctx.rows}
        self.assertEqual(rows[("window_server_cpu", "spinner")]["value"], 4.25)
        self.assertEqual(rows[("gpu_device_utilization", "spinner")]["value"], 8.5)
        self.assertTrue(any("GPU counters unavailable" in note for note in ctx.notes))

    @_fork_case("WindowServerTest")
    def test_agentpane_production_path_samples_gpu_and_cleans_up(self) -> None:
        # Execute the production function without the script's CLI/app startup.
        path = BENCH_DIR.parent / "cmux-next" / "typing-frame-bench.py"
        tree = ast.parse(path.read_text())
        functions = [node for node in tree.body if isinstance(node, ast.FunctionDef)
                     and node.name in ("measure_agentpane", "cpu_share")]
        code = compile(ast.Module(body=functions, type_ignores=[]), str(path), "exec")
        for fail in (False, True):
            with self.subTest(exception=fail):
                sampled = threading.Event()
                samplers = []

                def sample():
                    sampled.set()
                    return {"Device Utilization %": 12.0}

                def sampler():
                    instance = gpu_module.GPUSampler()
                    samplers.append(instance)
                    return instance

                def cpu_seconds(pid):
                    self.assertTrue(sampled.wait(2), "GPU sampling never started in agentpane")
                    return 1.0

                def rpc(method, params=None, **kwargs):
                    params = params or {}
                    if method == "debug.focus":
                        return {"app_active": True}
                    if params.get("action") == "reset_typing" and fail:
                        raise RuntimeError("injected RPC failure")
                    if params.get("action") == "typing_stats":
                        return {"keys": 10, "composer_text": ""}
                    return {}

                namespace = dict(
                    GPUSampler=sampler, WINDOW_SERVER=2, SESSION="test", MODE=None, LOAD={},
                    opts=SimpleNamespace(launch="open", chat_agent="mock", prefill=0, sample=False,
                                         samples=1, interval=0.01, json=None),
                    foreground_activation=lambda: {}, rpc=rpc, wait=lambda fn, *a, **k: fn(),
                    focus_agent_composer=lambda pane: ({}, {"app_active": True}),
                    draw_on_input_frames=lambda: None, launch_switch_once=lambda: (True, None),
                    cpu_seconds=cpu_seconds, time=Mock(monotonic=Mock(side_effect=range(100)),
                                                       time=Mock(return_value=1.0)),
                    agent_expected_text=lambda n: "a", SchedProbe=Mock(),
                    agent_typing_verdict=lambda *a: {"observed_keys": 1, "complete": True, "text_exact": True},
                    frame_metrics=lambda value: {}, pct=lambda value: {},
                    frame_timing_validity=lambda *a: {}, results={"runs": []}, note=Mock())
                exec(code, namespace)
                with patch.object(gpu_module, "read_gpu_stats", side_effect=sample):
                    if fail:
                        with self.assertRaisesRegex(RuntimeError, "injected RPC failure"):
                            namespace["measure_agentpane"]("idle", 1, "pane")
                    else:
                        entry = namespace["measure_agentpane"]("idle", 1, "pane")
                        self.assertEqual(entry["gpu"]["device_utilization_percent"], 12.0)
                        normalized = _harness.extract_runs("typing", {"runs": [entry]})[0]
                        self.assertEqual(normalized["gpu"], entry["gpu"])
                        self.assertEqual(normalized["window_server_cpu_percent"], 0.0)
                self.assertEqual(len(samplers), 1)
                self.assertFalse(samplers[0].is_alive())
                self.assertTrue(samplers[0].stop_event.is_set())

    @_fork_case("WindowServerTest")
    def test_sampler_finish_waits_for_inflight_read_and_discards_it(self) -> None:
        entered, release, finished = threading.Event(), threading.Event(), threading.Event()

        def read():
            entered.set()
            release.wait(2)
            return {"Device Utilization %": 99.0}

        sampler = gpu_module.GPUSampler()
        self.assertEqual(sampler.interval, 1.0)
        with patch.object(gpu_module, "read_gpu_stats", side_effect=read):
            sampler.start()
            self.assertTrue(entered.wait(2))
            worker = threading.Thread(target=lambda: (sampler.finish(), finished.set()))
            worker.start()
            try:
                self.assertTrue(sampler.stop_event.wait(2))
                self.assertFalse(finished.is_set())
            finally:
                release.set()
                worker.join(2)
                sampler.join(2)
        self.assertTrue(finished.is_set())
        self.assertFalse(sampler.is_alive())
        self.assertEqual(sampler.samples, [])

    @_fork_case("WindowServerTest")
    def test_virtual_display_is_shared_and_required_through_the_last_scenario(self) -> None:
        for problem in (None, "startup", "early exit", "probe", "probe io"):
            with self.subTest(problem=problem), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "report.json"
                argv = ["bench", "--app", "/fake.app", "--out", tmp, "--json", str(path),
                        "--scenarios", "idle,many-panes", "--vdisplay", "120", "--transport-envelope"]
                stress = Mock(VDISPLAY_SIZE="1920x1200")
                display = stress.start_vdisplay.return_value
                display.poll.return_value = 0 if problem == "early exit" else None
                if problem == "startup":
                    stress.start_vdisplay.side_effect = RuntimeError("display unavailable")

                def run(scenario, *args):
                    display.terminate.assert_not_called()
                    if problem == "probe":
                        raise RuntimeError("probe failed")
                    if problem == "probe io":
                        raise OSError("output directory unavailable")
                    return [{"scenario": scenario, "window_server_cpu_percent": 1.0}]

                with patch.dict(sys.modules, {"perf-stress-session": stress}), patch.object(sys, "argv", argv), \
                        patch.object(_harness, "run_scenario", side_effect=run) as probe:
                    self.assertEqual(_harness.main(), 0)
                report = json.loads(path.read_text())
                self.assertEqual(report["verdict"], "passed" if not problem else "failed")
                stress.start_vdisplay.assert_called_once()
                self.assertEqual(stress.start_vdisplay.call_args.args[0], 120)
                if problem == "startup":
                    probe.assert_not_called()
                else:
                    display.wait.assert_called_once()
                    if problem != "early exit":
                        display.terminate.assert_called_once()
                if not problem:
                    self.assertEqual(probe.call_count, 2)
                    self.assertEqual(report["display"], {"size": "1920x1200", "requested_hz": 120})
                    self.assertIn("perf-stress-session.py", report["provenance"]["harness_sha256"])
                    self.assertIn("bench_launch.py", report["provenance"]["harness_sha256"])
                    self.assertIn("vdisplay.m", report["provenance"]["harness_sha256"])
                elif problem in ("probe", "probe io"):
                    self.assertEqual([failure["scenario"] for failure in report["failures"]], ["idle", "many-panes"])
                else:
                    self.assertEqual(report["failures"][0]["scenario"], "display")

    @_fork_case("WindowServerTest")
    def test_missing_display_source_keeps_failed_report(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            argv = ["bench", "--app", "/fake.app", "--out", tmp, "--json", str(path),
                    "--vdisplay", "120", "--transport-envelope"]
            stress = Mock()
            stress.start_vdisplay.side_effect = RuntimeError("display helper did not compile")
            read = Path.open

            def without_display_source(source, *args, **kwargs):
                if source.name == "vdisplay.m":
                    raise FileNotFoundError(str(source))
                return read(source, *args, **kwargs)

            with patch.dict(sys.modules, {"perf-stress-session": stress}), patch.object(sys, "argv", argv), \
                    patch.object(Path, "open", without_display_source):
                self.assertEqual(_harness.main(), 0)
            report = json.loads(path.read_text())
            self.assertEqual(report["verdict"], "failed")
            self.assertEqual(report["harness_exit_code"], 1)
            self.assertEqual(report["failures"][0]["scenario"], "display")
            self.assertIn("vdisplay.m", report["provenance"]["harness_provenance_error"])
            self.assertIn("windowserver-bench.py", report["provenance"]["harness_sha256"])

    @_fork_case("WindowServerTest")
    def test_partial_failure_transports_report_but_fails_ingestion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            report_path = Path(tmp) / "report.json"
            argv = ["bench", "--app", "/fake.app", "--out", tmp, "--json", str(report_path),
                    "--scenarios", "idle,typing", "--transport-envelope"]
            good = [{"scenario": "idle", "window_server_cpu_percent": 2.0}]
            with patch.object(sys, "argv", argv), patch.object(
                    _harness, "run_scenario", side_effect=[good, RuntimeError("typing failed")]):
                self.assertEqual(_harness.main(), 0)
            report = json.loads(report_path.read_text())
            self.assertEqual(report["verdict"], "failed")
            self.assertEqual(report["harness_exit_code"], 1)
            self.assertEqual(report["failures"][0]["scenario"], "typing")
            self.assertEqual(len(report["runs"]), 1)
            ctx = context()
            with self.assertRaisesRegex(BenchError, "scenario validation failed"):
                BENCH.ingest(ctx, report_path)
            self.assertTrue(ctx.rows, "partial measurements should survive ingestion failure")

    @_fork_case("WindowServerTest")
    def test_bad_schema_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            path.write_text("{}", encoding="utf-8")
            with self.assertRaises(BenchError):
                BENCH.ingest(context(), path)


_FORK_CLASSES.update({"WindowServerTest": WindowServerTest})


if __name__ == "__main__":
    unittest.main()
