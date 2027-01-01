#!/usr/bin/env python3
"""launch_tti_check.fresh_copy and updated_copy: a cold round's copy goes to a new folder, never back into the path the app just ran
from. On 2026-11-20 (cmuxterm-hq run 44723138688) the re-copy in place hit "Operation not permitted" on every file
of the bundle on a remote mini, every cold round failed, and the three launch-to-interaction rows read STALE.

No Mac: `ditto` is replaced by a copy. So this proves where the copy goes and what is removed, NOT how macOS treats a
launched bundle's path.
Run: python3 -I scripts/ci/test_launch_tti_check.py"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import launch_tti_check as M  # noqa: E402


def fake_ditto(argv, **_):
    shutil.copytree(argv[1], argv[2], symlinks=True)
    return subprocess.CompletedProcess(argv, 0)


class FreshCopy(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="tti-fresh-copy-test-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.pristine = self.root / "pristine.noindex" / "cmux NIGHTLY.app"
        (self.pristine / "Contents" / "MacOS").mkdir(parents=True)
        (self.pristine / "Contents" / "MacOS" / "cmux").write_text("new")
        self.app = self.root / "app" / "cmux NIGHTLY.app"
        (self.app / "Contents" / "MacOS").mkdir(parents=True)
        (self.app / "Contents" / "MacOS" / "cmux").write_text("launched")

    def test_the_copy_goes_to_a_new_folder_and_the_launched_copy_is_removed(self):
        with mock.patch.object(M.subprocess, "run", fake_ditto):
            new = M.fresh_copy(self.app, self.pristine, 2)
        self.assertEqual(new, self.root / "app-cold-2" / "cmux NIGHTLY.app")
        self.assertEqual((new / "Contents" / "MacOS" / "cmux").read_text(), "new")
        self.assertFalse(self.app.exists())

    def test_each_cold_round_gets_its_own_folder(self):
        with mock.patch.object(M.subprocess, "run", fake_ditto):
            first = M.fresh_copy(self.app, self.pristine, 1)
            second = M.fresh_copy(first, self.pristine, 3)
        self.assertNotEqual(first.parent, second.parent)
        self.assertTrue(second.exists())
        self.assertFalse(first.exists())

    def test_a_launched_copy_that_cannot_be_removed_does_not_fail_the_round(self):
        def refuse(path, ignore_errors=False, **_):
            if not ignore_errors:
                raise PermissionError(1, "Operation not permitted", str(path))
        with mock.patch.object(M.subprocess, "run", fake_ditto), mock.patch.object(M.shutil, "rmtree", refuse):
            new = M.fresh_copy(self.app, self.pristine, 1)
        self.assertTrue(new.exists())

    def test_a_failed_copy_raises_for_the_round_to_report(self):
        def fail(argv, **_):
            raise subprocess.CalledProcessError(1, argv)
        with mock.patch.object(M.subprocess, "run", fail):
            with self.assertRaises(subprocess.SubprocessError):
                M.fresh_copy(self.app, self.pristine, 1)


    def test_the_update_copy_is_prewarmed_in_a_staging_folder_then_renamed_into_place(self):
        seen = []

        def prewarm(app, env):
            seen.append((app, (app / "Contents" / "MacOS" / "cmux").read_text(), env))
            return {"runs": [], "frameworks": {"files": 0, "pages": 0}}
        with mock.patch.object(M.subprocess, "run", fake_ditto), mock.patch.object(M, "staged_update_prewarm", prewarm):
            new, record = M.updated_copy(self.app, self.pristine, 4, {"HOME": "h"})
        self.assertEqual(seen, [(self.root / "app-cold-stage-4" / "cmux NIGHTLY.app", "new", {"HOME": "h"})])
        self.assertEqual(new, self.root / "app-cold-4" / "cmux NIGHTLY.app")
        self.assertEqual((new / "Contents" / "MacOS" / "cmux").read_text(), "new")
        self.assertEqual(record, {"runs": [], "frameworks": {"files": 0, "pages": 0}})
        self.assertFalse((self.root / "app-cold-stage-4").exists())
        self.assertFalse(self.app.exists())


class FirstKeyReading(unittest.TestCase):
    """hq#22681: a terminal round that took no key names what the app's key hold read of the probe's key."""

    def test_a_lost_key_names_the_holds_reading(self):
        marks = {M.PROBE_TYPED: 1032.5, "terminal.first_key.terminal_not_live_terminal": 1032.9}
        out = M.round_failures("terminal", "in_app", {"input_ms": None}, marks, 30)
        self.assertEqual(out, ["the terminal took no key within 30 s (in_app); its key hold read terminal_not_live_terminal"])

    def test_without_the_mark_the_failure_reads_as_before(self):
        out = M.round_failures("terminal", "in_app", {"input_ms": None}, {M.PROBE_TYPED: 1032.5}, 30)
        self.assertEqual(out, ["the terminal took no key within 30 s (in_app)"])


class UpdaterOff(unittest.TestCase):
    """Every copy the check starts (the cold_install round's fresh copy of an older build included) has the app's
    updater off: on 2026-11-22 a cold_install copy saw a newer build, downloaded it, and Sparkle's installer asked
    the fleet Mac for an administrator password. The run's environment is the smoke's fresh_env."""

    def test_the_measured_launch_environment_turns_the_updater_off(self):
        import fresh_home_launch_smoke as smoke
        root = Path(tempfile.mkdtemp(prefix="tti-updater-off-test-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        env = smoke.fresh_env(root, root / "s.sock", 3)
        for path in ("in_app", "posted"):
            self.assertEqual(M.launch_env(env, root / "probe.csv", path)["CMUX_DISABLE_AUTO_UPDATE"], "1")


class NewProcessFound(unittest.TestCase):
    """`open` starts the copy at its resolved path: a copy under /tmp runs as /private/tmp/... in ps, and a match on the
    path as given alone found no new process on every `open` round (nightly dogfood launch tti, 2026-11-26)."""

    def test_a_process_at_the_resolved_path_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = Path(tmp) / "real"
            (real / "cmux NIGHTLY.app" / "Contents" / "MacOS").mkdir(parents=True)
            link = Path(tmp) / "link"
            link.symlink_to(real)
            executable = link / "cmux NIGHTLY.app" / "Contents" / "MacOS" / "cmux"
            resolved = os.path.realpath(executable)
            self.assertNotEqual(resolved, str(executable))
            ps = f"  101 {resolved}\n  102 /Applications/Other.app/Contents/MacOS/cmux\n  103 {executable}\n"
            self.assertEqual(M.pids_running(ps, M.executable_paths(executable)), {101, 103})


class FakeProcess:
    def __init__(self, status=None):
        self.status, self.killed = status, False

    def poll(self):
        return self.status

    def kill(self):
        self.killed, self.status = True, -9

    def wait(self, timeout=None):
        return self.status


class RecoverApp(unittest.TestCase):
    """recover_app: after a round leaves no tracked app (cmuxterm-hq job 140156243595: round 1 of 51 failed to launch
    and the plan stopped, every NOW launch-to-interaction row null), the run brings the copy up once and goes on.
    No Mac: the socket, ps and the launch are faked, so this proves the order of steps, NOT a real relaunch."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="tti-recover-test-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.app = self.root / "app" / "cmux NIGHTLY.app"
        self.inst = M.rr.Instance(str(self.root / "sock"), str(self.app), str(self.root))
        self.calls = []
        self.answers = []
        self.pids = set()
        read, write = os.pipe()
        os.close(write)
        os.set_blocking(read, False)
        self.fd = read

    def call(self, sock, method, params=None, timeout=None):
        self.calls.append((method, (params or {}).get("action")))
        if method == "system.ping":
            return {} if (self.answers.pop(0) if self.answers else False) else {"error": "no socket"}
        self.pids.clear()  # the quit ends the untracked instance
        return {}

    def run_recover(self, process):
        launched = []

        def launch(app, env, log):
            launched.append(app)
            return process, self.fd, -1
        with mock.patch.object(M.rr, "call", self.call), \
                mock.patch.object(M.rr, "launch", launch), \
                mock.patch.object(M.rr, "wait", lambda pred, timeout, step: pred()), \
                mock.patch.object(M, "running_pids", lambda exe: set(self.pids)), \
                mock.patch("fresh_home_launch_smoke.bundle_info", lambda app: ("id", "cmux")), \
                mock.patch.object(M.os, "kill", lambda pid, sig: self.calls.append(("kill", pid))):
            got = M.recover_app(self.inst, self.app, {"HOME": str(self.root)}, self.root)
        return got, launched

    def test_an_untracked_instance_is_quit_before_the_one_launch(self):
        self.answers = [True, True]  # the orphan answers, then the relaunched app answers
        self.pids = {4242}
        process = FakeProcess()
        (got, why), launched = self.run_recover(process)
        self.assertIs(got, process)
        self.assertIsNone(why)
        self.assertEqual(launched, [self.app])
        self.assertIn(("action.run", "quitKeepSessions"), self.calls)
        self.assertNotIn(("kill", 4242), self.calls)

    def test_nothing_up_launches_once_and_returns_the_process(self):
        self.answers = [False, True]
        process = FakeProcess()
        (got, why), launched = self.run_recover(process)
        self.assertIs(got, process)
        self.assertEqual(len(launched), 1)
        self.assertNotIn(("action.run", "quitKeepSessions"), self.calls)

    def test_a_launch_that_never_answers_is_killed_and_named(self):
        self.answers = [False, False]
        process = FakeProcess()
        (got, why), _ = self.run_recover(process)
        self.assertIsNone(got)
        self.assertTrue(process.killed)
        self.assertIn("never answered", why)

    def test_a_launch_that_raises_is_named(self):
        def boom(app, env, log):
            raise OSError("exec format error")
        self.answers = [False]
        with mock.patch.object(M.rr, "call", self.call), mock.patch.object(M.rr, "launch", boom), \
                mock.patch.object(M, "running_pids", lambda exe: set()), \
                mock.patch("fresh_home_launch_smoke.bundle_info", lambda app: ("id", "cmux")):
            got, why = M.recover_app(self.inst, self.app, {"HOME": str(self.root)}, self.root)
        self.assertIsNone(got)
        self.assertIn("exec format error", why)


class RoundMarks(unittest.TestCase):
    def test_marks_omitted_from_the_round_log_are_in_the_artifact(self):
        marks = {f"cef.step.s{i:03d}": i for i in range(M.KEPT_MARKS_MAX + 1)}
        marks.update(first_terminal_frame=210, terminal_echo=220)
        marks["terminal.attach_end"] = 218
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            stream = out / "marks.txt"
            stream.write_text("".join(f"{name} {ms}\n" for name, ms in marks.items()), encoding="utf-8")
            process = mock.Mock(pid=123)
            process.poll.return_value = None
            args = SimpleNamespace(input="in_app", load="none", launch="open", launch_delay_ms=0,
                                   settle=1, load_runner=mock.Mock(), max_load_per_core=0.5, load_wait=0, out=tmp)
            with mock.patch.multiple(
                M, put_front=mock.Mock(return_value=None), quit_app=mock.Mock(return_value=None),
                ls_launch=mock.Mock(return_value=(process, os.open(stream, os.O_RDONLY))),
                activate=mock.Mock(), process_start_uptime_ns=mock.Mock(return_value=None),
                launch_row_binders=mock.Mock(return_value=None),
            ), mock.patch.object(M.rr, "safe_print") as log:
                row, _, _ = M.round_once(7, "warm", "terminal", process, None, out / "cmux.app", out,
                                         {"HOME": tmp}, {}, SimpleNamespace(access=False), args, out)
            self.assertEqual([], row["failures"])
            logged = json.loads(log.call_args.args[0].removeprefix("TTI-ROUND "))
            self.assertEqual(M.KEPT_MARKS_MAX, len(logged["marks"]))
            self.assertNotIn("terminal.attach_end", logged["marks"])
            self.assertEqual(logged, row)
            self.assertEqual(marks, json.loads((out / "marks-round7.json").read_text(encoding="utf-8")))


class RoundFits(unittest.TestCase):
    """The plan stops starting rounds before the workflow step's bound kills it with no TTI line (4 legs of
    2026-11-27 ran 30m13s and printed none)."""

    def test_a_round_starts_while_one_as_slow_as_the_slowest_ends_by_the_deadline(self):
        self.assertTrue(M.round_fits(began=0.0, now=1000.0, slowest=60.0, deadline_s=1500.0))
        self.assertTrue(M.round_fits(began=0.0, now=1440.0, slowest=60.0, deadline_s=1500.0))
        self.assertFalse(M.round_fits(began=0.0, now=1441.0, slowest=60.0, deadline_s=1500.0))

    def test_the_default_deadline_leaves_the_step_five_minutes(self):
        self.assertEqual(M.DEADLINE_S, 1500.0)
        self.assertEqual(M.main.__module__, M.__name__)


    def test_the_next_round_s_load_wait_counts_against_the_deadline(self):
        self.assertTrue(M.round_fits(began=0.0, now=1300.0, slowest=60.0, deadline_s=1500.0, wait_s=120.0))
        self.assertFalse(M.round_fits(began=0.0, now=1330.0, slowest=60.0, deadline_s=1500.0, wait_s=120.0))


class LoadWaitBudget(unittest.TestCase):
    """A busy Mac spent the plan's deadline on load waits: job 141303190061 (2026-11-29, a fleet mini) waited 1031 of 1359 s
    and stopped at 15 of 48 rounds. The plan's waits now share --load-wait-total."""

    def test_a_round_waits_its_own_bound_while_the_budget_lasts(self):
        self.assertEqual(M.round_wait(per_round=120.0, total=300.0, spent=0.0), 120.0)
        self.assertEqual(M.round_wait(per_round=120.0, total=300.0, spent=240.0), 60.0)

    def test_a_spent_budget_launches_rounds_at_once(self):
        self.assertEqual(M.round_wait(per_round=120.0, total=300.0, spent=300.0), 0.0)
        self.assertEqual(M.round_wait(per_round=120.0, total=300.0, spent=360.2), 0.0)

    def test_job_141303190061_s_waits_fit_the_budget_and_the_plan_the_deadline(self):
        # Its 15 rounds' waits and their work (round time without the wait); the 33 rounds it never ran take the
        # idle run's 20 s each (job 141274368830). Under the budget, all 48 rounds fit in 1500 s.
        waits = [15.0, 120.1, 120.1, 120.1, 60.0, 0.0, 120.1, 110.1, 120.1, 120.1, 95.1, 0.0, 0.0, 25.0, 5.0]
        spent, elapsed = 0.0, 0.0
        for asked in waits + [120.0] * 33:
            bound = M.round_wait(120.0, M.LOAD_WAIT_TOTAL_S, spent)
            took = min(asked, bound)
            spent += took
            elapsed += took + 20.0
        self.assertLessEqual(spent, M.LOAD_WAIT_TOTAL_S)
        self.assertLessEqual(elapsed, M.DEADLINE_S)

    def test_the_default_budget_and_flag(self):
        self.assertEqual(M.LOAD_WAIT_TOTAL_S, 300.0)

    def test_a_short_cell_keeps_its_wait_past_the_shared_budget(self):
        """Run 47551223162 (build 4754941361301): the 300 s went to warm and cold_after_update rounds, and the
        cold_install:terminal rounds launched at once into their own load; 4 of 27 cold_install rounds were quiet."""
        self.assertEqual(M.next_round_wait(120.0, 300.0, 600.0, 300.0, short=False), 0.0)
        self.assertEqual(M.next_round_wait(120.0, 300.0, 600.0, 300.0, short=True), 120.0)
        self.assertEqual(M.next_round_wait(120.0, 300.0, 600.0, 850.0, short=True), 50.0)
        self.assertEqual(M.next_round_wait(120.0, 300.0, 600.0, 900.0, short=True), 0.0)
        self.assertEqual(M.next_round_wait(120.0, 300.0, 600.0, 100.0, short=False), 120.0)

    def test_a_cell_is_short_until_min_quiet_quiet_measured_rounds(self):
        def row(lpc, ms=900.0, kind="cold_install", front="terminal", **more):
            return {"kind": kind, "front": front, "load_per_core": lpc, "input_ms": ms, **more}
        rounds = [row(0.3), row(0.4), row(1.2), row(0.2, ms=None), row(0.1, load="busy"),
                  row(0.1, kind="warm"), row(0.1, front="chat"), row(0.5)]
        self.assertTrue(M.cell_short(rounds, "cold_install", "terminal", 0.5, 5))
        self.assertFalse(M.cell_short(rounds + [row(0.45), row(0.2)], "cold_install", "terminal", 0.5, 5))
        self.assertTrue(M.cell_short([], "warm", "chat", 0.5, 5))


class FrontStillRunning(unittest.TestCase):
    """Nightly 4632039939901 round 10: `tab focus` passed the CLI's 1999 ms deadline at load 18 with the focus done and
    its opens closing; the round failed on that reply instead of on whether chat showed in front."""
    STUCK = ('cmux: {"code":"timeout","data":{"deadline_ms":1999,"method":"action.run","not_run":false,'
             '"state":"in_progress","waiting_on":["handler@4","work done@615","open now: #1"]},"details":{},'
             '"message":"action.run did not finish within 1999 ms","retryable":false}')

    def test_an_in_progress_timeout_is_still_running(self):
        self.assertTrue(M.rr.still_running(self.STUCK))

    def test_a_not_run_timeout_or_a_refusal_fails(self):
        self.assertFalse(M.rr.still_running(self.STUCK.replace('"not_run":false', '"not_run":true')))
        self.assertFalse(M.rr.still_running('cmux: {"code":"not_found","message":"no such tab"}'))
        self.assertFalse(M.rr.still_running("exit 1"))

    def make(self, answer, shown):
        inst = mock.Mock()
        inst.cmux.return_value = answer
        made = {"workspace_b": "ws-b", "chat_tab": "tab-c"}
        with mock.patch.object(M.rr, "fronted", lambda front, which, made: shown), \
                mock.patch.object(M.rr, "front", lambda topology: []), \
                mock.patch.object(M.rr, "wait", lambda pred, timeout, step: pred()):
            return M.rr.put_front(inst, "chat", made)

    def test_a_slow_focus_that_lands_passes(self):
        self.assertIsNone(self.make({"error": self.STUCK}, True))

    def test_a_slow_focus_that_never_lands_fails_on_the_front(self):
        self.assertIn("never showed in the front window", self.make({"error": self.STUCK}, False))

    def test_a_refused_focus_still_fails_at_once(self):
        self.assertIn("putting chat in front failed", self.make({"error": "cmux: no such tab"}, True))


if __name__ == "__main__":
    unittest.main()
