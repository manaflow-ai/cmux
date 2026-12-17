#!/usr/bin/env python3
"""crash_gate_split: cmux-scheme-compile only packs the app; crash-ends-app runs the gate on a console runner.

Run 49216372545 (PR 82820): the compile's `... crash-ends-the-app.sh pack` ran a copy with no modes, so it ran the
whole gate in place and wrote no app.tgz; the hand-off failed and crash-ends-app never ran the gate. The checkout's
copy must carry the modes itself (the ci-infra lay does not always resolve), and the gate job's runner must be a
GUI route only: a runner with no GUI session can only report infra/display, never a pass.
"""
import os, pathlib, re, stat, subprocess, tarfile, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/cmux-next-steps/cmux-scheme-compile-crash-ends-the-app.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
RESULT = ROOT / "scripts/ci/cmux-next-steps/crash-result.sh"


def run(mode, tmp, launchctl_ok=True):
    bin_dir = tmp / "bin"
    bin_dir.mkdir(exist_ok=True)
    for name, code in (("launchctl", 0 if launchctl_ok else 113), ("python3", 97)):
        path = bin_dir / name  # python3 stands in for the gate: reaching it is "the gate ran"
        path.write_text(f"#!/bin/sh\necho {name} \"$@\" >> '{tmp}/calls'\nexit {code}\n")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
    env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=str(tmp / "rt"),
               CMUX_NEXT_DERIVED_DATA=str(tmp / "dd"), GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", RUNNER_NAME="r1")
    (tmp / "rt").mkdir(exist_ok=True)
    return subprocess.run(["bash", "-e", str(SCRIPT), *([mode] if mode else [])], env=env, cwd=tmp,
                          capture_output=True, text=True, timeout=60)


class SplitScriptTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)
        app = self.tmp / "dd/Build/Products/Debug/cmux DEV x.app/Contents"
        app.mkdir(parents=True)
        (app / "Info.plist").write_text("<plist/>")

    def tearDown(self):
        self._tmp.cleanup()

    def calls(self):
        path = self.tmp / "calls"
        return path.read_text() if path.exists() else ""

    def test_pack_writes_the_app_and_runs_no_gate(self):
        result = run("pack", self.tmp)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with tarfile.open(self.tmp / "rt/crash-gate/app.tgz") as tar:
            self.assertIn("cmux DEV x.app/Contents/Info.plist", tar.getnames())
        self.assertNotIn("python3", self.calls())

    def test_gate_on_a_runner_with_no_gui_session_is_infra_display_never_a_pass(self):
        self.assertEqual(run("pack", self.tmp).returncode, 0)
        result = run("gate", self.tmp, launchctl_ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("infra/display", result.stdout)
        self.assertNotIn("python3", self.calls())

    def test_gate_with_a_gui_session_runs_the_gate_on_the_handed_on_app(self):
        self.assertEqual(run("pack", self.tmp).returncode, 0)
        result = run("gate", self.tmp)
        self.assertEqual(result.returncode, 97, result.stdout + result.stderr)  # the stand-in gate's exit is the verdict
        self.assertIn("crash-ends-app-gate.py --app", self.calls())

    def test_an_unknown_mode_is_refused(self):
        self.assertEqual(run("both", self.tmp).returncode, 2)


# The display suite stays off the per-push path (RFD 0013: display suites are post-merge): land-judge's routing
# replay of PR 82820 at 9362ec11 refused 105 more mac-gui runner-seconds a push on 10 runners whose queue the base
# replay already left 99 jobs behind. The compile packs the app only after a merge, on full-ci or on ready-to-land;
# with no app handed on, the result job reads that on the base's Linux route and runs no gate.
OFF_PUSH = ("github.event_name != 'pull_request' || github.event.action == 'labeled' && "
            "github.event.label.name == 'ready-to-land' || contains(github.event.pull_request.labels.*.name, "
            "'ready-to-land') || (contains(github.event.pull_request.labels.*.name, 'full-ci') && "
            "(github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && "
            "github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))")


def job_text(name, end=None):
    text = WORKFLOW.read_text()
    start = text.index(f"\n  {name}:\n")
    return text[start:text.index(f"\n  {end}:\n") if end else None]


FORK_PR = ("github.event_name == 'pull_request' && "
           "github.event.pull_request.head.repo.full_name != github.repository")


class GateRunnerTests(unittest.TestCase):
    def test_the_gate_takes_only_gui_routes_when_an_app_is_handed_on(self):
        runs_on = re.search(r"\n    runs-on: (.*)\n", job_text("crash-ends-app")).group(1)
        # The fork pull-request branch comes first, ahead of any picker read
        # (tests/test_ci_fork_runner_routing.py); a fork pull request packs no app, so Linux is right for it.
        head = (f"${{{{ {FORK_PR} && 'ubuntu-24.04' || "
                "needs.cmux-scheme-compile.outputs.crash_app && (")
        self.assertTrue(runs_on.startswith(head), runs_on)
        gui, _, no_app = runs_on[len(head):].partition(") || ")
        self.assertTrue(gui.endswith("|| 'mac-gui'"), gui)
        for not_gui in ("vars.", "RUNNER_POOLS", "CI_SIDE_LANE_RUNNER", "mac-std", "cmux-linux", "ubuntu"):
            self.assertNotIn(not_gui, gui)
        self.assertIn("outputs.gui_runner", gui)
        # The no-app route ends in the sanctioned switch tail, so it adds no Linux variable read
        # (tests/test_ci_linux_runs_on_no_variable.py).
        self.assertTrue(no_app.endswith(
            "fromJSON(vars.CI_LINUX_SPLIT || '{}')['cmux-next/crash-ends-app'] || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
        ), no_app)

    def test_the_compile_packs_the_app_only_off_the_per_push_path(self):
        compile_job = job_text("cmux-scheme-compile", "crash-ends-app")
        step = compile_job[compile_job.index("- name: Pack the app for the crash gate"):]
        cond = re.search(r"\n        if: (.*)\n", step).group(1)
        self.assertIn(f"&& ({OFF_PUSH})", cond)
        self.assertIn(f"&& !({FORK_PR})", cond)

    def test_a_push_the_gate_is_kept_off_is_no_red(self):
        job = job_text("crash-ends-app")
        self.assertIn("run: bash scripts/ci/cmux-next-steps/crash-result.sh", job)
        script = RESULT.read_text()
        for off, code in (("false", 0), ("true", 1)):
            env = dict(os.environ, OUTCOME="", COMPILE="success", OFF_PUSH=off)
            done = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(done.returncode, code, done.stdout + done.stderr)

    def test_result_script_computes_the_push_gate_from_the_event(self):
        with tempfile.TemporaryDirectory() as directory:
            def run_result(event, name="pull_request", full_ci="1"):
                path = pathlib.Path(directory) / "event.json"
                path.write_text(__import__("json").dumps(event))
                env = dict(os.environ, OUTCOME="", COMPILE="success", GITHUB_EVENT_PATH=str(path),
                           GITHUB_EVENT_NAME=name, GITHUB_REPOSITORY="manaflow-ai/cmux", FULL_CI=full_ci)
                return subprocess.run(["bash", str(RESULT)], env=env, capture_output=True, text=True, timeout=30)

            regular = {"action": "synchronize", "pull_request": {"base": {"ref": "feat-cmux-next"},
                       "head": {"repo": {"full_name": "manaflow-ai/cmux"}}, "labels": []}}
            ready = {**regular, "action": "labeled", "label": {"name": "ready-to-land"}}
            fork = {"action": "synchronize", "pull_request": {"base": {"ref": "feat-cmux-next"},
                   "head": {"repo": {"full_name": "other/cmux"}}, "labels": []}}
            self.assertEqual(run_result(regular).returncode, 0)
            self.assertEqual(run_result(ready).returncode, 1)
            self.assertEqual(run_result(fork).returncode, 0)

    def test_the_compile_only_packs(self):
        text = WORKFLOW.read_text()
        compile_job = text[text.index("\n  cmux-scheme-compile:\n"):text.index("\n  crash-ends-app:\n")]
        self.assertIn("cmux-scheme-compile-crash-ends-the-app.sh pack", compile_job)
        self.assertNotIn("cmux-scheme-compile-crash-ends-the-app.sh\n", compile_job)


if __name__ == "__main__":
    unittest.main()
