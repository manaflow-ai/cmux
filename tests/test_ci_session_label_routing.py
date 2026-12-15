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
label only from their own idle read, else Blacksmith macOS, whatever vars.CI_SESSION_LABEL says.

CI v2 step 9 (hq#49042): the tour and the autofix Mac exports no longer pick a runner. They ask the CI
controller for `cmux-mac` plus `cmux-gui-ready`, which it grants only on a console carrier with a granted
CuaDriver, one display job per GUI user session, never a whole Mac.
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
# The controller's GUI grant as a workflow writes it, and the stand-in the shared evaluator returns for it.
# 2026-12-11: the grant's cmux-mac,cmux-gui-ready set had no carrier for 375+ min (5 jobs, ci-label-watch "dead"; also
# 292 min on 12-09), so GUI jobs ask RFD 0185's mac-gui, which live GUI-session runners carry.
GUI_GRANT_EXPR = "'mac-gui'"
GUI_GRANT = "mac-gui"


def evaluate_runs_on(expression: str, context: dict):
    """Evaluate a route after resolving its declared pool member.

    The shared expression evaluator handles the Actions subset used by the
    older routes, but not property access after ``fromJSON``. Resolve this
    declared pool before evaluating so branch ordering remains under test.
    """
    label = RUNNER_POOLS["macos_26"]["members"][0]
    expression = expression.replace(GUI_GRANT_EXPR, f"'{GUI_GRANT}'")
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
        # An unreadable census falls back to the variable; the 27.2 pin builds with the slots' Xcode 26.6 (#66530),
        # and the controller grants a GUI session on a Mac that has it.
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
    # Each workflow's job that used to read an idle gui runner for its Mac exports.
    WORKFLOWS = {"cmux-next-pr-autofix.yml": "action-areas", "cmux-next-base-autofix.yml": "pushed-exports"}

    def runs_on(self, name: str) -> str:
        workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
        cells = workflow_jobs.runs_on_cells(workflow["jobs"]["action-exports"])
        self.assertIsNotNone(cells, f"{name}: a runs-on matrix nothing resolves")
        self.assertEqual(len(cells), 1, cells)
        return cells[0]

    def context(self, name: str, **variables) -> dict:
        context = github_context("pull_request", ref="refs/pull/1/merge", **{"CI_PR_POOL_OWNED": "1", **variables})
        context["vars"].pop("MACOS_RUNNER_PR")
        context["github"].update(repository="manaflow-ai/cmux",
                                 event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}}}})
        context["needs"] = {self.WORKFLOWS[name]: {"outputs": {}}}
        return context

    def test_the_controller_grants_a_gui_session_whatever_ci_session_label_says(self):
        for name in self.WORKFLOWS:
            runs_on = self.runs_on(name)
            with self.subTest(workflow=name):
                self.assertIn(GUI_GRANT_EXPR, runs_on)
                self.assertNotIn("glaeda-", runs_on)
                self.assertNotIn("mac_runner", runs_on)
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name)), GUI_GRANT)
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, CI_SESSION_LABEL="1")), GUI_GRANT)
                # Owned pools off keeps the hosted fallback whatever the session switch says.
                self.assertEqual(evaluate_runs_on(runs_on, self.context(name, CI_PR_POOL_OWNED="0", CI_SESSION_LABEL="1")),
                                 FALLBACK)
                other = self.context(name, CI_SESSION_LABEL="1")
                other["github"]["repository_owner"] = "someone"
                self.assertEqual(evaluate_runs_on(runs_on, other), "macos-26")

    def test_no_workflow_picks_a_runner_itself(self):
        for name, job in self.WORKFLOWS.items():
            workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
            steps = workflow["jobs"][job]["steps"]
            with self.subTest(workflow=name):
                self.assertFalse([s for s in steps if s.get("id") in ("mac-runner", "route-token", "route-token-bot")])
                self.assertNotIn("mac_runner", workflow["jobs"][job].get("outputs", {}))
                self.assertNotIn("cmux_next_media_runner.py", (WORKFLOWS / name).read_text(encoding="utf-8"))
                if name == "cmux-next-pr-autofix.yml":
                    # The grant switch's base scripts: restore needs the flag to find them past the sparse
                    # checkout (review of #40722 at 449788fc, F1), which lists single files, never scripts/ci.
                    placement = next(step for step in steps if step.get("id") == "placement")
                    self.assertIn("restore --ignore-skip-worktree-bits", placement["run"])
                    sparse = workflow["jobs"][job]["steps"][0]["with"]["sparse-checkout"].split()
                    self.assertNotIn("scripts/ci", sparse)
                    self.assertNotIn("scripts/ci/", sparse)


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
        # No Xcode with gui runners: the error names the operator command, and the tour still asks the
        # controller for a GUI session on a Mac with the pin.
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60,
                              env={**env, "OWNED_SLOTS": '{"glaeda-std-xcode-27.2": 1}'})
        self.assertIn('runs_on=["cmux-mac","cmux-gui-ready","xcode-27.2"]\n', done.stdout)
        self.assertIn("::error title=media tour Xcode::", done.stderr)
        self.assertIn("set-owned-slots.sh", done.stderr)
        # A fork head or owned Macs off: no grant.
        done = subprocess.run([sys.executable, str(script), "--same-repo", "false", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env=env)
        self.assertIn("runs_on=\n", done.stdout)
        done = subprocess.run([sys.executable, str(script), "--same-repo", "true", "--force-mac"],
                              capture_output=True, text=True, timeout=60, env={**env, "POOL_OWNED": "0"})
        self.assertIn("runs_on=\n", done.stdout)

    def test_the_tour_runs_on_the_controllers_grant(self):
        text = (ROOT / ".github/workflows/cmux-next-media.yml").read_text()
        self.assertIn("|| needs.route.outputs.runs_on }}", text)
        self.assertIn("scripts/ci/mac_grants.py", text)

    def test_the_workflow_builds_with_the_tour_xcode(self):
        text = (ROOT / ".github/workflows/cmux-next-media.yml").read_text()
        self.assertIn("--xcode-only", text)
        self.assertIn('${TOUR_XCODE:+--xcode "$TOUR_XCODE"}', text)
        self.assertIn("xcode_app: ${{ steps.pick.outputs.xcode_app }}", text)
        self.assertIn("CMUX_CI_XCODE_APP: ${{ needs.route.outputs.xcode_app ||", text)
        self.assertIn("PR_XCODE_APP: ${{ steps.xcode.outputs.xcode_app ||", text)



class UnifiedMacGuiCollapse(unittest.TestCase):
    """RFD 0185 / Borg label collapse: when an online office runner carries mac-gui, pr_runner_pool.gui_runner()
    and cmux_next_media_runner pick mac-gui instead of the narrow glaeda-gui-*-xcode-* subset."""

    PIN = "/Applications/Xcode_27.2.app"

    def test_pr_runner_pool_gui_runner_prefers_mac_gui_over_versioned_subset(self):
        import pr_runner_pool as pool
        office_mac_gui = runner("mini-1", "glaeda-std-xcode-27.2", "glaeda-root-std-xcode-27.2", "mac-gui")
        aws_mac_gui = runner("aws-1", "glaeda-aws-std-xcode-27.2", "mac-gui")
        slots = pool.routing_slots(None, self.PIN, [office_mac_gui, aws_mac_gui])
        self.assertEqual(slots.get("mac-gui"), 1)
        choice = pool.Choice(runner="glaeda-std-xcode-27.2", root_runner="glaeda-root-std-xcode-27.2",
                             xcode_app=self.PIN, reason="test")
        self.assertEqual(pool.gui_runner(choice, slots), "mac-gui")
        aws_choice = pool.Choice(runner="glaeda-aws-std-xcode-27.2", root_runner="glaeda-aws-root-std-xcode-27.2",
                                 xcode_app=self.PIN, reason="test")
        self.assertEqual(pool.gui_runner(aws_choice, slots), "")

    def test_media_runner_pick_and_pick_idle_prefer_office_mac_gui(self):
        office_busy = runner("mini-1", "mac-gui", "glaeda-gui-std-xcode-27.2", busy=True)
        office_idle = runner("mini-2", "mac-gui")
        aws_idle = runner("aws-1", "glaeda-aws-std-xcode-27.2", "mac-gui")
        label, reason = media.pick(same_repo=True, owned="1", owned_slots="{}", pr_xcode_app=self.PIN,
                                   runners=[office_busy])
        self.assertEqual(label, "mac-gui")
        self.assertIn("mac-gui", reason)
        # AWS runners carrying mac-gui add no office GUI capacity.
        label_aws, _ = media.pick(same_repo=True, owned="1", owned_slots="{}", pr_xcode_app=self.PIN,
                                  runners=[aws_idle])
        self.assertEqual(label_aws, "")
        # pick_idle prefers idle office mac-gui for both visual gate and --gui-only exports.
        for gui_only in (False, True):
            idle_label, _ = media.pick_idle(same_repo=True, owned="1", pr_xcode_app=self.PIN,
                                            runners=[office_busy, aws_idle, office_idle], gui_only=gui_only)
            self.assertEqual(idle_label, "mac-gui")
        idle_none, _ = media.pick_idle(same_repo=True, owned="1", pr_xcode_app=self.PIN,
                                       runners=[office_busy, aws_idle], gui_only=True)
        self.assertEqual(idle_none, "")

if __name__ == "__main__":
    unittest.main()
