#!/usr/bin/env python3
"""large-session-bench.py: the verdict and the pure reductions (no app, no fleet).

The check compares a small and a large session of one build. These are its rules: a count that grows with the session
fails, a count that stays passes, a run whose load was not there (no finished turn, a missed probe, too few workspaces)
or whose actions did not do what their rows say (a refusal, no effect, a lost target) is blind and never a pass, and
nothing but --gate makes the exit code non-zero. The hang journal is read by sequence, so no count can go negative.
"""

from __future__ import annotations

import importlib.util, json, os, sys, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
spec = importlib.util.spec_from_file_location("large_session_bench", os.path.join(ROOT, "scripts/cmux-next/large-session-bench.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def arm(rows_made=1.0, tasks=3.0, workspaces=30, wanted=30, seen_ms=400, died=(), seen_max=8, chats=4):
    return {"probe": {"seen_ms": seen_ms}, "workspaces_wanted": wanted, "seed": {"workspaces": workspaces},
            "agents": {"wanted": 4, "chats": chats, "seen_max": seen_max, "died": list(died)},
            "actions": {"new_tab": {"counts": {"rows_made": rows_made}, "main_task_runs": tasks, "call_ms_p95": 20.0}}}


class Verdict(unittest.TestCase):
    def test_a_count_that_grows_with_the_session_fails(self):
        report = {"arms": {"small": arm(), "large": arm(rows_made=1400, workspaces=1500, wanted=1500)}}
        name, code, reasons = bench.verdict(report)
        self.assertEqual((name, code), ("fail", 1))
        self.assertIn("new_tab: rows_made 1400", reasons[0])

    def test_a_count_that_stays_passes(self):
        report = {"arms": {"small": arm(), "large": arm(rows_made=2, tasks=5, workspaces=1500, wanted=1500)}}
        self.assertEqual(bench.verdict(report)[:2], ("pass", 0))
        self.assertTrue(all(row["ok"] for row in report["count_rows"]))

    def test_the_bound_is_twice_the_small_arm_plus_sixteen(self):
        rows = bench.count_rows({"new_tab": {"counts": {"rows_made": 10}}}, {"new_tab": {"counts": {"rows_made": 36}}})
        self.assertEqual((rows[0]["allowed"], rows[0]["ok"]), (36.0, True))
        rows = bench.count_rows({"new_tab": {"counts": {"rows_made": 10}}}, {"new_tab": {"counts": {"rows_made": 37}}})
        self.assertFalse(rows[0]["ok"])

    def test_no_finished_turn_is_blind_never_a_pass(self):
        large = arm(workspaces=1500, wanted=1500, died=range(60), seen_max=100)
        large["churn"] = {"turns": {"turns": 0, "failed": 12}}
        name, code, reasons = bench.verdict({"arms": {"small": arm(), "large": large}})
        self.assertEqual((name, code), ("blind", 2))
        self.assertIn("no mock chat finished a turn", reasons[0])
        large["churn"] = {"turns": {"turns": 40, "failed": 0}}
        self.assertNotEqual(bench.verdict({"arms": {"small": arm(), "large": large}})[0], "blind")

    def test_no_mock_chats_is_blind(self):
        name, _, reasons = bench.verdict({"arms": {"small": arm(), "large": arm(chats=0)}})
        self.assertEqual(name, "blind")
        self.assertIn("only 0 of 4 mock Codex chats were made", reasons[0])

    def test_a_missed_probe_or_a_short_seed_is_blind(self):
        self.assertEqual(bench.verdict({"arms": {"small": arm(seen_ms=10), "large": arm()}})[0], "blind")
        self.assertEqual(bench.verdict({"arms": {"small": arm(), "large": arm(workspaces=200, wanted=1500)}})[0], "blind")
        self.assertEqual(bench.verdict({"arms": {"small": arm()}})[0], "blind")

    def test_an_action_that_errored_in_one_arm_is_not_compared(self):
        small, large = arm(), arm(rows_made=1400, workspaces=1500, wanted=1500)
        large["actions"]["new_tab"]["error"] = "refused"
        self.assertEqual(bench.verdict({"arms": {"small": small, "large": large}})[0], "blind")

    def test_skipped_and_crashed(self):
        self.assertEqual(bench.verdict({"skipped": "no GUI session"})[:2], ("skipped", 0))
        self.assertEqual(bench.verdict({"crashed": "app crashed at launch"})[:2], ("crashed", 1))


class FakeSeeder:
    """What `Arm.seed_mock` needs of an arm: the app's CLI (each call written down) and the groups the app lists."""

    def __init__(self, agents=200, replies=None, groups_after=None):
        import types
        self.agents, self.mock, self.calls = agents, "/mock", []
        self.bench = types.SimpleNamespace(tag="t1")
        self.opts = types.SimpleNamespace(approval_timeout=5, mock_pool=False, seed_timeout=60)
        self.replies = list(replies or [])
        # The names the app lists after each seeder call: one group a chat after the first, as asked.
        self.groups_after = groups_after or [[f"Stress {n}" for n in range(8)], [f"Stress {n}" for n in range(8)]]

    def cli(self, *args, timeout=0):
        self.calls.append(args)
        return self.replies.pop(0) if self.replies else {"ok": True, "chats": int(args[args.index("--count") + 1]), "terminals": 0, "made": 0, "failed": 0}

    def topo(self):
        names = self.groups_after[min(len(self.calls), len(self.groups_after)) - 1] if self.calls else []
        return {"workspace_groups": [{"id": f"grp_{i}", "name": name} for i, name in enumerate(names)]}


class Seed(unittest.TestCase):
    """Every side is seeded into the same session: one chat a group first, then the rest."""

    def flag(self, call, name):
        return call[call.index(name) + 1]

    def test_the_first_call_makes_one_chat_a_group_and_nothing_else(self):
        fake = FakeSeeder()
        out = bench.Arm.seed_mock(fake)
        first, second = fake.calls
        self.assertEqual((self.flag(first, "--count"), self.flag(first, "--terminals"), self.flag(first, "--groups")), ("8", "0", "8"))
        self.assertEqual((self.flag(second, "--count"), self.flag(second, "--terminals"), self.flag(second, "--groups")), ("200", "66", "8"))
        self.assertEqual((out["ok"], out["failed"], out["groups"], out["groups_named_twice"]), (True, 0, 8, 0))
        self.assertEqual((out["first"]["chats"], out["first"]["groups_listed"]), (8, 8))

    def test_a_session_with_no_more_chats_than_groups_is_one_call(self):
        fake = FakeSeeder(agents=4, groups_after=[["Stress 0", "Stress 1", "Stress 2", "Stress 3"]])
        out = bench.Arm.seed_mock(fake)
        self.assertEqual((len(fake.calls), out["first"], out["ok"]), (1, None, True))

    def test_a_step_that_failed_is_not_ok_whatever_the_seeder_says(self):
        fake = FakeSeeder(replies=[{"ok": True, "chats": 8, "failed": 0},
                                   {"ok": True, "chats": 200, "terminals": 51, "made": 251, "failed": 15, "firstFailure": "workspace group Stress Hotel add: selector.ambiguous"}],
                          groups_after=[[f"Stress {n}" for n in range(8)], [f"Stress {n}" for n in range(8)] + ["Stress 7"]])
        out = bench.Arm.seed_mock(fake)
        self.assertEqual((out["ok"], out["seeder_ok"], out["failed"], out["groups"], out["groups_named_twice"]), (False, True, 15, 9, 1))
        failures = bench.harness_failures({"arms": {"large": {"seed": {"mock": out}}}})
        self.assertEqual(len(failures), 1)
        self.assertIn("large: seed: 15 fixture steps failed and 1 group names are listed twice", failures[0])
        self.assertIn("selector.ambiguous", failures[0])

    def test_a_failure_of_the_first_call_counts_too(self):
        out = bench.seed_outcome({"ok": True, "failed": 0}, {"chats": 7, "failed": 1}, ["a", "b"], 3.0)
        self.assertEqual((out["ok"], out["failed"]), (False, 1))

    def test_a_clean_seed_is_no_harness_failure_and_the_run_is_not_blind_for_it(self):
        out = bench.seed_outcome({"ok": True, "chats": 200, "failed": 0}, {"chats": 8, "failed": 0}, [f"g{n}" for n in range(8)], 16.0)
        self.assertEqual(bench.harness_failures({"arms": {"large": {"seed": {"mock": out}}}}), [])
        small, large = arm(), arm(rows_made=2, tasks=5, workspaces=1500, wanted=1500)
        large["seed"]["mock"] = dict(out)
        self.assertEqual(bench.verdict({"arms": {"small": small, "large": large}})[0], "pass")
        large["seed"]["mock"] = bench.seed_outcome({"ok": True, "chats": 200, "failed": 7}, None, ["g", "g"], 16.0)
        self.assertEqual(bench.verdict({"arms": {"small": small, "large": large}})[0], "blind")


def procargs(arguments, env, path="/Apps/cmux DEV x.app/Contents/MacOS/cmux"):
    """One KERN_PROCARGS2 block as the system lays it out: argc, the executable, padding, the arguments, the environment."""
    block = len(arguments).to_bytes(4, sys.byteorder, signed=True) + path.encode() + b"\0\0\0\0"
    block += b"".join(a.encode() + b"\0" for a in arguments)
    block += b"".join(f"{k}={v}".encode() + b"\0" for k, v in env.items())
    return block + b"\0" + b"executable_path=" + path.encode() + b"\0ptr_munge=\0"


class AppEnv(unittest.TestCase):
    """--app-env: one side of a switch pair. The same app, a switch off on one side and on on the other; the side is
    what the running app was started with, read from the process, never what the command line asked for."""

    def test_pairs_become_one_dict_and_a_value_may_hold_an_equals_sign(self):
        self.assertEqual(bench.parse_app_env(["CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=1", "X_Y=a=b", "EMPTY="]),
                         {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": "1", "X_Y": "a=b", "EMPTY": ""})
        self.assertEqual(bench.parse_app_env(None), {})
        self.assertEqual(bench.parse_app_env(["A=1", "A=1"]), {"A": "1"})

    def test_what_is_no_switch_is_refused_with_the_reason(self):
        for bad, word in (("NOVALUE", "NAME=VALUE"), ("=1", "NAME=VALUE"), ("1A=1", "NAME=VALUE"), ("A B=1", "NAME=VALUE"),
                          ("HOME=/tmp", "sets this one itself"), ("CMUX_NEXT_NO_ACTIVATE=0", "sets this one itself"),
                          ("ACPMUX_AGENT_LAUNCH=allow", "sets this one itself")):
            with self.assertRaises(ValueError) as raised:
                bench.parse_app_env([bad])
            self.assertIn(word, str(raised.exception), bad)
        with self.assertRaises(ValueError) as raised:
            bench.parse_app_env(["A=0", "A=1"])
        self.assertIn("given twice", str(raised.exception))

    def test_the_environment_is_read_after_the_arguments_and_before_the_systems_own_strings(self):
        block = procargs(["cmux", "--flag", "A=not-the-environment"], {"HOME": "/Users/x", "SWITCH": "1", "PATHS": "a b=c"})
        self.assertEqual(bench.procargs_env(block), {"HOME": "/Users/x", "SWITCH": "1", "PATHS": "a b=c"})

    def test_a_block_with_no_environment_says_nothing(self):
        # The system keeps a system binary's environment to itself: the block ends after the arguments.
        self.assertIsNone(bench.procargs_env(procargs(["sleep", "6"], {})))
        self.assertIsNone(bench.procargs_env(b""))
        self.assertIsNone(bench.procargs_env(b"\x02\0\0\0no-terminator"))

    def test_a_side_is_what_the_app_was_started_with(self):
        asked = {"SWITCH": "1", "OTHER": "0"}
        self.assertEqual(bench.app_env_seen(asked, {"SWITCH": "1", "OTHER": "0", "HOME": "/x"}),
                         {"asked": asked, "in_process": {"OTHER": "0", "SWITCH": "1"}, "ok": True, "wrong": []})
        off = bench.app_env_seen(asked, {"SWITCH": "0", "HOME": "/x"})
        self.assertIs(off["ok"], False)
        self.assertEqual(off["in_process"], {"OTHER": None, "SWITCH": "0"})
        self.assertEqual(off["wrong"], ["OTHER: asked '0', the app was started with None", "SWITCH: asked '1', the app was started with '0'"])

    def test_an_environment_the_system_did_not_give_claims_nothing(self):
        self.assertEqual(bench.app_env_seen({"SWITCH": "1"}, None), {"asked": {"SWITCH": "1"}, "in_process": None, "ok": None, "wrong": []})

    def test_a_switch_the_app_was_not_started_with_makes_the_run_blind(self):
        wrong = bench.app_env_seen({"SWITCH": "1"}, {"SWITCH": "0"})
        report = {"arms": {"small": arm(), "large": dict(arm(workspaces=1500, wanted=1500), app_env={"fresh": wrong})}}
        self.assertEqual(bench.harness_failures(report),
                         ["large: app environment (fresh launch): SWITCH: asked '1', the app was started with '0'"])
        self.assertEqual(bench.verdict(report)[0], "blind")
        right = bench.app_env_seen({"SWITCH": "1"}, {"SWITCH": "1"})
        unread = bench.app_env_seen({"SWITCH": "1"}, None)
        report = {"arms": {"small": arm(), "large": dict(arm(workspaces=1500, wanted=1500), app_env={"fresh": right, "relaunch": unread})}}
        self.assertEqual(bench.harness_failures(report), [])

    @unittest.skipUnless(sys.platform == "darwin", "kern.procargs2 is macOS's")
    def test_this_process_reads_the_environment_of_one_it_started(self):
        import subprocess
        child = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE,
                                 env=dict(os.environ, LARGE_SESSION_TEST_SWITCH="on 1"))
        try:
            seen = bench.process_env(child.pid)
        finally:
            child.stdin.close()
            child.wait(timeout=30)
        if seen is None:
            self.skipTest("this Mac does not give the environment of this Python (a system binary)")
        self.assertEqual(seen.get("LARGE_SESSION_TEST_SWITCH"), "on 1")
        self.assertIsNone(bench.process_env(None))


class Reductions(unittest.TestCase):
    def test_per_action_divides_by_the_rounds_and_keeps_counts_only(self):
        counts = bench.per_action({"rows_made": 10, "main_ns": 5_000_000, "rows_made@a.swift:3": 10, "ffi_calls": True}, 5)
        self.assertEqual(counts, {"rows_made": 2.0})

    def test_main_task_runs_by_owner(self):
        record = {"spans": [{"name": "stall.main_task", "detail": "owner=A.swift:130", "count": 7},
                            {"name": "stall.main_task", "detail": "owner=B.swift:30", "count": 2},
                            {"name": "action.commit", "count": 99}]}
        self.assertEqual(bench.main_task_runs(record), {"total": 9, "owners": {"A.swift:130": 7, "B.swift:30": 2}})

    def test_died_names_the_pids_that_are_gone(self):
        self.assertEqual(bench.died({1: {}, 2: {}, 3: {}}, {2: {}, 9: {}}), [1, 3])

    def test_agent_processes_tell_a_chats_own_mock_from_the_pools_server_and_relays(self):
        mock, app = "/cache/cmux-mock-codex", "/Apps/cmux DEV t.app"
        rows = [(1, 900, f"{mock} app-server"),
                (2, 5000, f"{mock} app-server -c thread_unload_delay_secs=5 --listen unix:///h/run/codex-pool/k-0.sock"),
                (3, 700, f"{app}/Contents/Resources/bin/cmux __acpmux codex-link -- {mock} app-server"),
                (4, 800, f"{app}/Contents/Resources/bin/cmux __agent-host x"),
                (5, 100, "/usr/bin/codex app-server"),
                (6, 100, f"{app}/Contents/Resources/bin/cmux __acpmux codex-link -- /usr/bin/codex app-server")]
        real = bench.process_rows
        bench.process_rows = lambda: rows
        try:
            found = bench.agent_processes(mock, app)
        finally:
            bench.process_rows = real
        self.assertEqual({pid: p["kind"] for pid, p in found.items()},
                         {1: "mock_codex", 2: "mock_pool_server", 3: "codex_link", 4: "agent_host"})

    def test_ratios_are_large_over_small(self):
        small = {"relaunch": {"first_window_frame_ms": 2400}, "actions": {"new_tab": {"call_ms_p95": 20}}}
        large = {"relaunch": {"first_window_frame_ms": 4400}, "actions": {"new_tab": {"call_ms_p95": 50}}}
        out = bench.ratios(small, large)
        self.assertEqual(out["launch_first_window_frame_ms"]["ratio"], 1.83)
        self.assertEqual(out["new_tab.call_ms_p95"]["ratio"], 2.5)
        self.assertIsNone(out["idle_app_cpu_pct"]["ratio"])


class ExitCode(unittest.TestCase):
    def run_main(self, report, *flags):
        with tempfile.TemporaryDirectory() as out:
            original = bench.run
            bench.run = lambda opts: report
            try:
                code = bench.main(["--app", "x", "--out", out, "--json", os.path.join(out, "r.json"), *flags])
            finally:
                bench.run = original
            with open(os.path.join(out, "r.json")) as handle:
                return code, json.load(handle)

    def test_a_fail_exits_zero_unless_gated(self):
        failing = lambda: {"arms": {"small": arm(), "large": arm(rows_made=1400, workspaces=1500, wanted=1500)}}  # noqa: E731
        code, written = self.run_main(failing())
        self.assertEqual((code, written["verdict"]), (0, "fail"))
        self.assertEqual(self.run_main(failing(), "--gate")[0], 1)

    def test_a_failed_turn_is_a_warning_and_an_ended_process_is_not(self):
        large = arm(workspaces=1500, wanted=1500, seen_max=100)
        large["agents"]["processes_ended"] = [11, 12]  # acpmux stops an idle chat's process: not a death
        large["turn_runs"] = [{"run": "churn", "turns": 40, "failed": 2, "cut": 1}, {"run": "bursts", "turns": 9, "failed": 0, "cut": 0}]
        code, written = self.run_main({"arms": {"small": arm(), "large": large}})
        self.assertEqual(written["warnings"], ["large: 2 turns failed and 1 were cut in the churn run"])
        died = next(row for row in written["perfect"] if row["name"] == "no agent died")
        self.assertIs(died["pass"], False)

    def test_a_blind_run_still_carries_its_counted_rows(self):
        large = arm(rows_made=1400, workspaces=1500, wanted=1500)
        large["actions"]["new_chat_tab"] = {"error": "5 of 5 rounds refused: chat.create_failed"}
        code, written = self.run_main({"arms": {"small": arm(), "large": large}})
        self.assertEqual(written["verdict"], "blind")
        self.assertIn("large: new_chat_tab: 5 of 5 rounds refused", written["reasons"][0])
        self.assertTrue(written["count_rows"])  # full3's report had none: the blind verdict returned before counting
        self.assertEqual({row["action"] for row in written["count_rows"]}, {"new_tab"})

    def test_the_repro_is_read_from_the_large_arms_chat_tabs_under_load(self):
        large = arm(workspaces=1500, wanted=1500)
        large["chat_tab_load"] = {"stalled_ms_per_tab": {"min": 610.0, "median": 740.0, "max": 1290.0}, "longest_ms": 455.0,
                                  "owners": ["AgentPaneLinkPlaces.swift:130", "Control.frames"], "reproduces_stall": True,
                                  "over_100ms": 14}
        code, written = self.run_main({"arms": {"small": arm(), "large": large}})
        self.assertIs(written["repro"]["reproduced"], True)
        stalls = next(row for row in written["perfect"] if row["name"].startswith("zero stalls"))
        self.assertIs(stalls["pass"], False)
        large["chat_tab_load"]["error"] = "5 of 5 chat tabs were not made: chat.create_failed"
        code, written = self.run_main({"arms": {"small": arm(), "large": large}})
        self.assertIsNone(written["repro"]["reproduced"])  # a refused action reproduces nothing and clears nothing
        self.assertEqual(written["verdict"], "blind")


class Journal(unittest.TestCase):
    """The hang journal is read by sequence: a window's counts are its own records, never two readings subtracted."""

    def records(self, *rows):
        return [{"sequence": seq, "duration_ms": ms, "start_uptime_ns": at, "owner": owner, "kind": "stall"} for seq, ms, at, owner in rows]

    def test_only_records_after_the_mark_count_and_a_count_is_never_negative(self):
        records = self.records((7, 300.0, 1e9, "old"), (8, 120.0, 2e9, "Control.frames"), (9, 60.0, 3e9, "none"), (10, 455.0, 4e9, "A.swift:130"))
        out = bench.stall_summary(records, after=7)
        self.assertEqual((out["stalls"], out["over_100ms"], out["over_250ms"], out["max_ms"], out["stall_ms"]), (3, 2, 1, 455.0, 635.0))
        self.assertEqual(list(out["owners_ms"])[0], "A.swift:130")
        self.assertEqual(out["lost"], 0)
        empty = bench.stall_summary([], after=500)  # the journal was cleared under the window: zero, not -10
        self.assertEqual((empty["stalls"], empty["over_100ms"], empty["lost"]), (0, 0, 0))

    def test_sequences_the_ring_dropped_are_reported_as_lost(self):
        out = bench.stall_summary(self.records((140, 80.0, 1e9, "none"), (141, 90.0, 2e9, "none")), after=10)
        self.assertEqual((out["stalls"], out["lost"]), (2, 129))

    def test_a_busy_record_is_not_a_stall(self):
        records = self.records((3, 200.0, 1e9, "none")) + [{"sequence": 4, "duration_ms": 900.0, "start_uptime_ns": 2e9, "kind": "busy"}]
        self.assertEqual(bench.stall_summary(records, after=0)["stalls"], 1)

    def test_an_action_is_charged_the_stalls_that_began_near_its_call(self):
        records = self.records((1, 455.0, 10.00e9, "AgentPaneLinkPlaces.swift:130"), (2, 300.0, 12.4e9, "Control.frames"),
                               (3, 200.0, 14.0e9, "late"), (4, 90.0, 9.90e9, "early"))
        out = bench.near_stalls(records, u0=10.0e9, u1=11.0e9)  # from 50 ms before the call to 1.5 s after its answer
        self.assertEqual((out["stalls"], out["stalled_ms"], out["longest_ms"]), (2, 755.0, 455.0))
        self.assertEqual(out["owners"], ["AgentPaneLinkPlaces.swift:130", "Control.frames"])


class Effects(unittest.TestCase):
    def test_an_action_must_leave_its_effect(self):
        self.assertIsNone(bench.effect_error("new_tab", 5, 3, 8))
        self.assertIn("expected a change of +5, saw +0", bench.effect_error("new_chat_tab", 5, 3, 3))
        self.assertIn("could not be read", bench.effect_error("new_chat_tab", 5, None, 3))
        self.assertIsNone(bench.effect_error("agent_event", None, None, None))

    def test_a_refusal_is_read_from_every_shape_the_app_answers_in(self):
        self.assertEqual(bench.refusal({"created": ["ws_1"], "ran": True}), "")
        self.assertIn("not_found", bench.refusal({"error": {"code": "not_found", "message": "No workspace ws_x"}}))
        self.assertIn("no divider", bench.refusal({"error": {"code": "unavailable", "data": {"reason": "no divider to move right"}}}))
        self.assertTrue(bench.refusal({"ran": False}))
        self.assertTrue(bench.refusal(None))

    def test_refused_burst_steps_and_lost_targets_make_the_run_blind(self):
        large = arm(workspaces=1500, wanted=1500)
        large["bursts"] = {"keys": {"refusals": 4, "errors": ["workspace_switch: not_found: No workspace ws_x"], "correct": True}}
        large["targets_lost"] = ["before bursts: the far workspace ws_x was gone"]
        report = {"arms": {"small": arm(), "large": large}}
        name, code, reasons = bench.verdict(report)
        self.assertEqual((name, code), ("blind", 2))
        self.assertEqual(len(report["harness_failures"]), 2)
        self.assertIn("burst keys: 4 steps refused", " ".join(reasons))


class Perfect(unittest.TestCase):
    def lines(self, report):
        bench.verdict(report)
        return {row["name"]: row["pass"] for row in bench.perfect(report)}

    def test_not_measured_never_passes(self):
        lines = self.lines({"arms": {"small": arm(), "large": arm(workspaces=1500, wanted=1500)}})
        self.assertIsNone(lines["zero stalls over 100 ms during bursts"])
        self.assertIsNone(lines["no agent died"])
        self.assertIsNone(lines["action chrome in the next frame"])
        self.assertIsNone(lines["state correct after bursts"])

    def test_a_burst_whose_journal_was_not_read_is_not_a_pass(self):
        large = arm(workspaces=1500, wanted=1500)
        large["bursts"] = {"keys": {"over_100ms": 0, "correct": True}, "resize": {"over_100ms": None, "correct": True}}
        self.assertIsNone(self.lines({"arms": {"small": arm(), "large": large}})["zero stalls over 100 ms during bursts"])
        large["bursts"]["resize"]["over_100ms"] = 0
        self.assertIs(self.lines({"arms": {"small": arm(), "large": large}})["zero stalls over 100 ms during bursts"], True)

    def test_an_arm_that_did_not_run_is_no_size(self):
        report = {"arms": {"small": arm(), "large": arm(workspaces=1500, wanted=1500), "huge": {"not_run": "no fixture", "workspaces_wanted": 15000}}}
        bench.verdict(report)
        flat = next(row for row in bench.perfect(report) if row["name"] == "counted work flat across sizes")
        self.assertIn("the huge arm did not run", flat["detail"])
        self.assertNotIn("15000", flat["detail"])


if __name__ == "__main__":
    unittest.main()
