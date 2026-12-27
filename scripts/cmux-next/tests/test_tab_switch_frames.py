"""tab_switch_frames.py's control calls and setup-fault rows, without an app: the NIGHTLY run of 2026-11-15 died on
`Control.action() got multiple values for argument 'name'` (agent.harness.add's own `name` argument)."""
import json
import os
import socket
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import tab_switch_frames as tsf  # noqa: E402
import tab_switch_sidebar as scroll  # noqa: E402


def stream_event(at, kind="agent_message_chunk", text="word1 "):
    return json.dumps({"at": at, "kind": kind, "msg": {"params": {"update": {"content": {"text": text}}}}})


class SidebarScroll(unittest.TestCase):
    def test_long_chat_requires_transcript_marker_in_visible_window(self):
        marker = "tab-switch-fixture-end-100000"
        driver = mock.Mock()
        harness = tsf.Harness(None, types.SimpleNamespace(control=None, process=types.SimpleNamespace(pid=12)),
                              types.SimpleNamespace(session=driver), None)
        windows = {"windows": [{"window_id": 1, "is_on_screen": False}, {"window_id": 2, "is_on_screen": True}]}
        driver.tool.side_effect = [windows, {"tree_markdown": "Loading chat"},
                                   windows, {"elements": [{"label": marker}]}]
        with mock.patch.object(harness, "chat_tail_in_screenshot", return_value=False) as screenshot:
            self.assertFalse(harness.chat_tail_rendered(marker))
            self.assertTrue(harness.chat_tail_rendered(marker))
        screenshot.assert_called_once_with(marker, {"pid": 12, "window_id": 2, "timeout_ms": 8000})
        self.assertEqual(driver.tool.call_args.args[0], "get_window_state")
        self.assertEqual(driver.tool.call_args.args[1]["window_id"], 2)

    def test_long_chat_falls_back_to_fresh_window_pixels_when_accessibility_is_unavailable(self):
        marker = "tab-switch-fixture-end-100000"
        driver = mock.Mock()
        app = types.SimpleNamespace(control=None, process=types.SimpleNamespace(pid=12))
        with tempfile.TemporaryDirectory() as folder:
            harness = tsf.Harness(types.SimpleNamespace(out=folder), app, types.SimpleNamespace(session=driver), folder)

            def tool(name, params):
                if name == "list_windows":
                    return {"windows": [{"window_id": 2, "pid": 12, "is_on_screen": True}]}
                self.assertEqual(params["window_id"], 2)
                if params["include_accessibility_tree"]:
                    raise tsf.capture.CaptureError("no accessibility tree")
                self.assertTrue(params["include_screenshot"])
                with open(params["screenshot_out_file"], "wb") as handle:
                    handle.write(b"new screenshot")
                return {}

            ocr = os.path.join(folder, "chat-tail-ocr")
            with open(ocr, "w", encoding="utf-8"):
                pass
            driver.tool.side_effect = tool
            output = types.SimpleNamespace(stdout=marker, stderr="", returncode=0)
            with mock.patch.object(tsf.subprocess, "run", return_value=output) as run:
                self.assertTrue(harness.chat_tail_rendered(marker))
            screenshot = os.path.join(folder, "chat-tail", "window.png")
            self.assertEqual(run.call_args.args[0], [ocr, screenshot])
            with open(os.path.join(folder, "chat-tail", "readback.json"), encoding="utf-8") as handle:
                self.assertEqual(json.load(handle)["text"], marker)

            driver.tool.side_effect = lambda name, params: {} if params.get("include_screenshot") else tool(name, params)
            with mock.patch.object(tsf.subprocess, "run", return_value=output) as run:
                with self.assertRaisesRegex(tsf.Unmeasurable, "no screenshot of chat window 2"):
                    harness.chat_tail_rendered(marker)
            run.assert_not_called()

    def test_counts_only_stream_chunks_inside_each_window(self):
        events = [stream_event(99), stream_event(100), stream_event(110, kind="user_message"),
                  stream_event(119, text="seeded text"), stream_event(120), stream_event(130), stream_event(149),
                  stream_event(150)]
        self.assertEqual(scroll.count_chunks(events, [(100, 120), (130, 150)]), [1, 2])

    def test_requested_streams_without_chunks_cannot_certify_scroll(self):
        samples = [{"start_unix_ms": 100, "end_unix_ms": 120, "complete": True},
                   {"start_unix_ms": 130, "end_unix_ms": 150, "complete": True}]
        one = types.SimpleNamespace(stdout="\n".join(stream_event(at) for at in (110, 140)))
        two = types.SimpleNamespace(stdout=stream_event(118))
        with mock.patch.object(scroll.subprocess, "run", side_effect=[one, two]) as run:
            scroll.verify_load(samples, types.SimpleNamespace(cli="acpmux", env={}), {"one": 100_000, "two": 0}, 2)
        self.assertEqual(run.call_args_list[0].args[0], ["acpmux", "session", "tail", "one", "--since", "100000"])
        self.assertEqual(samples[0]["stream_chunks"], {"one": 1, "two": 1})
        self.assertTrue(samples[0]["complete"])
        self.assertFalse(samples[1]["complete"])

    def test_a_dispatched_gesture_without_movement_is_incomplete(self):
        def rows(y):
            return {"windows": [{"window": "main", "rows": [{"key": "workspace(one)", "in_list": True,
                    "frame": {"y": 600}, "window_frame": {"y": y, "x": 0, "width": 220, "height": 30}}]}]}

        for y, complete in ((200, False), (-100, True)):
            with self.subTest(y=y):
                replies = {"debug.sidebar_rows": iter([rows(200), rows(200), rows(y)]),
                           "debug.sidebar_perf": iter([{"main_ns": 40}, {"main_ns": 80}]),
                           "debug.frames": iter([{"running": True},
                                                 {"running": True, "frames": 2, "refresh_ms": 16.67,
                                                  "intervals_ms": [16.67, 50.0]}])}

                def call(method, _params):
                    return next(replies[method]) if method in replies else {"installed": True}

                with mock.patch.object(scroll.time, "sleep"), mock.patch.object(scroll, "EVENTS", 3):
                    result = scroll.sample(types.SimpleNamespace(call=call))
                self.assertEqual(result["complete"], complete)
                self.assertEqual(result["dropped_refresh_slots"], 2)
                self.assertEqual(result["sidebar_perf_delta"], {"main_ns": 40})


class FakeApp:
    """A control socket that answers every request with {"result": {}} and keeps what it was sent.

    close() stops the server thread and joins it before closing the socket. Closing under a thread that is about to
    call accept() let the next test's FakeApp reuse the fd number, so the old thread accepted the new test's request
    and recorded it in the old list (IndexError on `requests[-1]` in CI under load, hq#12220)."""

    def __init__(self):
        self.folder = tempfile.mkdtemp(prefix="tsw-")
        self.path = os.path.join(self.folder, "c.sock")
        self.requests = []
        self.stopping = threading.Event()
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen(4)
        self.server.settimeout(0.05)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.stopping.is_set():
            try:
                conn, _ = self.server.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            conn.settimeout(None)
            with conn:
                buf = b""
                while not buf.endswith(b"\n"):
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                self.requests.append(json.loads(buf))
                conn.sendall(b'{"id": 1, "result": {}}\n')

    def close(self):
        self.stopping.set()
        self.thread.join()
        self.server.close()


class ControlCalls(unittest.TestCase):
    def setUp(self):
        self.app = FakeApp()
        self.control = tsf.Control(self.app.path)

    def tearDown(self):
        self.app.close()

    def test_an_action_argument_named_name_reaches_the_action(self):
        reply = self.control.action("agent.harness.add", focus=False, id="tab-switch-turns", name="tab-switch-turns",
                                    command="/usr/bin/python3", args="'agent.py'", protocol="acp", replace="true")
        self.assertEqual(reply, {})
        sent = self.app.requests[-1]
        self.assertEqual(sent["method"], "action.run")
        self.assertEqual(sent["params"]["action"], "agent.harness.add")
        self.assertEqual(sent["params"]["args"]["name"], "tab-switch-turns")
        self.assertNotIn("focus", sent["params"])

    def test_an_action_argument_named_action_reaches_the_action(self):
        self.control.action("x.y", action="inner")
        sent = self.app.requests[-1]["params"]
        self.assertEqual((sent["action"], sent["args"], sent["focus"]), ("x.y", {"action": "inner"}, True))


class DaemonSocket(unittest.TestCase):
    def test_hash_matches_the_shared_policy_fixture(self):
        key = "/Library/Application Support/cmux-build-worker/work/steps/efa0692bd81cf13857d13ae1/tmp/amd-clisid-43762/s.sock"
        self.assertEqual(f"{tsf.fnv1a64(key):016x}", "67717e3a5f009619")  # cases/environment.json

    def test_short_home_keeps_its_own_socket(self):
        self.assertEqual(tsf.acpmux_socket_for("/tmp/h/.acpmux", 501), "/tmp/h/.acpmux/acpmux.sock")

    def test_long_home_gets_its_own_short_socket(self):
        home = "/tmp/" + "x" * 96
        self.assertEqual(tsf.acpmux_socket_for(home, 501), f"/tmp/acpmux-501/{tsf.fnv1a64(home):016x}.sock")


class AgentsSetup(unittest.TestCase):
    def setUp(self):
        self.socket = FakeApp()
        self.addCleanup(self.socket.close)
        home = tempfile.TemporaryDirectory(prefix="tsf-")
        self.addCleanup(home.cleanup)
        smoke = types.SimpleNamespace(
            bundle_info=lambda bundle: ("test.bundle", "cmux"),
            fresh_env=lambda root, *_: {"HOME": str(root / "h")},
            login_keychain=lambda env: None,
        )
        self.app = tsf.App("/bundle", home.name, smoke)
        self.app.socket_path = os.path.join(home.name, "c.sock")
        open(self.app.socket_path, "w").close()
        with mock.patch.object(tsf.subprocess, "Popen") as launch, mock.patch.object(tsf, "Control") as control:
            launch.return_value.poll.return_value = None
            control.return_value.topology.return_value = {"workspaces": ["workspace_1"]}
            self.app.spawn()
            self.launch_env = launch.call_args.kwargs["env"]
        self.addCleanup(self.app.log.close)
        self.app.control = tsf.Control(self.socket.path)
        helpers = mock.patch.object(tsf, "mac_helpers", return_value=(None, types.SimpleNamespace(
            bundled_acpmux=lambda bundle: "/bundle/acpmux"
        )))
        self.addCleanup(helpers.stop)
        helpers.start()
        self.catalog = {tsf.TURNS_AGENT[0]: {}, tsf.STREAM_AGENT[0]: {}}

    def run_cli(self, args, **kwargs):
        self.assertEqual(kwargs["env"]["ACPMUX_HOME"], self.app.acpmux_home)
        self.assertEqual(kwargs["env"]["ACPMUX_SOCKET"], self.app.acpmux_socket)
        stdout = ""
        if args[1:] == ["daemon", "start"]:
            self.assertEqual(self.socket.requests, [])
        if args[1:] == ["daemon", "harnesses", "--json"]:
            self.assertEqual(len(self.socket.requests), 2)
            stdout = json.dumps({"harnesses": self.catalog})
        return types.SimpleNamespace(returncode=0, stdout=stdout, stderr="")

    def test_registers_both_test_agents_on_the_daemon_used_by_the_app(self):
        with mock.patch.object(tsf.subprocess, "run", side_effect=self.run_cli):
            agents = tsf.Agents(self.app, "/bundle")
        added = [r["params"] for r in self.socket.requests if r["params"].get("action") == "agent.harness.add"]
        self.assertEqual([a["args"]["id"] for a in added], [tsf.TURNS_AGENT[0], tsf.STREAM_AGENT[0]])
        self.assertEqual([a["args"]["name"] for a in added], [tsf.TURNS_AGENT[0], tsf.STREAM_AGENT[0]])
        self.assertEqual(self.launch_env["ACPMUX_HOME"], self.app.acpmux_home)
        self.assertEqual(self.launch_env["ACPMUX_SOCKET"], self.app.acpmux_socket)
        self.assertEqual(agents.env, self.launch_env)

    def test_surfaces_registration_refusal(self):
        with mock.patch.object(tsf.subprocess, "run", side_effect=self.run_cli), mock.patch.object(
                self.app.control, "action", return_value={"code": "unavailable", "message": "daemon not running"}):
            with self.assertRaisesRegex(tsf.Unmeasurable, "registering tab-switch-turns.*daemon not running"):
                tsf.Agents(self.app, "/bundle")

    def test_refuses_a_catalog_missing_the_stream_fixture(self):
        del self.catalog[tsf.STREAM_AGENT[0]]
        with mock.patch.object(tsf.subprocess, "run", side_effect=self.run_cli):
            with self.assertRaisesRegex(tsf.Unmeasurable, "tab-switch-stream is absent"):
                tsf.Agents(self.app, "/bundle")


class SessionCommands(unittest.TestCase):
    NEW_HELP = "Usage: acpmux [OPTIONS] [COMMAND]\n\nCommands:\n  new     Create a session\n  send    Send a prompt\n  race    x\n"
    OLD_HELP = "Usage: acpmux [OPTIONS] [COMMAND]\n\nCommands:\n  acp     ACP verbs\n  send    Send a prompt\n"

    def test_a_build_without_acp_creates_with_new(self):
        self.assertEqual(tsf.new_session_argvs(self.NEW_HELP), [["--json", "new"]])

    def test_an_older_build_creates_with_acp_new(self):
        self.assertEqual(tsf.new_session_argvs(self.OLD_HELP), [["--json", "acp", "new"]])

    def test_no_help_tries_both(self):
        self.assertEqual(tsf.new_session_argvs(""), [["--json", "new"], ["--json", "acp", "new"]])

    def test_session_id_from_any_shape(self):
        sid = "01a1e1cc-16d3-71d1-9d19-cd23eb5fa32d"
        self.assertEqual(tsf.session_id(json.dumps({"sessionId": sid})), sid)
        self.assertEqual(tsf.session_id(json.dumps({"session": {"id": sid}})), sid)
        self.assertEqual(tsf.session_id(f"created {sid}\n"), sid)
        self.assertIsNone(tsf.session_id('{"error": {"code": "usage"}}'))


class MarkerSync(unittest.TestCase):
    def test_transitions_are_the_flips_in_order(self):
        import tab_switch_capture as cap
        series = [[0.0, 10], [0.5, 12], [1.0, 240], [1.2, 241], [2.0, 9], [3.0, 250]]
        self.assertEqual(cap.transitions(series), [1.0, 2.0, 3.0])
        self.assertEqual(cap.transitions([]), [])


class SettleBlock(unittest.TestCase):
    """A block's pending switches judged on its frames: the leave flip's frame is the reference, the mark flip is t0."""

    def test_a_return_with_a_blank_frame_and_a_clean_return(self):
        import random
        import tab_switch_judge as judge
        w, h = 20, 10

        def tex(seed):
            rng = random.Random(seed)
            return bytes(rng.randrange(256) for _ in range(w * h))
        chat, term, blank = tex(1), tex(2), bytes([128]) * (w * h)
        frames = [(0.0, chat), (1.1, term), (2.004, blank), (2.012, chat),  # round 1: one blank frame, then the chat
                  (4.1, term), (5.003, chat)]                                # round 2: the chat on the first frame
        flips = {"a:leave": 1.0, "a:mark": 2.0, "a:end": 3.0, "b:leave": 4.0, "b:mark": 5.0, "b:end": 6.0}
        h_ = self.harness(w, h)
        judged = h_.settle_block([{"label": "a", "kind": "return", "shown": "chat"},
                                  {"label": "b", "kind": "return", "shown": "chat"}], frames, flips)
        (a, sa), (b, sb) = judged
        self.assertEqual(sa["blank_frames"], 1)
        self.assertEqual(sa["to_content_ms"], 12.0)
        self.assertIn("sheet", sa)
        self.assertEqual((sb["blank_frames"], sb["wrong_frames"], sb["to_content_ms"]), (0, 0, 3.0))
        self.assertEqual(judge.budget_fails(sb, "b"), [])

    def harness(self, w, h):
        rec = types.SimpleNamespace(w=w, h=h, frame_ms=1000 / 120, scale=1.0)
        args = types.SimpleNamespace(out=tempfile.mkdtemp(prefix="tsw-out-"), tolerance=0.002)
        hh = tsf.Harness(args, types.SimpleNamespace(control=None), rec, tempfile.mkdtemp(prefix="tsw-root-"))
        hh.content, hh.strip = (0, 0, w, h), None
        return hh


class LoadNames(unittest.TestCase):
    """The load modes fable-instant-at-any-load set (L0..L5), the older names, and combinations."""

    def test_modes(self):
        self.assertEqual(tsf.parse_load("L0"), {})
        self.assertEqual(tsf.parse_load("L1"), {"live": (60, 2000)})
        self.assertEqual(tsf.parse_load("L2")["bg_chats"], 10)
        self.assertTrue(tsf.parse_load("L3")["chat100k"])
        self.assertEqual(tsf.parse_load("L4"), tsf.parse_load("cpu-max"))
        l5 = tsf.parse_load("L5")
        for key in ("live", "bg_chats", "chat100k", "cpu", "stress"):
            self.assertIn(key, l5)

    def test_numbered_and_combined(self):
        self.assertEqual(tsf.parse_load("agents-12"), {"bg_chats": 12})
        self.assertEqual(tsf.parse_load("cpu-max+tabs-40+chat-100k"), {"cpu": True, "tabs": 40, "chat100k": True})
        self.assertEqual(tsf.parse_load("L1+L3")["live"], (60, 2000))
        for bad in ("L6", "agents-0", "tabs-", "gpu"):
            with self.assertRaises(ValueError):
                tsf.parse_load(bad)

    def test_stress_loads_run_last(self):
        self.assertEqual(tsf.order_loads(["L5", "L0", "L4+tabs-40", "L1"]), ["L0", "L4+tabs-40", "L1", "L5"])


class TargetedActions(unittest.TestCase):
    def test_target_rides_beside_the_args(self):
        app = FakeApp()
        self.addCleanup(app.close)
        tsf.Control(app.path).action("closeTab", focus=False, target="tab:t1")
        sent = app.requests[-1]["params"]
        self.assertEqual((sent["target"], sent["args"]), ("tab:t1", {}))

    def test_confirmation_required_runs_once_more_with_confirm(self):
        control = tsf.Control("/nonexistent")
        calls = []

        def call(method, params=None, timeout=30):
            calls.append(params)
            return {"error": {"code": "confirmation_required"}} if len(calls) == 1 else {}
        control.call = call
        self.assertEqual(control.action("closeWorkspace", target="workspace:w1"), {})
        self.assertEqual([c["args"] for c in calls], [{}, {"confirm": True}])
        self.assertEqual(calls[1]["target"], "workspace:w1")


class SettledAndOddities(unittest.TestCase):
    """settle_block adds settled_ms and the oddity log (each with its sheet) to every judged action."""

    def test_a_new_workspace_that_keeps_moving_after_its_content(self):
        import random
        w, h = 32, 32

        def tex(seed):
            rng = random.Random(seed)
            return bytes(rng.randrange(256) for _ in range(w * h))
        old, new = tex(1), tex(2)

        def sidebar(frame, value):
            out = bytearray(frame)
            for y in range(16):
                out[y * w:y * w + 16] = bytes([value]) * 16
            return bytes(out)
        frames = [(0.0, old), (1.010, sidebar(new, 10)), (1.050, sidebar(new, 90)), (1.120, sidebar(new, 200))]
        flips = {"n:leave": 0.999, "n:mark": 1.0, "n:end": 2.0}
        hh = SettleBlock().harness(w, h)
        hh.content = (16, 0, w, h)
        judged = hh.settle_block([{"label": "n", "kind": "settled", "strip": "sidebar"}], frames, flips)
        (_item, s), = judged
        self.assertEqual(s["to_content_ms"], 10.0)
        self.assertEqual(s["settled_ms"], 120.0)
        self.assertEqual(s["changed_after_first"], 2)
        kinds = {o["kind"]: o for o in s["oddities"]}
        self.assertIn("layout-after-content", kinds)
        self.assertTrue(os.path.exists(os.path.join(hh.args.out, kinds["layout-after-content"]["sheet"])))
        self.assertEqual(kinds["layout-after-content"]["ms"], 120.0)

    def test_an_at_item_is_judged_against_its_ref_flip_frame(self):
        import random
        w, h = 20, 10

        def tex(seed):
            rng = random.Random(seed)
            return bytes(rng.randrange(256) for _ in range(w * h))
        a, b = tex(1), tex(2)
        frames = [(0.0, a), (1.5, b), (2.008, a)]
        flips = {"n:leave": 0.9, "n:mark": 1.0, "n:end": 1.8, "s:leave": 1.9, "s:mark": 2.0, "s:end": 3.0}
        hh = SettleBlock().harness(w, h)
        judged = hh.settle_block([{"label": "s", "kind": "at", "ref_flip": "n:leave"}], frames, flips)
        (_item, s), = judged
        self.assertEqual(s["to_content_ms"], 8.0)
        self.assertTrue(s["end_matches_reference"])
        self.assertEqual(s["settled_ms"], 8.0)
        self.assertEqual(s["oddities"], [])


class ChatTabReadback(unittest.TestCase):
    def test_action_error_still_allows_a_tab_confirmed_by_session_id(self):
        control = mock.Mock()
        control.action.return_value = {"error": "action returned no destination"}
        harness = tsf.Harness(None, types.SimpleNamespace(control=control), None, None)
        harness.pane_id = "pane_1"
        tabs = [{"id": "tab_other", "agent_session": "other"},
                {"id": "pending_tab_chat", "agent_session": "chat"},
                {"id": "tab_chat", "agent_session": "chat"}]
        harness.pane_tabs = lambda: (tabs, None)
        self.assertEqual(harness.open_chat_tab("chat"), "tab_chat")
        control.action.assert_called_once_with("agent.openSessionTab", session="chat", target="pane:pane_1")

    def build_harness(self, opened, chats):
        """A harness whose chat opens answer OPENED in order and whose pane then holds CHATS' tabs."""
        control = mock.Mock()
        control.action.return_value = {}
        terminal = {"id": "tab_term", "terminal": "term_1"}
        control.focused_tabs.return_value = ([terminal], {"id": "pane_1"})
        harness = tsf.Harness(types.SimpleNamespace(), types.SimpleNamespace(control=control), None, self.root)
        harness.workspace_ids = mock.Mock(side_effect=[[], ["workspace_1"]])
        harness.open_chat_tab = mock.Mock(side_effect=opened)
        harness.pages_loaded = mock.Mock(return_value=True)
        harness.calibrate = mock.Mock()
        tabs = [terminal, *({"id": f"tab_{session}", "agent_session": session} for session in chats),
                {"id": "tab_chromium"}]
        harness.pane_tabs = mock.Mock(return_value=(tabs, None))
        return harness

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="tsw-")
        self.addCleanup(folder.cleanup)
        self.root = folder.name

    def test_build_measures_the_chat_it_opened(self):
        harness = self.build_harness(["tab_chat"], ["chat"])
        with mock.patch.object(tsf.time, "sleep"):
            harness.build("chat")
        self.assertEqual(harness.ids, {"terminal": "tab_term", "chat": "tab_chat", "chromium": "tab_chromium"})
        self.assertEqual(harness.index, {"terminal": 1, "chat": 2, "chromium": 3})

    def test_build_stops_when_the_measured_chat_did_not_open(self):
        # chat-long-return needs this chat with its long transcript on screen (#83713): one that arrives after its
        # open timed out was never checked for that, so the run has no number to give.
        harness = self.build_harness([tsf.Unmeasurable("chat open timed out")], ["chat"])
        with mock.patch.object(tsf.time, "sleep"), self.assertRaisesRegex(tsf.Unmeasurable, "chat open timed out"):
            harness.build("chat")
        harness.pane_tabs.assert_not_called()

    def test_build_rejects_a_second_chat_arriving_after_its_open_timed_out(self):
        harness = self.build_harness(["tab_chat", tsf.Unmeasurable("chat2 open timed out")], ["chat", "other"])
        with mock.patch.object(tsf.time, "sleep"), self.assertRaisesRegex(tsf.Unmeasurable, "unexpected chat tab"):
            harness.build("chat", "other")
        self.assertEqual(harness.chat2_note, "chat2 open timed out")


class SetupFaultRows(unittest.TestCase):
    def harness(self):
        args = types.SimpleNamespace(out=tempfile.mkdtemp(prefix="tsw-out-"))
        app = types.SimpleNamespace(control=None)
        h = tsf.Harness(args, app, None, tempfile.mkdtemp(prefix="tsw-root-"))
        h.chat_note = "chat setup: TypeError: boom"
        return h

    def test_a_failed_load_and_a_missing_chat_are_rows_with_their_reason(self):
        rows = self.harness().run(["agents"], 2, ["chat-long-return", "terminal-return"], None, [],
                                  {"agents": "agents setup: TypeError: boom"})
        by = {(r["name"], r["load"]): r for r in rows}
        self.assertEqual(set(by), {("chat-long-return", "agents"), ("terminal-return", "agents")})
        self.assertEqual(by[("chat-long-return", "agents")]["switches"], [])
        self.assertIn("chat setup", by[("chat-long-return", "agents")]["budget_fail"][0])
        self.assertIn("agents setup", by[("terminal-return", "agents")]["budget_fail"][0])


if __name__ == "__main__":
    unittest.main()
