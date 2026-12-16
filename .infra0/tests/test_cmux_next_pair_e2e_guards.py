#!/usr/bin/env python3
"""Exercise pair-e2e attachment selection without launching the expensive payload leg, and the terminal
leg against a fake phone whose composer runs a real shell."""

import builtins
import importlib.util
import sys
import inspect
import json
import re
import subprocess
import symtable
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
PAIR_E2E = ROOT / "scripts/ci/cmux_next_pair_e2e.py"
sys.path.insert(0, str(PAIR_E2E.parent))
import cmux_next_pair_e2e as PAIR  # noqa: E402


class PairE2EGuardTests(unittest.TestCase):
    def test_image_receipts_require_real_optimized_bytes_at_both_destinations(self):
        with tempfile.TemporaryDirectory() as root:
            root = str(Path(root).resolve())
            picked = Path(root, "picked", ".cmux", "attachments", "phone-1", "proof.jpg")
            sent = Path(root, "sent", ".cmux", "attachments", "phone-1", "proof.jpg")
            picked.parent.mkdir(parents=True)
            sent.parent.mkdir(parents=True)
            picked.write_bytes(b"optimized-image")
            sent.write_bytes(picked.read_bytes())
            count = picked.stat().st_size
            dimensions = subprocess.CompletedProcess([], 0, "pixelWidth: 2048\npixelHeight: 1536\n")
            with patch.object(PAIR, "run_bounded", return_value=dimensions):
                ready = PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={picked}")
                self.assertEqual(ready["bytes"], count)
                self.assertEqual(ready["width"], 2048)
                event = f"readback=image-ab123 original=100 destination={root}/sent"
                self.assertEqual(PAIR.attachment_image_sent(root, event, ready), ready)
                sent.write_bytes(b"x" * count)
                with self.assertRaisesRegex(ValueError, "altered"):
                    PAIR.attachment_image_sent(root, event, ready)
                with self.assertRaisesRegex(ValueError, "expected destination"):
                    PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={sent}")
                with self.assertRaisesRegex(ValueError, "byte count"):
                    PAIR.attachment_image_ready(root, f"original={count} payload={count} confirmed={count} sent={count} path={picked}")
                with self.assertRaisesRegex(ValueError, "byte count"):
                    PAIR.attachment_image_ready(root, f"original=100 payload=1 confirmed=1 sent=1 path={picked}")
                with self.assertRaisesRegex(ValueError, "read-back"):
                    PAIR.attachment_image_sent(root, event.replace("/sent", "/picked"), ready)
                with self.assertRaisesRegex(ValueError, "read-back"):
                    PAIR.attachment_image_sent(root, event, None)
            dimensions.stdout = "pixelWidth: 4096\npixelHeight: 3072\n"
            with patch.object(PAIR, "run_bounded", return_value=dimensions):
                with self.assertRaisesRegex(ValueError, "dimensions"):
                    PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={picked}")

    def test_open_live_uses_the_linked_chats_layout_key_or_does_not_send(self):
        new_tab = "tab_" + "a" * 32
        old_tab = "tab_" + "b" * 32
        public_pane = "pane_" + "c" * 32
        layout_key = "local-layout-key"
        connected = {"pane": layout_key, "connection": "connected"}
        wrapped = {"pane": layout_key, "result": json.dumps({"connection": "connected"})}
        cases = (
            ("flat reply", new_tab, new_tab, connected, True),
            ("wrapped reply", new_tab, new_tab, wrapped, True),
            ("selected but not shown", new_tab, old_tab, connected, False),
            ("wrong tab", old_tab, old_tab, connected, False),
            ("wrong pane", new_tab, new_tab, dict(connected, pane="other-layout-key"), False),
            ("RPC error", new_tab, new_tab, dict(wrapped, error="view unavailable"), False),
            ("page error", new_tab, new_tab, dict(connected, error="page unavailable"), False),
            ("no connection", new_tab, new_tab, {"pane": layout_key}, False),
        )
        for case, selected, shown, chat_reply, should_send in cases:
            with self.subTest(case=case):
                calls = []
                workspaces = [{"id": "ws_existing", "panes": [{"tabs": []}]}]

                def rpc(method, params=None, **kwargs):
                    calls.append((method, params))
                    if method == "snapshot.get":
                        return {"topology": {"workspaces": workspaces}}
                    if method == "action.run":
                        action = params["action"]
                        if action == "workspace.newAtBottom":
                            workspaces.append({"id": "ws_new", "panes": [{"id": public_pane, "tabs": []}]})
                        elif action == "goToWorkspace":
                            self.assertEqual(params["args"], {"workspace": "ws_new"})
                            self.assertTrue(params["focus"])
                        elif action == "palette.newAgentChat":
                            self.assertEqual(params["target"], "workspace:ws_new")
                            self.assertTrue(params["focus"])
                            self.assertEqual(params["args"], {"harness": "claude"})
                            workspaces[0]["panes"][0]["tabs"].append({"id": old_tab, "kind": "conversation"})
                            workspaces[1]["panes"][0]["tabs"].append({"id": new_tab, "kind": "conversation"})
                        elif action == "tab.focus":
                            self.assertEqual(params["target"], f"tab:{new_tab}")
                        return {}
                    if method == "debug.surfaces":
                        return {"windows": [{"panes": [
                            {"pane": "other-layout-key", "selected_tab": old_tab, "shown_tab": old_tab},
                            {"pane": layout_key, "selected_tab": selected, "shown_tab": shown},
                        ]}]}
                    self.assertEqual(method, "debug.agent_pane")
                    self.assertEqual(params["pane"], layout_key)
                    if params["action"] == "chat_state":
                        return chat_reply
                    self.assertEqual(params["action"], "send_prompt")
                    return {"pane": layout_key, "result": {}}

                with patch.object(PAIR, "wait_for", side_effect=lambda fn, *args, **kwargs: fn()):
                    notes = []
                    self.assertFalse(PAIR.open_live_leg([], "sim", "app", {}, None, rpc, ".", 1, notes.append))
                actions = [params["action"] for method, params in calls
                           if method in {"action.run", "debug.agent_pane"}]
                self.assertEqual(actions[:4], ["workspace.newAtBottom", "goToWorkspace",
                                              "palette.newAgentChat", "tab.focus"])
                sends = [params["text"] for method, params in calls
                         if method == "debug.agent_pane" and params["action"] == "send_prompt"]
                if should_send:
                    self.assertEqual(sends, ["Reply with the single word ready."])
                    self.assertIn("NOT at rest", notes[-1])
                else:
                    self.assertEqual(sends, [])
                    self.assertIn("did not become ready", notes[-1])

    def test_connect_timeline_skips_attachment_and_normal_run_records_failure(self):
        calls = []

        def attach_leg():
            calls.append("attachment")
            return False

        self.assertTrue(
            PAIR.run_attachment_leg(True, True, True, attach_leg),
            "connect-timeline-only run must not invoke attachment",
        )
        self.assertEqual(calls, [])
        self.assertFalse(
            PAIR.run_attachment_leg(True, True, False, attach_leg),
            "ordinary run must fail when attachment leg fails",
        )
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(
            PAIR.run_attachment_leg(True, False, False, attach_leg),
            "runs without attachment capability must keep the leg neutral",
        )
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(PAIR.run_attachment_leg(False, True, False, attach_leg))
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(PAIR.run_attachment_leg(True, True, False, lambda: True))


class FakeTerminalPhone:
    """The phone of the terminal leg: AXe's tree (composer, send, ^C, the screen-text probe), a composer
    that runs each sent line in a real shell (as the paired Mac's terminal would) and draws its output,
    `less` on an alternate screen that `q` leaves, and a `sleep 600` only the key bar's ^C ends."""

    def __init__(self, ctrl_c_works=True):
        self.real_run = subprocess.run
        self.screen, self.saved, self.typed, self.busy = ["rig@mac ~ %"], None, "", None
        self.ctrl_c_works = ctrl_c_works

    def node(self, ident, label=""):
        return {"AXUniqueId": ident, "AXLabel": label, "frame": {"x": 10, "y": 10, "width": 20, "height": 20}}

    def run(self, argv, *args, **kwargs):
        if argv[:2] == ["axe", "describe-ui"]:
            nodes = [self.node(i) for i in ("terminal.composer.field", "terminal.composer.send", "terminal.key.ctrl-c")]
            nodes.append(self.node("debug.terminal.screenText", "\n".join(self.screen[-24:])))
            return subprocess.CompletedProcess(argv, 0, json.dumps([{"AXUniqueId": "root", "children": nodes}]), "")
        if argv[:2] == ["axe", "type"]:
            self.typed += argv[2]
        elif argv[:2] == ["axe", "tap"]:
            self.tapped = getattr(self, "next_tap", None)
        return subprocess.CompletedProcess(argv, 0, "", "")

    def tap(self, ident):
        if ident == "terminal.composer.send":
            line, self.typed = self.typed, ""
            self.send(line)
        elif ident == "terminal.key.ctrl-c" and self.busy and self.ctrl_c_works:
            self.busy = None
            self.screen.append("^C")

    def send(self, line):
        if self.saved is not None:  # less's screen
            if line == "q":
                self.screen, self.saved = self.saved, None
            return
        self.screen.append(f"$ {line}")
        if self.busy:
            return  # the shell is still in the sleep: the line waits in the tty
        if line.startswith("sleep 600"):
            self.busy = line
            return
        if line.endswith("| less"):
            out = self.real_run(["bash", "-c", line[: -len("| less")]], capture_output=True, text=True).stdout
            self.saved, self.screen = self.screen, out.splitlines()[:24]
            return
        out = self.real_run(["bash", "-c", line], capture_output=True, text=True, timeout=30).stdout
        self.screen.extend(out.splitlines())


class TerminalLegTests(unittest.TestCase):
    def drive(self, phone):
        class Log:
            def wait_at(self, pattern, timeout, since=0.0):
                m = pattern.search("demo step: live-terminal shown, state attached")
                return (since, m) if m else None

        def tap(udid, ident, timeout=20):
            phone.tap(ident)
            return True

        notes, clock = [], [0.0]

        def sleep(seconds):
            clock[0] += seconds

        with tempfile.TemporaryDirectory() as out, \
                patch.object(PAIR.shutil, "which", return_value="/usr/bin/axe"), \
                patch.object(PAIR.subprocess, "run", side_effect=phone.run), \
                patch.object(PAIR, "run_bounded", side_effect=phone.run), \
                patch.object(PAIR, "_ui_tap", side_effect=tap), \
                patch.object(PAIR.time, "sleep", side_effect=sleep), \
                patch.object(PAIR.time, "monotonic", side_effect=lambda: clock[0]):
            ok = PAIR.terminal_leg(["xcrun", "simctl"], "UDID", "dev.cmux.mobile.t", {}, Log(), lambda name: f"{name}.png",
                                   out, notes.append, background=0, mark_dir=out)
        return ok, notes

    def test_six_steps_pass_on_a_phone_that_drives_the_shell(self):
        ok, notes = self.drive(FakeTerminalPhone())
        self.assertTrue(ok, "\n".join(notes))
        self.assertRegex(notes[-1], r"^- terminal: PASSED: echo-round-trip ok, burst-scrollback ok, alt-screen ok, "
                                    r"ctrl-c ok, replay-after-reconnect ok, post-reconnect-input ok$")

    def test_a_ctrl_c_that_does_not_reach_the_shell_fails_the_leg(self):
        ok, notes = self.drive(FakeTerminalPhone(ctrl_c_works=False))
        self.assertFalse(ok)
        self.assertTrue(any(n.startswith("- terminal ctrl-c: FAIL") for n in notes), "\n".join(notes))

    def test_typed_lines_never_match_their_own_checks(self):
        # Each check is a computed value: a phone that only echoes what was typed (no shell) passes nothing.
        phone = FakeTerminalPhone()
        phone.send = lambda line: phone.screen.append(f"$ {line}")
        ok, notes = self.drive(phone)
        self.assertFalse(ok)
        self.assertFalse(any(re.match(r"- terminal [a-z-]+: PASSED", n) and "preflight" not in n for n in notes),
                         "\n".join(notes))


class OptionsOnce(unittest.TestCase):
    """Each command-line option is declared once. 2026-12-01: a merge left `--flaps` declared twice, so argparse
    refused every pair-e2e run at startup ("conflicting option string: --flaps"), the CI job and the always-on
    ios-live pairs' holds included."""

    def test_every_option_is_declared_once(self):
        import collections
        import re
        text = (ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py").read_text()
        names = re.findall(r'add_argument\(\s*"(--[a-z0-9-]+)"', text)
        self.assertIn("--hold", names)
        twice = sorted(n for n, c in collections.Counter(names).items() if c > 1)
        self.assertEqual(twice, [], f"declared more than once: {twice}")

    def test_every_launch_into_the_shell_says_setup_is_done(self):
        # A fresh install starts signed out and drops the plist's setupComplete before the auto-login, so a
        # launch without the argument opens on setup's intro page and no leg reaches a terminal (2026-12-04).
        self.assertEqual(PAIR.SETUP_DONE, ["-cmuxMobile.setupComplete", "YES"])
        source = PAIR_E2E.read_text()
        # Each `simctl launch` of the phone's own bundle, as one statement (to its closing parenthesis line).
        missing = []
        lines = source.splitlines()
        for i, line in enumerate(lines):
            if '["launch"' not in line or "com.apple.Preferences" in line:
                continue
            statement = line
            j = i
            while statement.count("(") > statement.count(")") and j + 1 < len(lines):
                j += 1
                statement += lines[j]
            # The upload probe needs no shell. Settings > Devices (the pairing legs) does: it is in the shell, and
            # without the argument setup's intro covered it on every held pair's phone (2026-12-05).
            if "] + args, env=phone_env, check=True" in statement:
                continue
            if "SETUP_DONE" not in statement:
                missing.append(f"line {i + 1}: {line.strip()}")
        self.assertEqual(missing, [], "launches into the shell without SETUP_DONE")


class PairE2EConcurrentRuns(unittest.TestCase):
    """cmux-next-pair-e2e-vm.yml had one fleet-wide concurrency group: GitHub keeps one pending run per group, so a
    third run silently cancelled the second (#78245's move proof, run 48532955384, 2026-12-10). Runs now overlap,
    so what the shared account sees of each run's Mac must be the run's own."""

    def test_the_vm_workflow_group_is_not_one_fleet_wide_constant(self):
        import re
        text = (ROOT / ".github" / "workflows" / "cmux-next-pair-e2e-vm.yml").read_text()
        block = re.search(r"(?m)^concurrency:\n((?:[ \t]+.*\n)+)", text)
        self.assertIsNotNone(block, "the workflow names its concurrency group")
        group = re.search(r"(?m)^\s+group:\s*(.+)$", block.group(1)).group(1).strip()
        self.assertIn("${{", group, f"group {group!r} is one constant for every run fleet-wide")
        self.assertRegex(group, r"github\.(ref|run_id|sha)|inputs\.ref", f"group {group!r} is not per ref or run")

    def test_two_runs_name_and_id_their_macs_apart(self):
        a = PAIR.rig_run_mark({"GITHUB_RUN_ID": "48532955384", "GITHUB_RUN_ATTEMPT": "2"})
        b = PAIR.rig_run_mark({"GITHUB_RUN_ID": "48547571697", "GITHUB_RUN_ATTEMPT": "1"})
        self.assertEqual(a, "48532955384-2")
        self.assertNotEqual(PAIR.rig_mac_name(a), PAIR.rig_mac_name(b))
        self.assertTrue(PAIR.rig_mac_name(a).startswith("0 e2e rig Mac "))  # still sorts first
        self.assertEqual(PAIR.rig_mac_name(""), "0 e2e rig Mac")  # a host's rig, off a workflow run
        self.assertEqual(PAIR.rig_run_mark({"CMUX_PAIR_E2E_RUN": "x y;1", "GITHUB_RUN_ID": "9"}), "xy1")
        self.assertEqual(PAIR.rig_run_mark({}), "")
        ioreg = subprocess.CompletedProcess([], 0, '"IOPlatformUUID" = "0000-AAAA"\n')
        with patch.object(PAIR.subprocess, "run", return_value=ioreg):
            self.assertNotEqual(PAIR.machine_id("dev.cmux.t", a), PAIR.machine_id("dev.cmux.t", b))
            self.assertEqual(PAIR.machine_id("dev.cmux.t", ""),  # unchanged for a host's rig
                             __import__("hashlib").sha256("cmux-rig-machine-id v1\0" "0000-AAAA\0dev.cmux.t".encode())
                             .hexdigest()[:32])

    def test_the_move_legs_second_mac_carries_the_runs_name(self):
        move = (ROOT / "scripts" / "ci" / "cmux_next_pair_move.py").read_text()
        self.assertNotIn('CMUX_NEXT_MOBILE_DEVICE_NAME="0 e2e rig Mac B"', move)
        self.assertIn('exe_env.get("CMUX_NEXT_MOBILE_DEVICE_NAME")', move)
        self.assertIn("CMUX_NEXT_MOBILE_DEVICE_NAME=RIG_MAC_NAME", PAIR_E2E.read_text())


class SharedSessionKept(unittest.TestCase):
    """An ios-live slot's pair-e2e signs in with the host's one agent session: its teardown must not sign it out
    (Stack revokes the refresh token, and every slot's phone and the host's pairs lose it)."""

    def test_host_marks_its_session_shared_and_teardown_keeps_it(self):
        import re
        host = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        self.assertRegex(host, r'signin_env=\("CMUX_CI_SIGNIN_FILE=\$signin_file" "CMUX_CI_SIGNIN_SHARED=1"\)')
        text = PAIR_E2E.read_text()
        teardown = text[text.index("if app and app.poll() is None and (a.hold"):]
        keep, sign_out = teardown.index("signin_is_shared()"), teardown.index("debug.cloud.end_session")
        self.assertLess(keep, sign_out)  # the keep branch comes first; end_session only runs without it
        env = {"CMUX_CI_SIGNIN_FILE": "/x/ios-live/signin/agent.json"}
        with patch.dict(PAIR.os.environ, {**env, "CMUX_CI_STEP_KEY": "ios-live-1"}, clear=True):
            self.assertTrue(PAIR.signin_is_shared())  # the host.sh slots run today (no SHARED flag yet)
        with patch.dict(PAIR.os.environ, {**env, "CMUX_CI_SIGNIN_SHARED": "1"}, clear=True):
            self.assertTrue(PAIR.signin_is_shared())
        with patch.dict(PAIR.os.environ, {**env, "CMUX_CI_STEP_KEY": "fleet-abc"}, clear=True):
            self.assertFalse(PAIR.signin_is_shared())  # a cmux-ci step's own session is signed out as before
        with patch.dict(PAIR.os.environ, {"CMUX_CI_STEP_KEY": "ios-live-1"}, clear=True):
            self.assertFalse(PAIR.signin_is_shared())
        self.assertTrue(re.search(r'if app and app\.poll\(\) is None:\s*\n\s*#[^\n]*\n\s*#[^\n]*\n\s*rpc\("debug\.cloud\.end_session"',
                                  teardown), "end_session runs only when the app is still up after the keep branch")


class TerminalBenchReport(unittest.TestCase):
    """The terminal bench leg pairs the phone's keys with their echoes hop by hop (TerminalLatencyTrace events)."""

    @staticmethod
    def event(stage, at, probes=0, size=0, marks=()):
        return [stage, at, size, probes, list(marks)]

    def test_keys_pair_with_their_echo_at_every_hop(self):
        e = self.event
        events = [
            # key 1 at 10.000: drained, written, received, parsed, main, fed, Ghostty parsed, presented
            e("drain", 10.0005, 1, 1), e("written", 10.001, 1, 1), e("rx", 10.004), e("parsed", 10.0045, 1, 1),
            e("main", 10.005, 1, 1), e("fed", 10.009, 1, 1), e("gparsed", 10.0095), e("present", 10.017),
            # key 2 at 10.300; an unrelated chunk arrives before its echo
            e("drain", 10.3005, 1, 1), e("written", 10.301, 1, 1), e("rx", 10.302), e("rx", 10.306),
            e("parsed", 10.3065, 1, 1), e("main", 10.307, 1, 1), e("fed", 10.311, 1, 1), e("gparsed", 10.312),
            e("present", 10.316),
        ]
        rows = PAIR.terminal_bench_keys(events, {"start": 9.9, "end": 10.4, "keys": [10.0, 10.3]})
        self.assertEqual(rows[0]["present"], 17.0)
        self.assertEqual(rows[1]["rx"], 6.0)  # the chunk that held the echo, not the earlier one
        self.assertEqual(rows[1]["present"], 16.0)
        hops, done = PAIR.terminal_bench_hops(rows, [2.0, 2.0])
        self.assertEqual(done, 2)
        self.assertEqual(hops["main -> fed"]["p50"], 4.0)
        self.assertEqual(hops["total key -> present"]["max"], 17.0)
        self.assertIn("Mac and link beyond one ping (written -> rx minus ping p50)", hops)

    def test_two_echoes_in_one_batch_pair_with_both_keys(self):
        e = self.event
        events = [e("main", 5.05, 2, 2), e("fed", 5.06, 2, 2), e("gparsed", 5.061), e("present", 5.07)]
        rows = PAIR.terminal_bench_keys(events, {"start": 4.9, "end": 5.2, "keys": [5.0, 5.02]})
        self.assertEqual([r["present"] for r in rows], [70.0, 50.0])

    def test_frames_time_marks_from_the_macs_print(self):
        e = self.event
        offset = 1000.0  # uptime + offset = the Mac's wall clock (one host)
        events = [
            e("main", 20.0, size=500), e("fed", 20.010, marks=[1_020_000]), e("gparsed", 20.012), e("present", 20.020),
            e("main", 20.016, size=500), e("fed", 20.026, marks=[1_020_016, 1_020_017]), e("gparsed", 20.028),
            e("present", 20.036),
        ]
        frames = PAIR.terminal_bench_frames(events, {"start": 19.9, "end": 20.1}, offset)
        self.assertEqual(frames["frames_printed"], 3)
        self.assertEqual(frames["frames_presented_distinct"], 2)
        self.assertEqual(frames["mark_to_fed_ms"]["p50"], 10.0)  # 10, 10 and 9 ms
        self.assertAlmostEqual(frames["mark_to_present_ms"]["max"], 20.0, places=1)
        self.assertEqual(frames["bytes"], 1000)

    def test_profiles_come_from_the_trailer(self):
        with patch.object(PAIR, "commit_trailer", return_value="direct, https,bogus"):
            self.assertEqual(PAIR.terminal_bench_profiles(), ["direct", "https"])
        with patch.object(PAIR, "commit_trailer", return_value=""):
            self.assertEqual(PAIR.terminal_bench_profiles(), [])
        with patch.object(PAIR, "commit_trailer", return_value="direct/nohold,direct/bogus,turn"):
            self.assertEqual(PAIR.terminal_bench_profiles(), ["direct/nohold", "turn"])
        self.assertEqual(PAIR.terminal_bench_args("direct/nohold"), ["-CmuxMobileNoBurstHold"])
        self.assertEqual(PAIR.terminal_bench_args("https"), ["-cmuxMobile.dev.forceRelay", "YES"])

    def test_report_reads_every_phase(self):
        e = self.event
        result = {
            "epoch_offset": 0, "opened_at": 1.0, "attached_at": 1.2, "path": "wireguard direct", "path_after": "same",
            "pings": [2.0, 3.0],
            "phases": [
                {"name": "resize", "start": 10.0, "end": 11.0, "keys": []},
                {"name": "reattach", "start": 20.0, "end": 21.0, "keys": [], "attached": 20.05},
                {"name": "pager-step", "start": 30.0, "end": 31.0, "keys": [30.0]},
            ],
            "events": [
                e("present", 1.25),
                e("rx", 10.01), e("main", 10.2, size=4_000_000), e("gparsed", 10.4), e("present", 10.41),
                e("main", 20.04, size=9000), e("gparsed", 20.06), e("present", 20.07),
                e("main", 30.01), e("gparsed", 30.012), e("present", 30.02),
            ],
        }
        report = PAIR.terminal_bench_report(result)
        self.assertAlmostEqual(report["attach_ms"], 200.0, places=3)
        self.assertEqual(report["phases"]["resize"]["bytes"]["p50"], 4_000_000)
        self.assertAlmostEqual(report["phases"]["resize"]["replay_parsed_ms"]["p50"], 400.0, places=3)
        self.assertAlmostEqual(report["phases"]["reattach"]["first_present_ms"]["p50"], 70.0, places=3)
        self.assertAlmostEqual(report["phases"]["pager-step"]["first_frame_ms"]["p50"], 20.0, places=3)


class PairHoldRepairTests(unittest.TestCase):
    """A pair-host mini's pair 1, base 43b33970, 2026-12-05: a hold that started again with the phone still
    running from the hold before saw the phone pair before its own launch, said NOT paired, then died on
    NameError `url` in the not-paired branch, and launchd started it again, over and over."""

    def test_quiet_phone_terminates_the_phone_app(self):
        calls = []
        PAIR.quiet_phone(["xcrun", "simctl", "--set", "/sims"], "UDID-1", "dev.cmux.mobile.livepair-h-1",
                         run=lambda argv, **kw: calls.append((argv, kw)))
        self.assertEqual(calls, [(["xcrun", "simctl", "--set", "/sims", "terminate", "UDID-1",
                                   "dev.cmux.mobile.livepair-h-1"], {"capture_output": True})])

    def test_the_phone_is_quiet_before_the_mac_app_starts(self):
        lines = inspect.getsource(PAIR.main).splitlines()
        quiet = [i for i, line in enumerate(lines) if line.strip() == "quiet_phone(simctl, a.udid, a.bundle_id)"]
        start = [i for i, line in enumerate(lines)
                 if line.strip() == 'app_out = Stream([exe], os.path.join(a.out, "mac-app.log"), env=env)']
        token = [i for i, line in enumerate(lines) if "store = mac_token_store(" in line]
        self.assertEqual(len(quiet), 1, "main() must stop the phone's app once, before the Mac app starts")
        self.assertEqual(len(start), 1, "the Mac app's launch moved: update this guard")
        self.assertLess(quiet[0], start[0], "a phone left running reconnects to the new Mac app before the run launches it")
        self.assertLess(quiet[0], min(token or [start[0]]), "the phone is stopped before the Mac's own CLI runs too")
        indent = lambda line: len(line) - len(line.lstrip())
        self.assertEqual(indent(lines[quiet[0]]), indent(lines[start[0]]),
                         "the phone is stopped on every run, not only inside a branch")

    def test_not_paired_evidence_names_the_focused_mac(self):
        with tempfile.TemporaryDirectory() as root:
            log = Path(root, "phone-pairing.log")
            log.write_text("timing x macs_loaded +12ms (3ms) 0\nteam t1 registered, 0 Macs\n")
            why = PAIR.phone_dial_evidence(str(log), "c440bbde-1111-2222-3333-444455556666")
            self.assertIn("macs_loaded counts ['0']", why)
            self.assertIn("the Mac c440bbde...", why)
            self.assertIn("the Mac ?...", PAIR.phone_dial_evidence(str(log), None))
            self.assertEqual(PAIR.phone_dial_evidence(str(Path(root, "none.log")), "c440bbde"), "no phone log")

    def test_no_function_reads_an_undefined_name(self):
        """Every global name a top-level function (main, hold_pair, the legs) and its inner functions read is
        defined: the `url` NameError's class. A local unbound on some path is out of its reach."""
        table = symtable.symtable(PAIR_E2E.read_text(), str(PAIR_E2E), "exec")
        known = set(vars(PAIR)) | set(dir(builtins))
        missing = []

        def walk(t, top):
            missing.extend(f"{top}: {s.get_name()}" for s in t.get_symbols()
                           if s.is_referenced() and s.is_global() and s.get_name() not in known)
            for child in t.get_children():
                walk(child, top)

        functions = [child for child in table.get_children() if child.get_type() == "function"]
        self.assertIn("main", [f.get_name() for f in functions])
        for child in functions:
            walk(child, child.get_name())
        self.assertEqual(missing, [])


class AppDataContainerTests(unittest.TestCase):
    """The data container right after install: a bounded retry, and a gone simulator said in words."""

    UDID = "3F6F4692-4BAD-455F-AA29-FC8A6C34BCF1"
    BUNDLE = "dev.cmux.mobile.iospair-test"

    def fake_simctl(self, container_answers, listed=True):
        calls = {"get": 0, "list": 0}
        answers = list(container_answers)

        def run(cmd, **_):
            if "get_app_container" in cmd:
                calls["get"] += 1
                code = answers.pop(0) if answers else 149
                return subprocess.CompletedProcess(cmd, code, "/data/app\n" if code == 0 else "", "" if code == 0 else "No such app")
            calls["list"] += 1
            devices = [{"udid": self.UDID}] if listed else [{"udid": "OTHER"}]
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"devices": {"iOS-27-2": devices}}), "")
        return run, calls

    def test_asks_again_after_a_miss_and_returns_the_container(self):
        run, calls = self.fake_simctl([149, 149, 0])
        sleeps = []
        with patch.object(PAIR.subprocess, "run", side_effect=run):
            data = PAIR.app_data_container(["xcrun", "simctl"], self.UDID, self.BUNDLE, sleep=sleeps.append)
        self.assertEqual(data, "/data/app")
        self.assertEqual(calls["get"], 3)
        self.assertEqual(sleeps, [1.0, 1.0])

    def test_a_simulator_gone_from_the_set_ends_the_run_saying_so(self):
        run, calls = self.fake_simctl([149], listed=False)
        sleeps = []
        with patch.object(PAIR.subprocess, "run", side_effect=run):
            with self.assertRaises(SystemExit) as stop:
                PAIR.app_data_container(["xcrun", "simctl"], self.UDID, self.BUNDLE, sleep=sleeps.append)
        self.assertIn("gone from the set", str(stop.exception))
        self.assertEqual((calls["get"], sleeps), (1, []))

    def test_ten_misses_end_the_run_with_the_last_exit(self):
        run, calls = self.fake_simctl([])
        sleeps = []
        with patch.object(PAIR.subprocess, "run", side_effect=run):
            with self.assertRaises(SystemExit) as stop:
                PAIR.app_data_container(["xcrun", "simctl"], self.UDID, self.BUNDLE, sleep=sleeps.append)
        self.assertIn("failed 10 times", str(stop.exception))
        self.assertIn("last exit 149", str(stop.exception))
        self.assertEqual((calls["get"], len(sleeps)), (10, 9))

    def test_an_unreadable_device_list_is_not_a_gone_simulator(self):
        def run(cmd, **_):
            return subprocess.CompletedProcess(cmd, 1, "", "CoreSimulatorService busy")
        with patch.object(PAIR.subprocess, "run", side_effect=run):
            self.assertTrue(PAIR.simulator_listed(["xcrun", "simctl"], self.UDID))

    def test_main_reads_the_container_through_the_retry_after_install(self):
        source = inspect.getsource(PAIR.main)
        install = source.index('simctl + ["install", a.udid, a.ios_app]')
        self.assertIn("app_data_container(simctl, a.udid, a.bundle_id)", source[install:install + 400])
        self.assertNotIn('"get_app_container", a.udid, a.bundle_id', source)

    def test_the_app_acpmux_root_is_the_run_homes_not_the_accounts(self):
        # #74771's runs 9 to 16: the app's acpmux under the account's home and the daemon's under the
        # run's HOME were two daemons, and hostd refused every phone request naming a chat the Mac started.
        self.assertEqual(PAIR.app_acpmux_root({"HOME": "/runs/7/home"}), "/runs/7/home/.acpmux")
        account = PAIR.pwd.getpwuid(PAIR.os.getuid()).pw_dir
        self.assertEqual(PAIR.app_acpmux_root({}), PAIR.os.path.join(account, ".acpmux"))

    def test_the_mac_app_is_launched_with_the_run_homes_acpmux_root(self):
        source = inspect.getsource(PAIR.main)
        self.assertIn("CMUX_NEXT_ACPMUX_ROOT=app_acpmux_root()", source)
        # Set after the inherited environment drops every CMUX variable, so the run's own root wins.
        self.assertLess(source.index('if not k.startswith("CMUX")'), source.index("CMUX_NEXT_ACPMUX_ROOT="))


START_ON_SEND = ROOT / "scripts/ci/cmux_next_pair_start_on_send.py"
import cmux_next_pair_start_on_send as SOS  # noqa: E402


class StartOnSendNewTabTests(unittest.TestCase):
    """New Agent Chat's tab: the leg waits out the app's stand-in for the daemon's `tab_` id (#74771 run 21)."""

    DAEMON_TAB = "tab_" + "ab" * 16
    STAND_IN = "pending_tab_0c1d2e3f-4a5b-6c7d-8e9f-a0b1c2d3e4f5"

    @staticmethod
    def snapshot(*tabs):
        return {"topology": {"workspaces": [{"screens": [{"panes": [{"id": "pane_1", "tabs": [
            {"id": tab, "kind": "conversation"} for tab in tabs]}]}]}]}}

    def test_the_stand_in_is_waited_out_for_the_daemons_tab(self):
        frames = iter([self.snapshot("tab_old"), self.snapshot("tab_old", self.STAND_IN),
                       self.snapshot("tab_old", self.DAEMON_TAB)])
        found, seen = SOS._new_agent_tab(lambda: next(frames), {"tab_old"}, seconds=5, every=0)
        self.assertEqual(found[1]["id"], self.DAEMON_TAB)
        self.assertEqual(found[0]["id"], "pane_1")
        self.assertEqual(seen, self.DAEMON_TAB)

    def test_a_tab_that_never_gets_its_id_is_named(self):
        found, seen = SOS._new_agent_tab(lambda: self.snapshot(self.STAND_IN), set(), seconds=0.05, every=0.01)
        self.assertIsNone(found)
        self.assertEqual(seen, self.STAND_IN)

    def test_no_new_tab_names_none(self):
        found, seen = SOS._new_agent_tab(lambda: self.snapshot("tab_old"), {"tab_old"}, seconds=0.05, every=0.01)
        self.assertIsNone(found)
        self.assertIsNone(seen)

    def test_the_leg_takes_its_tab_from_the_wait(self):
        source = inspect.getsource(SOS.start_on_send_leg)
        self.assertIn("_new_agent_tab(", source)
        self.assertNotIn("WITHOUT a link id", source)


class ReadOnPhoneTestAgent(unittest.TestCase):
    """The read-on-phone leg runs the repo's acpmux test agent, not Claude: a fleet Mac has no Claude sign-in,
    so its first reply never came (step 8e401ccc). The profile goes in the run's own config folder and leaves."""

    def test_profile_is_written_in_the_runs_config_folder_and_removed(self):
        with tempfile.TemporaryDirectory() as home:
            env = {"HOME": home}
            path = Path(PAIR.install_test_agent_harness(env))
            self.assertEqual(path, Path(home) / ".config/cmux-next/harnesses" / f"{PAIR.TEST_AGENT_HARNESS}.toml")
            text = path.read_text()
            self.assertIn(f'id = "{PAIR.TEST_AGENT_HARNESS}"', text)
            self.assertIn('protocol = "acp"', text)
            agent = ROOT / "cmux-tui/crates/acpmux/tests/fake_agent.py"
            self.assertTrue(agent.is_file())
            self.assertIn(json.dumps(str(agent)), text)
            PAIR.remove_test_agent_harness(env)
            self.assertFalse(path.exists())

    def test_xdg_config_home_wins(self):
        with tempfile.TemporaryDirectory() as root:
            env = {"HOME": "/nonexistent", "XDG_CONFIG_HOME": root}
            path = Path(PAIR.install_test_agent_harness(env))
            self.assertTrue(str(path).startswith(root))
            PAIR.remove_test_agent_harness(env)

    def test_the_leg_starts_the_test_agent_in_the_workspace_not_over_it(self):
        # `debug.agent_pane new_chat` opened a chat no workspace held: its start had no folder (step ccc20d04).
        source = inspect.getsource(PAIR.read_on_phone_leg)
        self.assertNotIn('pane("new_chat"', source)
        self.assertIn('"target": f"workspace:{workspace}"', source)
        self.assertIn('dict({"harness": TEST_AGENT_HARNESS}', source)
        self.assertNotIn('harness="claude"', source)

    def test_the_leg_waits_for_the_chat_page_and_its_link_id(self):
        # Steps 919862ac and bc63187f asked the pane before its page was up; ccc20d04 took a tab with no link id.
        source = inspect.getsource(PAIR.read_on_phone_leg)
        # The topology's public pane id is not the key debug.agent_pane looks up (step 3e7dc5b1).
        self.assertNotIn('pane_id = chat_pane.get("id")', source)
        self.assertIn("pane_id = keyed", source)
        self.assertIn("keyed = wait_for(shown_key, 60, every=1)", source)
        # The chat's tab is shown before the untargeted lookup, which finds only panes on screen (step 4a0e1944).
        shown = inspect.getsource(PAIR.read_on_phone_leg).split("def shown_key", 1)[1].split("keyed = ", 1)[0]
        self.assertLess(shown.index('"tab.focus"'), shown.index('pane("chat_state")'))
        self.assertIn('if t.get("id") not in before and _tab_link_id(t):', source)


class ReadOnPhoneAgentServiceEvidence(unittest.TestCase):
    """Step a49d3275's chat said "cmux couldn't start its agent service: it stopped too often" and its evidence had no
    acpmux log: the rig keeps each daemon.log below the run's acpmux root, and a chat that never connected names
    the daemon log's tail in SUMMARY.md."""

    def test_daemon_logs_are_this_builds_newest_first_and_redacted(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as out:
            import os
            shared = Path(root, "daemon.log")
            build = Path(root, "builds", "com.x.debug.iospair.1", "daemon.log")
            other = Path(root, "builds", "com.x.debug.iospair.10", "daemon.log")
            for path in (build, other):
                path.parent.mkdir(parents=True)
            shared.write_text("old start\n")
            build.write_text("ready\nlink t=SECRETTOKEN\nexit: profile error\n")
            other.write_text("another run\n")
            os.utime(shared, (1, 1))
            # A HOME shared by runs holds other builds' homes: only this app's is kept.
            self.assertEqual(PAIR.acpmux_daemon_logs(root, bundle="com.x.debug.iospair.1"), [str(build), str(shared)])
            notes = []
            PAIR.collect_acpmux(out, "", None, notes.append, root=root, bundle="com.x.debug.iospair.1")
            first = Path(out, "acpmux-daemon.log").read_text()
            self.assertIn("builds/com.x.debug.iospair.1/daemon.log", first)
            self.assertIn("exit: profile error", first)
            self.assertNotIn("SECRETTOKEN", first)
            self.assertTrue(Path(out, "acpmux-daemon1.log").is_file())
            self.assertFalse(Path(out, "acpmux-daemon2.log").exists())
            self.assertIn("acpmux-daemon.log, acpmux-daemon1.log", notes[0])
            tail = PAIR.acpmux_daemon_tail(root=root, home=str(build.parent))
            self.assertIn("exit: profile error", tail)
            self.assertNotIn("SECRETTOKEN", tail)
            self.assertNotIn("another run", tail)

    def test_no_log_is_said(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as out:
            notes = []
            PAIR.collect_acpmux(out, "", None, notes.append, root=root)
            self.assertIn("no acpmux daemon.log", notes[0])
            self.assertEqual(PAIR.acpmux_daemon_tail(root=root), "no acpmux daemon.log")

    def test_the_leg_and_the_rig_report_the_agent_service(self):
        self.assertIn("acpmux_daemon_tail(home=", inspect.getsource(PAIR.read_on_phone_leg))
        self.assertIn("collect_acpmux(a.out, tag, rig_started, note, bundle=mac_bundle)", inspect.getsource(PAIR.main))

    def test_the_second_reply_is_waited_for_without_the_pane(self):
        # Once the chat's workspace is parked, debug.agent_pane finds no pane there: the wait went through it and
        # always failed, and the log marker read there was 0 (review of #76754).
        source = inspect.getsource(PAIR.read_on_phone_leg)
        leave = source.index('"workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})\n    done, why')
        self.assertLess(source.index("marker = max("), leave)
        self.assertIn("e[\"seq\"] > marker", source)
        self.assertIn('acpmux_wait_reply(mac_app, where, session, "tick19")', source)
        self.assertNotIn('"tick19" in str((chat()', source)

    def test_acpmux_wait_names_what_is_missing(self):
        with tempfile.TemporaryDirectory() as app:
            done, why = PAIR.acpmux_wait_reply(app, {}, "s1", "tick19")
            self.assertFalse(done)
            self.assertIn("no acpmux in the app", why)
            binary = Path(app, "Contents/Resources/bin/acpmux")
            binary.parent.mkdir(parents=True)
            binary.write_text("#!/bin/sh\necho \"$ACPMUX_SOCKET $*\" >> \"$(dirname \"$0\")/calls\"\n")
            binary.chmod(0o755)
            done, why = PAIR.acpmux_wait_reply(app, {}, "s1", "tick19")
            self.assertFalse(done)
            self.assertIn("no session or app acpmux", why)
            done, why = PAIR.acpmux_wait_reply(app, {"socket_path": "/tmp/a.sock", "home": app}, "s1", "tick19")
            self.assertTrue(done, why)
            calls = Path(binary.parent, "calls").read_text().splitlines()
            self.assertEqual(len(calls), 2)
            self.assertTrue(calls[0].startswith("/tmp/a.sock wait s1 --timeout "))
            self.assertTrue(calls[0].endswith("--match tick19"))
            self.assertTrue(calls[1].endswith("--until ready"))


class ReadOnPhoneProjectFolder(unittest.TestCase):
    """A chat New Agent Chat makes in a new workspace started with no folder (path.no_start_folder, step 3f585f92):
    the leg picks a project folder of the run, trusted in the run HOME's agent files as a person trusts one."""

    def test_the_folder_is_made_and_trusted_in_both_agents_files_of_the_run_home(self):
        import os
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as rig:
            Path(home, ".claude.json").write_text(json.dumps({"projects": {"/other": {"x": 1}}, "keep": True}))
            folder = PAIR.trust_project_folder(os.path.join(rig, "read-on-phone"), {"HOME": home})
            self.assertEqual(folder, os.path.realpath(os.path.join(rig, "read-on-phone")))
            self.assertEqual(os.stat(folder).st_mode & 0o777, 0o700)
            claude = json.loads(Path(home, ".claude.json").read_text())
            self.assertTrue(claude["projects"][folder]["hasTrustDialogAccepted"])
            self.assertEqual(claude["projects"]["/other"], {"x": 1})
            self.assertTrue(claude["keep"])
            codex = Path(home, ".codex/config.toml").read_text()
            self.assertIn(f"[projects.{json.dumps(folder)}]\ntrust_level = \"trusted\"", codex)

    def test_a_second_run_in_one_home_adds_no_second_codex_table(self):
        # Review 3: a repeated `[projects."<folder>"]` table is not TOML; the agents would refuse the whole file.
        import os
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as rig:
            first = PAIR.trust_project_folder(os.path.join(rig, "p"), {"HOME": home})
            PAIR.trust_project_folder(os.path.join(rig, "p"), {"HOME": home})
            codex = Path(home, ".codex/config.toml").read_text()
            self.assertEqual(codex.count(f"[projects.{json.dumps(first)}]"), 1)

    def test_a_claude_file_it_cannot_read_is_left_as_it_was(self):
        # Review 3: a file that does not parse (a write in progress) was replaced by {"projects": ...}.
        import os
        for bad in ("{not json", "[1, 2]"):
            with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as rig:
                Path(home, ".claude.json").write_text(bad)
                with self.assertRaises(ValueError):
                    PAIR.trust_project_folder(os.path.join(rig, "p"), {"HOME": home})
                self.assertEqual(Path(home, ".claude.json").read_text(), bad)
                self.assertEqual(sorted(os.listdir(home)), [".claude.json"])

    def test_the_leg_picks_it_on_the_chat_before_the_first_send(self):
        source = inspect.getsource(PAIR.read_on_phone_leg)
        # The folder is in New Agent Chat's own arguments (its seed), before the chat starts (step 79a8c9e7).
        seed = source.index('{"cwd": folder}')
        self.assertLess(source.index("folder = trust_project_folder(project)"), seed)
        self.assertLess(seed, source.index('"action": "palette.newAgentChat"'))
        self.assertIn('"args": args', source)
        pick = source.index('pane("pick_folder", pane=pane_id, cwd=folder)')
        self.assertLess(source.index("pane_id = keyed"), pick)
        self.assertLess(pick, source.index('text="ticking:3:50"'))
        self.assertIn('project=os.path.join(rig, "read-on-phone")', inspect.getsource(PAIR.main))


class PrivateAcpmuxRoot(unittest.TestCase):
    """acpmux refuses a state folder with a writable extended ACL; an owned worker's step HOME passed one down
    (an owned Mac, step aead92fb: "it stopped too often"). The rig makes the root 0700 and removes every ACL below it."""

    def test_darwin_root_is_made_private_and_its_acls_removed(self):
        import os
        calls = []

        def run(argv, **_):
            calls.append(argv)
            out = ".acpmux:\ndrwx------+ 2 u g 64 .acpmux\n 0: group:everyone allow add_file,add_subdirectory,file_inherit\n" \
                if argv[0] == "/bin/ls" else ""
            return subprocess.CompletedProcess(argv, 0, out, "")

        with tempfile.TemporaryDirectory() as home:
            root = os.path.join(home, ".acpmux")
            os.makedirs(root, mode=0o777)
            said = PAIR.private_acpmux_root(root, run=run, platform="darwin")
            self.assertEqual(os.stat(root).st_mode & 0o777, 0o700)
        self.assertIn(["/bin/chmod", "-R", "-N", root], calls)
        self.assertIn("1 ACL entry removed", said)

    def test_a_failed_removal_is_said(self):
        def run(argv, **_):
            return subprocess.CompletedProcess(argv, 1 if argv[0] == "/bin/chmod" else 0, "", "Operation not permitted")

        with tempfile.TemporaryDirectory() as home:
            said = PAIR.private_acpmux_root(str(Path(home, ".acpmux")), run=run, platform="darwin")
        self.assertIn("could not be removed: Operation not permitted", said)

    def test_an_acl_above_home_moves_the_root_out_of_that_tree(self):
        # acpmux checks every ancestor of its state folder; the step HOME itself held the entry (an owned Mac, aead92fb).
        import os

        with tempfile.TemporaryDirectory() as work:
            home = os.path.join(os.path.realpath(work), "steps", "9", "home")
            os.makedirs(home)

            def run(argv, **_):
                out = "drwxr-xr-x+ 3 u g 96 home\n 0: group:everyone inherited allow add_file,add_subdirectory\n" \
                    if argv[-1] == home else "drwxr-xr-x 3 u g 96 x\n"
                return subprocess.CompletedProcess(argv, 0, out, "")

            made = []

            def mkdtemp(prefix, dir):
                made.append((prefix, dir))
                return tempfile.mkdtemp(prefix=prefix, dir=work)

            env = {"HOME": home}
            ok = lambda path: os.stat_result((0o40755, 0, 0, 0, os.getuid(), 0, 0, 0, 0, 0))
            got = PAIR.unsafe_state_ancestor(os.path.join(home, ".acpmux"), run=run, lstat=ok)
            self.assertEqual(got, (home, f"{home} has a writable extended ACL"))
            root, why, owned = PAIR.choose_acpmux_root(False, run=run, platform="darwin", environ=env, mkdtemp=mkdtemp,
                                                       lstat=ok)
            self.assertTrue(owned)
            self.assertEqual(made, [("pair-acpmux-", "/private/tmp")])
            self.assertIn(f"{home} has a writable extended ACL", why)
            self.assertEqual(os.stat(root).st_mode & 0o777, 0o700)
            # No ACL: HOME's root, as before; a hold always keeps HOME's.
            clean = lambda argv, **_: subprocess.CompletedProcess(argv, 0, "drwx------ 2 u g 64 x\n", "")
            got = PAIR.choose_acpmux_root(False, run=clean, platform="darwin", environ=env, lstat=ok)
            self.assertEqual((got[0], got[2]), (os.path.join(home, ".acpmux"), False))
            got = PAIR.choose_acpmux_root(True, run=run, platform="darwin", environ=env)
            self.assertEqual((got[0], got[2]), (os.path.join(home, ".acpmux"), False))

    def test_a_non_sticky_writable_or_foreign_folder_above_home_moves_the_root(self):
        # An AWS Mac, step 07ba98b3: `/Volumes/ephemeral0 is a non-sticky writable ancestor of the state
        # directory`, ten daemon exits, then "it stopped too often". acpmux's other ancestor rule: the owner.
        import os

        clean = lambda argv, **_: subprocess.CompletedProcess(argv, 0, "drwxr-xr-x 2 u g 64 x\n", "")
        me = os.getuid()
        home = "/Volumes/ephemeral0/cmux-ci/fleet-worker/steps/07ba/home"

        def lstat_with(bad, mode, owner=me):
            def lstat(path):
                if path.endswith("/.acpmux"):
                    raise FileNotFoundError(path)
                return os.stat_result(((mode if path == bad else 0o40755), 0, 0, 0, (owner if path == bad else me),
                                       0, 0, 0, 0, 0))
            return lstat

        got = PAIR.unsafe_state_ancestor(home + "/.acpmux", run=clean, lstat=lstat_with("/Volumes/ephemeral0", 0o40777))
        self.assertEqual(got, ("/Volumes/ephemeral0", "/Volumes/ephemeral0 is a non-sticky writable folder (0777)"))
        # Sticky and writable (as /private/tmp is) passes; so does root as the owner.
        sticky = lstat_with("/Volumes/ephemeral0", 0o41777, owner=0)
        self.assertEqual(PAIR.unsafe_state_ancestor(home + "/.acpmux", run=clean, lstat=sticky), (None, None))
        other = lstat_with("/Volumes", 0o40755, owner=me + 1)
        self.assertEqual(PAIR.unsafe_state_ancestor(home + "/.acpmux", run=clean, lstat=other)[0], "/Volumes")
        made = []

        def mkdtemp(prefix, dir):
            made.append(dir)
            return tempfile.mkdtemp(prefix=prefix)

        root, why, owned = PAIR.choose_acpmux_root(False, run=clean, platform="darwin", environ={"HOME": home},
                                                   mkdtemp=mkdtemp, lstat=lstat_with("/Volumes/ephemeral0", 0o40777))
        try:
            self.assertTrue(owned)
            self.assertEqual(made, ["/private/tmp"])
            self.assertIn("non-sticky writable folder", why)
        finally:
            os.rmdir(root)

    def test_an_ancestor_it_cannot_read_counts_as_refused(self):
        # acpmux fails on an ancestor whose metadata or ACL it cannot read; so does the rig (review 3).
        import os
        me = os.getuid()
        ok = lambda path: os.stat_result((0o40755, 0, 0, 0, me, 0, 0, 0, 0, 0))
        failing = lambda argv, **_: subprocess.CompletedProcess(argv, 1, "", "ls: Permission denied")
        got = PAIR.unsafe_state_ancestor("/a/b", run=failing, lstat=ok)
        self.assertEqual(got[0], "/a/b")
        self.assertIn("ACL cannot be read", got[1])

        def lstat(path):
            if path == "/a":
                raise PermissionError(13, "Permission denied", path)
            return ok(path)

        clean = lambda argv, **_: subprocess.CompletedProcess(argv, 0, "drwxr-xr-x 2 u g 64 x\n", "")
        got = PAIR.unsafe_state_ancestor("/a/b", run=clean, lstat=lambda p: ok(p) if p != "/a" else lstat(p))
        # /a/b exists, /a cannot be read: refused at /a.
        self.assertEqual(got, ("/a", "/a cannot be read (Permission denied)"))

    def test_the_chosen_root_is_what_every_later_lookup_names(self):
        self.assertEqual(PAIR.app_acpmux_root({"HOME": "/h", PAIR.ACPMUX_ROOT_ENV: "/private/tmp/pair-acpmux-1"}),
                         "/private/tmp/pair-acpmux-1")
        source = inspect.getsource(PAIR.main)
        self.assertLess(source.index("os.environ[ACPMUX_ROOT_ENV] = acpmux_root"),
                        source.index("CMUX_NEXT_ACPMUX_ROOT=app_acpmux_root()"))
        self.assertIn("shutil.rmtree(acpmux_root, ignore_errors=True)", source)

    def test_the_rig_does_it_before_the_app_starts(self):
        source = inspect.getsource(PAIR.main)
        self.assertLess(source.index("private_acpmux_root()"), source.index("install_test_agent_harness()"))


if __name__ == "__main__":
    unittest.main()
