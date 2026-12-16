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


class GateRunnerTests(unittest.TestCase):
    def test_the_gate_job_takes_only_gui_routes(self):
        text = WORKFLOW.read_text()
        job = text[text.index("\n  crash-ends-app:\n"):]
        runs_on = re.search(r"\n    runs-on: (.*)\n", job).group(1)
        for not_gui in ("RUNNER_POOLS", "CI_SIDE_LANE_RUNNER", "mac-std", "cmux-linux", "ubuntu"):
            self.assertNotIn(not_gui, runs_on)
        self.assertTrue(runs_on.endswith("|| 'mac-gui' }}"), runs_on)
        self.assertIn("outputs.gui_runner", runs_on)

    def test_the_compile_only_packs(self):
        text = WORKFLOW.read_text()
        compile_job = text[text.index("\n  cmux-scheme-compile:\n"):text.index("\n  crash-ends-app:\n")]
        self.assertIn("cmux-scheme-compile-crash-ends-the-app.sh pack", compile_job)
        self.assertNotIn("cmux-scheme-compile-crash-ends-the-app.sh\n", compile_job)


if __name__ == "__main__":
    unittest.main()
