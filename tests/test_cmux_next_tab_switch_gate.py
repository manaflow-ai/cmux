#!/usr/bin/env python3
"""The tab switch gate (scripts/cmux-next/tab_switch_gate.py): each budget fails, a clean report passes, and the
path scope picks tab, pane and chat-pane changes only. No app, display or CI job is needed:
    python3 -m unittest tests/test_cmux_next_tab_switch_gate.py
"""
import contextlib
import copy
import io
import json
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "ci"))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import gh_expressions  # noqa: E402
import tab_switch_gate as gate  # noqa: E402



def switch(**over):
    base = {"to_content_ms": 6.0, "display_frame_ms": 8.33, "blank_frames": 0, "wrong_frames": 0, "shift_px": 0,
            "insert_ok": True, "anim_end_ok": None}
    base.update(over)
    return base


def clean_report():
    return {"schema": "tab-switch/v1", "build": "abc123", "display_hz": 120,
            "scenarios": [{"name": f"return-{load}", "load": load, "switches": [switch(), switch(), switch()],
                           "budget_fail": []} for load in ("idle", "cpu", "agents")],
            "pass": True}


def with_switch(**over):
    report = clean_report()
    report["scenarios"][1]["switches"][2] = switch(**over)
    return report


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


class BudgetTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is BudgetTests:
            _ensure_fork_pool()

    def assert_fails(self, report, needle):
        verdict = gate.judge(report)
        self.assertFalse(verdict.ok)
        self.assertTrue(any(needle in failure for failure in verdict.failures), verdict.failures)
        # The harness said pass: true; the gate does not trust it.
        self.assertTrue(any("pass: true" in failure for failure in verdict.failures), verdict.failures)

    @_fork_case("BudgetTests")
    def test_clean_report_passes(self):
        verdict = gate.judge(clean_report())
        self.assertTrue(verdict.ok, verdict.failures)
        self.assertEqual([s.switches for s in verdict.scenarios], [3, 3, 3])

    @_fork_case("BudgetTests")
    def test_content_after_one_display_frame_fails(self):
        self.assert_fails(with_switch(to_content_ms=8.4), "after one display frame")

    @_fork_case("BudgetTests")
    def test_content_exactly_one_frame_passes(self):
        self.assertTrue(gate.judge(with_switch(to_content_ms=8.33)).ok)

    @_fork_case("BudgetTests")
    def test_frame_falls_back_to_display_hz(self):
        report = with_switch(to_content_ms=9.0, display_frame_ms=None)
        self.assert_fails(report, "after one display frame")

    @_fork_case("BudgetTests")
    def test_blank_frame_fails(self):
        self.assert_fails(with_switch(blank_frames=1), "1 blank frames")

    @_fork_case("BudgetTests")
    def test_wrong_frame_fails(self):
        self.assert_fails(with_switch(wrong_frames=2), "2 wrong frames")

    @_fork_case("BudgetTests")
    def test_shift_fails_either_direction(self):
        self.assert_fails(with_switch(shift_px=1), "1 px shift")
        self.assert_fails(with_switch(shift_px=-0.5), "0.5 px shift")

    @_fork_case("BudgetTests")
    def test_wrong_insert_fails(self):
        self.assert_fails(with_switch(insert_ok=False), "wrong place")

    @_fork_case("BudgetTests")
    def test_wrong_animation_end_fails(self):
        self.assert_fails(with_switch(anim_end_ok=False), "animations ended in the wrong place")

    @_fork_case("BudgetTests")
    def test_null_insert_and_anim_are_not_misses(self):
        self.assertTrue(gate.judge(with_switch(insert_ok=None, anim_end_ok=None)).ok)

    @_fork_case("BudgetTests")
    def test_harness_budget_fail_alone_fails(self):
        report = clean_report()
        report["scenarios"][0]["budget_fail"] = ["p95 to_content over budget"]
        report["pass"] = False
        verdict = gate.judge(report)
        self.assertFalse(verdict.ok)
        self.assertIn("harness failed it", verdict.failures[0])

    @_fork_case("BudgetTests")
    def test_harness_pass_false_alone_fails(self):
        report = clean_report()
        report["pass"] = False
        self.assertFalse(gate.judge(report).ok)

    @_fork_case("BudgetTests")
    def test_missing_load_fails(self):
        report = clean_report()
        del report["scenarios"][2]
        verdict = gate.judge(report)
        self.assertIn("no scenario ran under load agents", verdict.failures)

    @_fork_case("BudgetTests")
    def test_scenario_without_switches_fails(self):
        report = clean_report()
        report["scenarios"][0]["switches"] = []
        self.assertIn("no switch was measured", gate.judge(report).failures[0])

    @_fork_case("BudgetTests")
    def test_unreadable_reports_raise(self):
        for broken in ({"schema": "tab-switch/v0"}, {**clean_report(), "scenarios": []},
                       with_switch(blank_frames="0"), with_switch(to_content_ms=None),
                       with_switch(insert_ok="yes"), with_switch(blank_frames=1.5)):
            with self.subTest(broken=json.dumps(broken)[:80]):
                with self.assertRaises(gate.ReportError):
                    gate.judge(copy.deepcopy(broken))


class CliTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is CliTests:
            _ensure_fork_pool()

    def run_cli(self, path, *extra):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = gate.main(["evaluate", path, *extra])
        return code, out.getvalue()

    @_fork_case("CliTests")
    def test_json_and_tar_reports(self):
        with tempfile.TemporaryDirectory() as directory:
            report = os.path.join(directory, "report.json")
            with open(report, "w") as handle:
                json.dump(clean_report(), handle)
            summary = os.path.join(directory, "summary.md")
            code, text = self.run_cli(report, "--summary", summary)
            self.assertEqual(code, 0)
            self.assertIn("| return-cpu | cpu | 3 |", text)
            with open(summary) as handle:
                self.assertIn("pass", handle.readline())

            sheet = os.path.join(directory, "contact-sheet.png")
            with open(sheet, "wb") as handle:
                handle.write(b"\x89PNG")
            with open(report, "w") as handle:
                json.dump(with_switch(blank_frames=3), handle)
            # The harness's report.tgz: .build/tab-switch/report.json beside .build/tab-switch/sheets/*.png.
            bundle = os.path.join(directory, "report.tgz")
            with tarfile.open(bundle, "w:gz") as tar:
                tar.add(report, arcname=".build/tab-switch/report.json")
                tar.add(sheet, arcname=".build/tab-switch/sheets/return-cpu.png")
            code, text = self.run_cli(bundle)
            self.assertEqual(code, 1)
            self.assertIn("3 blank frames", text)
            self.assertIn("Contact sheet: .build/tab-switch/sheets/return-cpu.png", text)

    @_fork_case("CliTests")
    def test_missing_or_bad_report_is_no_verdict(self):
        with tempfile.TemporaryDirectory() as directory:
            code, text = self.run_cli(os.path.join(directory, "absent.json"))
            self.assertEqual(code, 1)
            self.assertIn("no verdict", text)
            bad = os.path.join(directory, "report.json")
            with open(bad, "w") as handle:
                handle.write("{not json")
            code, text = self.run_cli(bad)
            self.assertEqual(code, 1)
            self.assertIn("no verdict", text)


class ScopeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ScopeTests:
            _ensure_fork_pool()

    @_fork_case("ScopeTests")
    def test_in_scope(self):
        for path in ("Packages/macOS/CmuxNext/Sources/CmuxNextApp/AgentTabs.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripView+Sync.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Groups/Editor/X.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextApp/PaneContentView+Parking.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneHost.swift",
                     "webviews/src/agent-session/acpmux/App.tsx",
                     "webviews/src/agent-session/acpmux/conversation/Rows.tsx",
                     "webviews/src/agent-session/acpmux/composer/deep/Box.tsx",
                     "webviews/src/agent-session/acpmux/ComposerBox.tsx",
                     "cmux-tui/crates/cmux-tui-core/src/state/tabs.rs",
                     ".github/workflows/cmux-next-tab-switch.yml"):
            with self.subTest(path=path):
                self.assertEqual(gate.scoped_paths([path]), [path])

    @_fork_case("ScopeTests")
    def test_out_of_scope(self):
        for path in ("README.md",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Foo.swift",
                     "Packages/macOS/CmuxNext/Tests/CmuxNextTabsTests/TabStripTests.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Playground/Demo.swift",
                     "webviews/src/agent-session/acpmux/conversation/Rows.test.ts",
                     "webviews/src/agent-session/acpmux/ComposerPickers.gallery.tsx",
                     "webviews/src/agent-session/acpmux/aside/Aside.tsx",
                     "webviews/src/pages/home/Home.tsx",
                     "cmux-tui/crates/cmux-tui-core/src/state/other.rs"):
            with self.subTest(path=path):
                self.assertEqual(gate.scoped_paths([path]), [])

    @_fork_case("ScopeTests")
    def test_scope_cli(self):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as handle:
            handle.write("README.md\nwebviews/src/agent-session/acpmux/App.tsx\n")
        try:
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(gate.main(["scope", "--files-from", handle.name]), 0)
            self.assertEqual(out.getvalue().strip(), "in_scope=true")
        finally:
            os.unlink(handle.name)


WORKFLOW = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".github", "workflows",
                        "cmux-next-tab-switch.yml")


def frames_script():
    """The frames job's run script, as the runner gets it (the YAML block, dedented)."""
    with open(WORKFLOW) as handle:
        lines = handle.read().splitlines()
    start = lines.index("      - name: Measure tab switches on a display Mac")
    run = next(i for i in range(start, len(lines)) if lines[i] == "        run: |")
    body = []
    for line in lines[run + 1:]:
        if line.strip() and not line.startswith(" " * 10):
            break
        body.append(line[10:])
    return "\n".join(body) + "\n"


FAKE_CLIENT = """#!/usr/bin/env bash
if [[ "$1 $2" == "run --help" ]]; then
  [[ "${FAKE_CLIENT_DETACH:-1}" == 1 ]] && echo "  --detach  with --report-check: submit and exit 0"
  exit 0
fi
echo "$*" >> "$FAKE_CLIENT_CALLS"
[[ "$1" == run ]] || exit 1
if [[ " $* " == *" --detach "* ]]; then
  if [[ -n "${FAKE_CLIENT_ERROR:-}" ]]; then
    echo "$FAKE_CLIENT_ERROR" >&2
    exit 1
  fi
  echo "cmux-ci: step 0123456789abcdef01234567 (exclusive, key k) detached; check run \"c\" on manaflow-ai/cmux@aaaaaaaaaaaa carries its verdict" >&2
  exit 0
fi
echo "cmux-ci: step 0123456789abcdef01234567 (exclusive, key k)"
exit 75
"""


class FramesAdmissionTests(unittest.TestCase):
    """The frames job submits its background step only when the display queue would start it within QUEUE_WAIT_S;
    otherwise it ends in seconds (2026-11-17: 220 of 354 jobs waited out a 3600 s queue timeout behind 60 queued
    exclusive steps, holding a gateway token, and none returned a report)."""

    @classmethod
    def setUpClass(cls):
        if cls is FramesAdmissionTests:
            _ensure_fork_pool()


    def run_frames(self, status, detach=True, window_h="6", event="push", error=""):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        client, calls = os.path.join(tmp, "cmux-ci"), os.path.join(tmp, "calls")
        with open(client, "w") as handle:
            handle.write(FAKE_CLIENT)
        os.chmod(client, 0o755)
        controller = os.path.join(tmp, "controller")
        os.makedirs(os.path.join(controller, "v1"))
        if status is not None:
            with open(os.path.join(controller, "v1", "status"), "w") as handle:
                handle.write(status if isinstance(status, str) else json.dumps(status))
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp, "RUNNER_TEMP": tmp, "RUNNER_NAME": "t",
               "CMUX_CI_CLIENT": client, "FAKE_CLIENT_CALLS": calls, "FLEET_CONTROLLER": "file://" + controller,
               "HEAD_SHA": "a" * 40, "BASE_SHA": "b" * 40, "PR": "1", "GITHUB_RUN_ATTEMPT": "1", "ROUNDS": "3",
               "LOADS": "idle,cpu,agents", "REPORT_PATH": ".build/tab-switch/report.tgz", "QUEUE_WAIT_S": "1200",
               "FAKE_CLIENT_DETACH": "1" if detach else "0", "WINDOW_H": window_h, "EVENT": event,
               "FAKE_CLIENT_ERROR": error,
               "REPORT_CHECK": "cmux-next tab switch (measured / report-only)"}
        proc = subprocess.run(["bash", "-e", "-c", frames_script()], env=env, capture_output=True, text=True,
                              timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        with open(os.path.join(tmp, "tab-switch", "step-exit")) as handle:
            step_exit = handle.read().strip()
        submitted = []
        if os.path.exists(calls):
            with open(calls) as handle:
                submitted = [line for line in handle.read().splitlines() if line.startswith("run ")]
        return step_exit, submitted, proc.stdout, tmp

    @staticmethod
    def hosts(queued, running, online=4):
        rows = [{"name": f"m{i}", "online": True, "queued_eligible": queued, "other_running": 0} for i in range(online)]
        for row in rows[:running]:
            row["running"] = {"id": "x", "script": "scripts/measure/split-spring.sh"}
        rows.append({"name": "off", "online": False, "queued_eligible": 999})
        return {"measure_hosts": rows}

    @_fork_case("FramesAdmissionTests")
    def test_deep_queue_submits_one_detached_step_per_window(self):
        # 2026-11-28: 20 of 20 sampled frames jobs skipped (43-108 queued), so nothing was ever measured.
        step_exit, submitted, out, tmp = self.run_frames(self.hosts(queued=63, running=5, online=20))
        self.assertEqual(step_exit, "detached")
        self.assertEqual(len(submitted), 1)
        run = submitted[0]
        self.assertIn("--detach", run)
        self.assertIn("--report-check cmux-next tab switch (measured / report-only)", run)
        self.assertRegex(run, r"--key tab-switch-window-\d{8}-w[0-3] ")
        self.assertIn("--deadline 6h", run)
        self.assertIn("--queue-timeout 21600", run)
        self.assertNotIn("--priority idle", run)
        self.assertIn("--ref " + "a" * 40, run)  # a push measures, and is checked on, its own commit
        self.assertIn("--arg=build=" + "a" * 40, run)
        self.assertIn("window", out)

    @_fork_case("FramesAdmissionTests")
    def test_dispatched_ref_detaches_with_the_base_harness(self):
        _, submitted, _, _ = self.run_frames(self.hosts(queued=63, running=5), event="workflow_dispatch")
        self.assertIn("--ref " + "b" * 40, submitted[0])

    @_fork_case("FramesAdmissionTests")
    def test_two_pushes_in_one_window_share_its_key(self):
        keys = [re.search(r"--key (\S+)", self.run_frames(self.hosts(queued=63, running=5))[1][0]).group(1)
                for _ in range(2)]
        self.assertEqual(keys[0], keys[1])

    @_fork_case("FramesAdmissionTests")
    def test_deep_queue_skips_without_a_detaching_client_or_window(self):
        for kwargs in ({"detach": False}, {"window_h": "0"}):
            with self.subTest(**kwargs):
                self.assert_deep_queue_skips(**kwargs)

    @_fork_case("FramesAdmissionTests")
    def test_detached_submission_failures_remain_unmeasured(self):
        for error, reason in (
            ("HTTP 409: step_key already names a different step", "reserved for a different commit or arguments"),
            ("HTTP 503: controller unavailable", "detached submission was not confirmed"),
        ):
            with self.subTest(error=error):
                state, submitted, out, tmp = self.run_frames(self.hosts(queued=63, running=5), error=error)
                self.assertEqual(state, "skipped")
                self.assertEqual(len(submitted), 1)
                self.assertIn(reason, out)
                self.assertIn("not measured", out)
                self.assertFalse(os.path.exists(os.path.join(tmp, "tab-switch", "detached")))
                with open(os.path.join(tmp, "tab-switch", "skipped")) as handle:
                    self.assertIn(reason, handle.read())

    def assert_deep_queue_skips(self, **kwargs):
        step_exit, submitted, out, tmp = self.run_frames(self.hosts(queued=63, running=5, online=20), **kwargs)
        self.assertEqual(step_exit, "skipped")
        self.assertEqual(submitted, [])
        with open(os.path.join(tmp, "tab-switch", "skipped")) as handle:
            self.assertIn("63 exclusive steps queued", handle.read())
        self.assertIn("not measured", out)

    @_fork_case("FramesAdmissionTests")
    def test_short_queue_submits_with_the_queue_wait(self):
        step_exit, submitted, _, tmp = self.run_frames(self.hosts(queued=1, running=2))
        self.assertEqual(step_exit, "75")
        self.assertEqual(len(submitted), 1)
        # The client refuses --background with --measurement (run 45563103560 failed on it), so the step is idle
        # priority, and the job cancels it when it stops waiting (exit 75) so it gives its queue place back.
        self.assertNotIn("--background", submitted[0])
        self.assertIn("--measurement", submitted[0])
        self.assertIn("--priority idle", submitted[0])
        self.assertIn("--queue-timeout 1200", submitted[0])
        with open(os.path.join(tmp, "calls")) as handle:
            cancels = [line for line in handle.read().splitlines() if line.startswith("cancel ")]
        self.assertEqual(len(cancels), 1)
        self.assertTrue(cancels[0].startswith("cancel 0123456789abcdef01234567 "), cancels)

    @_fork_case("FramesAdmissionTests")
    def test_empty_queue_submits_with_nothing_running(self):
        _, submitted, _, _ = self.run_frames(self.hosts(queued=0, running=0))
        self.assertEqual(len(submitted), 1)

    @_fork_case("FramesAdmissionTests")
    def test_no_online_host_skips(self):
        step_exit, submitted, _, _ = self.run_frames({"measure_hosts": [{"name": "off", "online": False}]})
        self.assertEqual((step_exit, submitted), ("skipped", []))

    @_fork_case("FramesAdmissionTests")
    def test_no_online_display_host_skips_when_display_field_present(self):
        for payload in (
            {"measure_hosts": [
                {"name": "m0", "online": True, "display": False, "queued_eligible": 0, "other_running": 0},
                {"name": "m1", "online": False, "display": True, "queued_eligible": 0, "other_running": 0},
            ]},
            {"measure_hosts": [
                {"name": "m0", "online": True, "queued_eligible": 0, "other_running": 0},
                {"name": "m1", "online": False, "display": True, "queued_eligible": 0, "other_running": 0},
            ]},
        ):
            with self.subTest(payload=payload):
                step_exit, submitted, out, _ = self.run_frames(payload)
                self.assertEqual((step_exit, submitted), ("skipped", []))
                self.assertIn("no display measure host is online", out)

    @_fork_case("FramesAdmissionTests")
    def test_display_hosts_only_used_for_queue_admission(self):
        rows = [
            {"name": f"nd{i}", "online": True, "display": False, "queued_eligible": 0,
             "running": {"id": f"r{i}", "script": "scripts/measure/split-spring.sh"}}
            for i in range(10)
        ]
        rows.append({"name": "disp0", "online": True, "display": True, "queued_eligible": 2, "other_running": 0})
        step_exit, submitted, _, _ = self.run_frames({"measure_hosts": rows}, detach=False)
        self.assertEqual((step_exit, submitted), ("skipped", []))

    @_fork_case("FramesAdmissionTests")
    def test_report_check_matches_fleet_client_charset(self):
        with open(WORKFLOW) as handle:
            text = handle.read()
        match = re.search(r"^  REPORT_CHECK:\s*(.+)$", text, re.MULTILINE)
        self.assertIsNotNone(match)
        name = match.group(1).strip()
        self.assertRegex(name, r"^[A-Za-z0-9 ._()/:\+\-]{1,100}$")
        self.assertNotIn(",", name)

    @_fork_case("FramesAdmissionTests")
    def test_unreadable_table_submits(self):
        for status in (None, "not json", "[]"):
            with self.subTest(status=status):
                _, submitted, _, _ = self.run_frames(status)
                self.assertEqual(len(submitted), 1)


def verdict_script():
    """The verdict job's Judge step script, as the runner gets it, with the expressions it holds filled in."""
    with open(WORKFLOW) as handle:
        lines = handle.read().splitlines()
    start = lines.index("      - name: Judge the budgets")
    run = next(i for i in range(start, len(lines)) if lines[i] == "        run: |")
    body = []
    for line in lines[run + 1:]:
        if line.strip() and not line.startswith(" " * 10):
            break
        body.append(line[10:])
    return gh_expressions.EXPRESSION.sub("1", "\n".join(body)) + "\n"


REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")


class VerdictTests(unittest.TestCase):
    """The verdict fails only for the change it judges: a budget miss or a failed frames job (enforce), or the scope
    job's gate tests failing. A run with nothing measured (the scope job cancelled by a newer push, the report
    artifact missing, the display queue busy, the harness unable to measure) reads "not measured" and stays green in
    either mode (2026-11-19: 22% of verdicts were red, from a cancelled scope or "Artifact not found:
    tab-switch-45078-1", with GATE_MODE report)."""

    @classmethod
    def setUpClass(cls):
        if cls is VerdictTests:
            _ensure_fork_pool()


    def run_verdict(self, gate_mode="report", scope="success", in_scope="true", frames="success", step_exit=None,
                    report=None, draft="false"):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        folder = os.path.join(tmp, "tab-switch")
        os.makedirs(folder)
        if step_exit is not None:
            with open(os.path.join(folder, "step-exit"), "w") as handle:
                handle.write(step_exit + "\n")
        if report is not None:
            with open(os.path.join(tmp, "report.json"), "w") as handle:
                json.dump(report, handle)
            with tarfile.open(os.path.join(folder, "report.tgz"), "w:gz") as tar:
                tar.add(os.path.join(tmp, "report.json"), arcname="report.json")
        summary = os.path.join(tmp, "summary.md")
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "RUNNER_TEMP": tmp, "GITHUB_STEP_SUMMARY": summary,
               "GATE_MODE": gate_mode, "LOADS": "idle,cpu,agents", "REPORT_PATH": ".build/tab-switch/report.tgz",
               "CANNOT_MEASURE_EXIT": "3", "SCOPE_RESULT": scope, "IN_SCOPE": in_scope, "FRAMES_RESULT": frames,
               "DRAFT": draft, "PR": "1", "GITHUB_RUN_ATTEMPT": "1", "ARTIFACTS_URL": "https://example.invalid/a",
               "REPORT_CHECK": "cmux-next tab switch (measured / report-only)"}
        proc = subprocess.run(["bash", "-e", "-c", verdict_script()], env=env, cwd=REPO, capture_output=True,
                              text=True, timeout=60)
        text = ""
        if os.path.exists(summary):
            with open(summary) as handle:
                text = handle.read()
        return proc.returncode, text, proc.stdout + proc.stderr

    def assert_not_measured(self, **kwargs):
        for mode in ("report", "enforce"):
            with self.subTest(mode=mode, **kwargs):
                code, text, out = self.run_verdict(gate_mode=mode, **kwargs)
                self.assertEqual(code, 0, out + text)
                self.assertIn("not measured", text)
                self.assertNotIn("::error", out)

    @_fork_case("VerdictTests")
    def test_cancelled_scope_is_not_measured(self):
        # A newer push cancels the run (concurrency cancel-in-progress); the verdict still runs (if: always()).
        self.assert_not_measured(scope="cancelled", in_scope="", frames="skipped")

    @_fork_case("VerdictTests")
    def test_skipped_scope_is_not_measured(self):
        self.assert_not_measured(scope="skipped", in_scope="", frames="skipped")

    @_fork_case("VerdictTests")
    def test_missing_report_artifact_is_not_measured(self):
        # frames succeeded but uploaded nothing: "Artifact not found: tab-switch-45078-1".
        self.assert_not_measured(frames="success")

    @_fork_case("VerdictTests")
    def test_step_that_returned_no_report_is_not_measured(self):
        self.assert_not_measured(frames="success", step_exit="75")

    @_fork_case("VerdictTests")
    def test_cancelled_or_skipped_frames_is_not_measured(self):
        self.assert_not_measured(frames="cancelled")
        self.assert_not_measured(frames="skipped")

    @_fork_case("VerdictTests")
    def test_detached_window_step_points_at_its_check_run(self):
        for gate_mode in ("report", "enforce"):
            with self.subTest(gate_mode=gate_mode):
                code, text, out = self.run_verdict(gate_mode=gate_mode, frames="success", step_exit="detached")
                self.assertEqual(code, 0, out + text)
                self.assertIn("measurement queued, result pending", text)
                self.assertIn("submission alone is not a measurement result", text)
                self.assertNotIn("measured off this run", text)
                self.assertIn("cmux-next tab switch (measured / report-only)", text)
                self.assertNotIn("::error", out)

    @_fork_case("VerdictTests")
    def test_busy_display_queue_is_not_measured(self):
        self.assert_not_measured(frames="success", step_exit="skipped")

    @_fork_case("VerdictTests")
    def test_harness_unable_to_measure_is_not_measured(self):
        self.assert_not_measured(frames="success", step_exit="3", report=with_switch(blank_frames=1))

    @_fork_case("VerdictTests")
    def test_out_of_scope_and_draft_stay_green(self):
        self.assertEqual(self.run_verdict(gate_mode="enforce", in_scope="false", frames="skipped")[0], 0)
        self.assertEqual(self.run_verdict(gate_mode="enforce", draft="true", frames="skipped")[0], 0)

    @_fork_case("VerdictTests")
    def test_failed_scope_job_fails_in_either_mode(self):
        # Its gate tests failed or the diff could not be read: that judges this change.
        for mode in ("report", "enforce"):
            with self.subTest(mode=mode):
                code, _, out = self.run_verdict(gate_mode=mode, scope="failure", in_scope="", frames="skipped")
                self.assertEqual(code, 1, out)

    @_fork_case("VerdictTests")
    def test_failed_frames_job_fails_when_enforced_and_warns_in_report(self):
        code, _, out = self.run_verdict(gate_mode="enforce", frames="failure")
        self.assertEqual(code, 1, out)
        code, _, out = self.run_verdict(gate_mode="report", frames="failure")
        self.assertEqual(code, 0, out)
        self.assertIn("::warning", out)

    @_fork_case("VerdictTests")
    def test_budget_miss_fails_when_enforced_and_warns_in_report(self):
        miss = with_switch(blank_frames=1)
        code, text, out = self.run_verdict(gate_mode="enforce", step_exit="1", report=miss)
        self.assertEqual(code, 1, out)
        self.assertIn(": fail", text)
        code, _, out = self.run_verdict(gate_mode="report", step_exit="1", report=miss)
        self.assertEqual(code, 0, out)
        self.assertIn("::warning", out)

    @_fork_case("VerdictTests")
    def test_clean_report_passes(self):
        code, text, out = self.run_verdict(gate_mode="enforce", step_exit="0", report=clean_report())
        self.assertEqual(code, 0, out)
        self.assertIn(": pass", text)


_FORK_CLASSES.update({"BudgetTests": BudgetTests, "CliTests": CliTests, "ScopeTests": ScopeTests, "FramesAdmissionTests": FramesAdmissionTests, "VerdictTests": VerdictTests})


if __name__ == "__main__":
    unittest.main()
