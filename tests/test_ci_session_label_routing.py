#!/usr/bin/env python3
"""Session jobs outside cmux-next.yml take the session label only once runners carry it.

glaeda#1530 adds `glaeda-session-<class>-xcode-<version>`: a mini's console gui
runner carries it beside the gui label, and with `guiRunners` 2 each mini gets a
session runner carrying only it. The pr-media tour and both autofix workflows'
action-exports job need a logged-in session but not the console gui token, so
they take it. A job asking for a label no online runner carries queues forever,
so until the fleet carries it each job must evaluate to the label it takes today.

The tour's picker (cmux_next_media_runner.py) counts the runners online in the
CI_RUNNER_STATE census (CI_OWNED_POOL_SLOTS only when the census cannot be read), so the
session label wins only while a runner carries it. The autofix jobs never take it: on
2026-10-29 cmux#24295's daemon tests waited 90 minutes, twice, on a session label
whose online runners were all busy while the gui label moved. They take the gui
label only from their own idle read (mac_runner: cmux_next_media_runner.py
--idle-now --gui-only), else Blacksmith macOS, whatever vars.CI_SESSION_LABEL says:
with the office minis dark on 2026-11-10 every base autofix export queued on the
gui label until the rescue cancelled it, and the settings export stayed stale.
"""
from __future__ import annotations

import importlib.util
import json
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "tests"))
from test_seed_derived_data import evaluate, github_context  # noqa: E402
import workflow_jobs  # noqa: E402

PR_XCODE = "/Applications/Xcode_26.6.app"
GUI = "glaeda-gui-std-xcode-26.6"
SESSION = "glaeda-session-std-xcode-26.6"
RUNNER_POOLS = json.loads((ROOT / ".github" / "runners.json").read_text(encoding="utf-8"))["pools"]
FALLBACK = RUNNER_POOLS["macos_26"]["members"][0]


def evaluate_runs_on(expression: str, context: dict):
    """Evaluate a route after resolving its declared pool member.

    The shared expression evaluator handles the Actions subset used by the
    older routes, but not property access after ``fromJSON``. Resolve this
    declared pool before evaluating so branch ordering remains under test.
    """
    label = RUNNER_POOLS["macos_26"]["members"][0]
    return evaluate(expression.replace("fromJSON(vars.RUNNER_POOLS).macos_26", f"'{label}'"), context)


def load_media_runner():
    # Imported by name, never loaded by path: one module object per file, so a test that patches it
    # patches what every other test reads (tests/test_script_module_loads.py).
    if str(ROOT / "scripts/ci") not in sys.path:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
    import cmux_next_media_runner
    return cmux_next_media_runner


media = load_media_runner()


def pick(slots: str, **overrides):
    args = {"same_repo": True, "owned": "1", "owned_slots": slots, "pr_xcode_app": PR_XCODE, **overrides}
    return media.pick(**args)[0]


class MediaTourRunner(unittest.TestCase):
    def test_the_gui_label_until_a_session_count_exists(self):
        # Today's CI_OWNED_POOL_SLOTS has no session count: the tour keeps the gui label.
        self.assertEqual(pick('{"std": 42, "root-std": 19, "gui-std": 10}'), GUI)
        self.assertEqual(pick('{"std": 42, "root-std": 19, "gui-std": 10, "session-std": 20}'), SESSION)
        self.assertEqual(pick(f'{{"std": 42, "gui-std": 10, "{SESSION}": 20}}'), SESSION)
        # Session runners alone can run the tour.
        self.assertEqual(pick('{"std": 42, "session-std": 10}'), SESSION)
        self.assertEqual(pick('{"std": 42}'), "")

    def test_untrusted_or_off_never_takes_an_owned_label(self):
        slots = '{"std": 42, "gui-std": 10, "session-std": 20}'
        self.assertEqual(pick(slots, same_repo=False), "")
        self.assertEqual(pick(slots, owned="0"), "")
        self.assertEqual(pick(slots, pr_xcode_app=""), "")


class MediaTourRunnerReadsTheCensus(unittest.TestCase):
    """cmux-next-media.yml run 46210841329 (2026-11-29 01:22Z), and every nightly tour from 2026-11-28: the lane's
    Xcode pin was 27.2, CI_OWNED_POOL_SLOTS named only xcode-26.6 labels, and the tour was skipped ("no owned
    pool has session or gui runners in CI_OWNED_POOL_SLOTS") while the census held 27.2 session and gui runners
    online. The census decides; the variable is only its fallback."""

    PIN = "/Applications/Xcode_27.2.app"
    SLOTS = ('{"glaeda-std-xcode-26.6": 60, "glaeda-light-xcode-26.6": 23, "glaeda-root-std-xcode-26.6": 23, '
             '"glaeda-root-light-xcode-26.6": 7, "glaeda-ios-sim": 36, "glaeda-gui-std-xcode-26.6": 10}')

    @staticmethod
    def runner(labels, status="online", busy=True):
        return {"id": 1, "name": "r", "os": "macOS", "status": status, "busy": busy,
                "labels": [{"name": label} for label in ["self-hosted", "macOS", *labels]]}

    def pick(self, runners):
        return media.pick(same_repo=True, owned="1", owned_slots=self.SLOTS, pr_xcode_app=self.PIN, runners=runners)

    def test_the_stale_variable_alone_skips_the_tour(self):
        label, reason = self.pick(None)
        self.assertEqual(label, "")
        self.assertIn("CI_OWNED_POOL_SLOTS", reason)

    def test_an_online_session_runner_on_the_pin_takes_the_tour(self):
        busy_session = self.runner(["glaeda-session-std-xcode-27.2", "glaeda-gui-std-xcode-27.2"])
        label, reason = self.pick([busy_session])
        self.assertEqual(label, "glaeda-session-std-xcode-27.2")
        self.assertIn("online now", reason)

    def test_a_gui_runner_without_a_session_label_takes_it(self):
        self.assertEqual(self.pick([self.runner(["glaeda-gui-light-xcode-27.2"])])[0], "glaeda-gui-light-xcode-27.2")

    def test_offline_or_other_pin_runners_never_count(self):
        runners = [self.runner(["glaeda-session-std-xcode-27.2"], status="offline"),
                   self.runner(["glaeda-session-std-xcode-26.6", "glaeda-gui-std-xcode-26.6"])]
        label, reason = self.pick(runners)
        self.assertEqual(label, "")
        self.assertIn("online now", reason)

    def test_the_cli_reads_the_census_from_the_environment(self):
        import base64, gzip, os, subprocess  # noqa: E401
        script = ROOT / "scripts" / "ci" / "cmux_next_media_runner.py"
        sentinel = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "POOL_OWNED": "1", "PR_XCODE_APP": self.PIN,
                    "OWNED_SLOTS": self.SLOTS, "GITHUB_REPOSITORY": "manaflow-ai/cmux", "CI_RUNNER_STATE": "not-a-census"}
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env=sentinel)
        self.assertEqual(done.returncode, 0, done.stderr)
        # The controller grant owns placement, so a missing census does not change the grant labels.
        self.assertIn('runs_on=["cmux-mac","cmux-gui-ready","xcode-26.6"]\n', done.stdout)
        self.assertIn("the CI controller grants a GUI session", done.stdout)


    def test_a_census_ten_minutes_old_still_decides(self):
        """Run 46217839956: the census was 576 s old, past the pool's 5 min, and the tour fell back and skipped."""
        import base64, datetime as dt, gzip, json  # noqa: E401
        generated = dt.datetime(2026, 11, 29, 2, 43, 58, tzinfo=dt.timezone.utc)
        doc = {"schema": "runner-state/v1", "repository": "manaflow-ai/cmux", "complete": True,
               "generated_at": "2026-11-29T02:43:58Z", "repository_runners": [], "scale_sets": {},
               "runner_groups": {"glaeda-minis": [self.runner(["glaeda-session-std-xcode-27.2"])]}}
        raw = base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()
        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "CI_RUNNER_STATE": raw}
        runners = media.census(env, now=generated + dt.timedelta(seconds=576))
        self.assertIsNotNone(runners)
        self.assertEqual(self.pick(runners)[0], "glaeda-session-std-xcode-27.2")
        self.assertIsNone(media.census(env, now=generated + dt.timedelta(seconds=media.CENSUS_MAX_AGE_SECONDS + 60)))

class AutofixActionExports(unittest.TestCase):
    # Each workflow's job that reads the idle gui runner for its Mac exports.
    WORKFLOWS = {"cmux-next-pr-autofix.yml": "action-areas", "cmux-next-base-autofix.yml": "pushed-exports"}

    def runs_on(self, name: str) -> str:
        workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
        cells = workflow_jobs.runs_on_cells(workflow["jobs"]["action-exports"])
        self.assertIsNotNone(cells, f"{name}: a runs-on matrix nothing resolves")
        self.assertEqual(len(cells), 1, cells)
        return cells[0]

    def context(self, name: str, mac_runner: str = GUI, **variables) -> dict:
        context = github_context("pull_request", ref="refs/pull/1/merge", **{"CI_PR_POOL_OWNED": "1", **variables})
        context["vars"].pop("MACOS_RUNNER_PR")
        context["github"].update(repository="manaflow-ai/cmux",
                                 event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}}}})
        context["needs"] = {self.WORKFLOWS[name]: {"outputs": {"mac_runner": mac_runner}}}
        return context

    def test_the_gui_label_whatever_ci_session_label_says(self):
        for name in self.WORKFLOWS:
            runs_on = self.runs_on(name)
            with self.subTest(workflow=name):
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name)), GUI)
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, CI_SESSION_LABEL="0")), GUI)
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, CI_SESSION_LABEL="1")), GUI)
                self.assertNotIn(SESSION, runs_on)
                # Owned pools off keeps the hosted fallback whatever the session switch says.
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, CI_PR_POOL_OWNED="0", CI_SESSION_LABEL="1")),
                                 FALLBACK)
                other = self.context(name, CI_SESSION_LABEL="1")
                other["github"]["repository_owner"] = "someone"
                self.assertEqual(evaluate_runs_on(runs_on, other), "macos-26")

    def test_no_idle_gui_runner_takes_blacksmith_at_once(self):
        # 2026-11-10: the office minis were dark; a job queued on the gui label never ran.
        for name in self.WORKFLOWS:
            runs_on = self.runs_on(name)
            with self.subTest(workflow=name):
                self.assertNotIn("glaeda-", runs_on)
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, mac_runner="")), FALLBACK)
                missing = self.context(name)
                missing["needs"] = {}
                self.assertEqual(evaluate_runs_on(runs_on, missing), FALLBACK)

    def test_each_workflow_reads_the_idle_gui_runner(self):
        for name, job in self.WORKFLOWS.items():
            workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
            steps = workflow["jobs"][job]["steps"]
            pick = next(step for step in steps if step.get("id") == "mac-runner")
            with self.subTest(workflow=name):
                self.assertIn("cmux_next_media_runner.py\" --same-repo true --idle-now --gui-only"
                              if name == "cmux-next-pr-autofix.yml" else
                              "cmux_next_media_runner.py --same-repo true --idle-now --gui-only", pick["run"])
                self.assertTrue(pick.get("continue-on-error"))
                if name == "cmux-next-pr-autofix.yml":
                    # The job's sparse checkout leaves scripts/ci out; restore needs the flag to find it
                    # (review of #40722 at 449788fc, F1).
                    placement = next(step for step in steps if step.get("id") == "placement")
                    self.assertIn("restore --ignore-skip-worktree-bits", placement["run"])
                    # It lists single scripts/ci files (the router's inputs), never the whole directory.
                    sparse = workflow["jobs"][job]["steps"][0]["with"]["sparse-checkout"].split()
                    self.assertNotIn("scripts/ci", sparse)
                    self.assertNotIn("scripts/ci/", sparse)
                self.assertEqual(workflow["jobs"][job]["outputs"]["mac_runner"],
                                 "${{ steps.mac-runner.outputs.runs_on }}")


def runner(name: str, *labels: str, busy: bool = False, status: str = "online") -> dict:
    return {"name": name, "status": status, "busy": busy, "labels": [{"name": label} for label in labels]}


class IdleGuiOnly(unittest.TestCase):
    """--gui-only (the autofix Mac exports): an idle gui runner, never the session label."""

    def pick(self, runners, **overrides):
        options = dict(same_repo=True, owned="1", pr_xcode_app=PR_XCODE, runners=runners, gui_only=True)
        options.update(overrides)
        return media.pick_idle(**options)

    def test_an_idle_gui_runner_never_the_session_label(self):
        both = [runner("a", "glaeda-std-xcode-26.6", SESSION), runner("b", "glaeda-std-xcode-26.6", GUI, SESSION)]
        self.assertEqual(self.pick(both)[0], GUI)
        # Without --gui-only the same runners give the session label (the visual gate's rule).
        self.assertEqual(self.pick(both, gui_only=False)[0], SESSION)
        self.assertEqual(self.pick([runner("a", SESSION)])[0], "")

    def test_dark_busy_or_unread_runners_place_nothing(self):
        dark = [runner("a", GUI, status="offline"), runner("b", GUI, busy=True)]
        label, reason = self.pick(dark)
        self.assertEqual(label, "")
        self.assertIn("gui", reason)
        self.assertEqual(self.pick(None)[0], "")
        self.assertEqual(self.pick([runner("a", GUI)], owned="0")[0], "")
        self.assertEqual(self.pick([runner("a", GUI)], same_repo=False)[0], "")

    def test_the_cli_needs_idle_now(self):
        import subprocess
        script = ROOT / "scripts" / "ci" / "cmux_next_media_runner.py"
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--gui-only"],
                              capture_output=True, text=True, timeout=60)
        self.assertNotEqual(done.returncode, 0)
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--idle-now", "--gui-only"],
                              capture_output=True, text=True, timeout=60,
                              env={"PATH": "/usr/bin:/bin", "POOL_OWNED": "1", "PR_XCODE_APP": PR_XCODE})
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("runs_on=\n", done.stdout)


class MediaTourPicksTheXcodeWithGuiRunners(unittest.TestCase):
    """cmux-next-media.yml runs 46407060369 and 46409970234 (2026-11-30): the pin was 27.2, every gui label was
    xcode-26.6 (glaeda-gui-std-xcode-26.6: 10) and the only 27.2 label a plain std slot, so the tour was skipped.
    The tour builds both trees with the Xcode whose gui or session labels have runners."""

    PIN = "/Applications/Xcode_27.2.app"
    SLOTS = '{"glaeda-std-xcode-26.6": 60, "glaeda-gui-std-xcode-26.6": 10, "glaeda-std-xcode-27.2": 1}'

    def xcode(self, slots=SLOTS, runners=None, floor_major=26, **overrides):
        args = {"same_repo": True, "owned": "1", "owned_slots": slots, "pr_xcode_app": self.PIN,
                "runners": runners, "floor_major": floor_major, **overrides}
        return media.tour_xcode_app(**args)

    @staticmethod
    def runner(labels):
        return {"id": 1, "name": "r", "os": "macOS", "status": "online", "busy": True,
                "labels": [{"name": label} for label in ["self-hosted", "macOS", *labels]]}

    def test_the_incident_slots_tour_on_the_26_6_gui_runners(self):
        app, note = self.xcode()
        self.assertEqual(app, "/Applications/Xcode_26.6.app")
        self.assertIn("Xcode 26.6", note)
        self.assertEqual(media.pick(same_repo=True, owned="1", owned_slots=self.SLOTS, pr_xcode_app=app)[0],
                         "glaeda-gui-std-xcode-26.6")

    def test_the_pin_wins_while_its_gui_label_has_runners(self):
        slots = '{"glaeda-std-xcode-27.2": 4, "glaeda-gui-std-xcode-27.2": 4, "glaeda-gui-std-xcode-26.6": 10}'
        self.assertEqual(self.xcode(slots), (self.PIN, ""))

    def test_the_census_decides_and_the_newest_online_version_wins(self):
        runners = [self.runner(["glaeda-std-xcode-27.2"]), self.runner(["glaeda-gui-std-xcode-26.6"]),
                   self.runner(["glaeda-session-light-xcode-26.7"])]
        self.assertEqual(self.xcode(runners=runners)[0], "/Applications/Xcode_26.7.app")

    def test_a_version_the_tip_cannot_build_with_is_never_taken(self):
        app, note = self.xcode(floor_major=27)
        self.assertEqual(app, self.PIN)
        self.assertIn("set-owned-slots.sh", note)

    def test_no_gui_runner_anywhere_names_the_operator_command(self):
        app, note = self.xcode('{"glaeda-std-xcode-27.2": 1}')
        self.assertEqual(app, self.PIN)
        self.assertIn(media.SET_OWNED_SLOTS, note)

    def test_untrusted_or_off_keeps_the_pin(self):
        self.assertEqual(self.xcode(same_repo=False), (self.PIN, ""))
        self.assertEqual(self.xcode(owned="0"), (self.PIN, ""))

    def test_the_floor_is_the_repo_xcode_version(self):
        self.assertEqual(media.xcode_floor_major(), int((ROOT / ".xcode-version").read_text().split(".")[0]))

    def test_the_cli_writes_the_tour_xcode_and_the_pick(self):
        import subprocess
        script = ROOT / "scripts" / "ci" / "cmux_next_media_runner.py"
        env = {"PATH": "/usr/bin:/bin", "POOL_OWNED": "1", "PR_XCODE_APP": self.PIN, "OWNED_SLOTS": self.SLOTS}
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--xcode-only"],
                              capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "xcode_app=/Applications/Xcode_26.6.app\n")
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env=env)
        self.assertIn('runs_on=["cmux-mac","cmux-gui-ready","xcode-26.6"]\n', done.stdout)
        self.assertIn("the CI controller grants a GUI session", done.stdout)
        self.assertIn("xcode_app=/Applications/Xcode_26.6.app\n", done.stdout)
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60,
                              env={**env, "OWNED_SLOTS": '{"glaeda-std-xcode-27.2": 1}'})
        self.assertIn('runs_on=["cmux-mac","cmux-gui-ready","xcode-27.2"]\n', done.stdout)
        # No Xcode with gui runners: the error names the operator command, and the tour still asks the
        # controller for a GUI session on a Mac with the pin.
        self.assertIn("::error title=media tour Xcode::", done.stderr)
        self.assertIn("set-owned-slots.sh", done.stderr)
        # A fork head or owned Macs off: no grant.
        done = subprocess.run([sys.executable, str(script), "--same-repo", "false", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env=env)
        self.assertIn("runs_on=\n", done.stdout)
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env={**env, "POOL_OWNED": "0"})
        self.assertIn("runs_on=\n", done.stdout)

    def test_the_workflow_builds_with_the_tour_xcode(self):
        text = (ROOT / ".github/workflows/cmux-next-media.yml").read_text()
        self.assertIn("--xcode-only", text)
        self.assertIn('${TOUR_XCODE:+--xcode "$TOUR_XCODE"}', text)
        self.assertIn("xcode_app: ${{ steps.pick.outputs.xcode_app }}", text)
        self.assertIn("CMUX_CI_XCODE_APP: ${{ needs.route.outputs.xcode_app ||", text)
        self.assertIn("PR_XCODE_APP: ${{ steps.xcode.outputs.xcode_app ||", text)


if __name__ == "__main__":
    unittest.main()
