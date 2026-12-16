"""typing-frame-bench.py agent_typing_verdict: a run is complete on its measurement (each key's frame and paint, in
order, with the exact text, joined to its native dispatch); a key with no listener or work stage is counted in
stage_missing and does not void the run. L2 on cmux20-bench at 8372af35 (2026-11-20) read incomplete over one key
whose work mark never came, of 200."""
import importlib.util
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.join(HERE, "..", "typing-frame-bench.py")


def load_bench():
    out = tempfile.mkdtemp(prefix="typing-verdict-test-")
    before = set(os.listdir(tempfile.gettempdir()))
    with mock.patch.object(sys, "argv", ["typing-frame-bench.py", "--app", "/nonexistent.app", "--tag", "verdict-test",
                                         "--out", out]):
        spec = importlib.util.spec_from_file_location("typing_frame_bench", BENCH)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
    made = set(os.listdir(tempfile.gettempdir())) - before
    for name in made | {os.path.basename(out)}:
        if name.startswith(("typing-verdict-test-", "typing-verdict-test", "typing-work-verdict-test-")):
            shutil.rmtree(os.path.join(tempfile.gettempdir(), name), ignore_errors=True)
    return mod


bench = load_bench()


def run(text, **broken):
    """Samples and native dispatches for TEXT, each key painted 10 ms after its dispatch; broken[i] edits sample i."""
    samples, dispatch = [], []
    for i, key in enumerate(text):
        sample = {"key": key, "frame": 5.0, "paint": 9.0, "listener": 1.0, "work": 3.0, "paint_epoch_ms": 1000.0 + i * 50 + 10}
        sample.update(broken.get(f"k{i}", {}))
        samples.append({k: v for k, v in sample.items() if v is not None})
        dispatch.append({"epoch_ms": 1000.0 + i * 50})
    return {"samples": samples, "composer_text": text}, dispatch


class AgentTypingVerdict(unittest.TestCase):
    TEXT = bench.agent_expected_text(5)

    def test_a_key_without_its_work_stage_is_counted_and_the_run_stays_complete(self):
        stats, dispatch = run(self.TEXT, k2={"work": None}, k4={"listener": None, "work": None})
        verdict = bench.agent_typing_verdict(stats, self.TEXT, dispatch)
        self.assertTrue(verdict["complete"])
        self.assertEqual(verdict["stage_missing"], {"listener": 1, "work": 2})
        self.assertEqual(verdict["dispatch_to_after_frame_p95_ms"], 10.0)

    def test_a_key_without_its_frame_or_paint_is_not_measured(self):
        for field in ("frame", "paint"):
            stats, dispatch = run(self.TEXT, k1={field: None})
            self.assertFalse(bench.agent_typing_verdict(stats, self.TEXT, dispatch)["complete"], field)

    def test_a_lost_or_reordered_key_is_never_complete(self):
        stats, dispatch = run(self.TEXT)
        stats["samples"].pop()
        self.assertFalse(bench.agent_typing_verdict(stats, self.TEXT, dispatch[:-1])["complete"])
        stats, dispatch = run("abdce")
        stats["composer_text"] = self.TEXT
        self.assertFalse(bench.agent_typing_verdict(stats, self.TEXT, dispatch)["key_order_ok"])


def bounded_wait(read, *args, **kwargs):
    return next((value for _ in range(4) if (value := read())), None)


class ChatSetup(unittest.TestCase):
    def setUp(self):
        self.events = []
        self.shown = {"dock": "old"}
        self.opened = False
        self.moved = False
        self.reads = 0
        self.load = {"made": False, "chat_panes": [], "workspaces": []}
        bench_patch = mock.patch.multiple(
            bench, LOAD=self.load, SESSION="light", wait=bounded_wait, note=mock.Mock(), rpc=self.rpc,
            workspaces=self.workspaces, surface_panes=self.surfaces, action=self.action,
            cli=lambda *args: self.events.append(args) or mock.Mock(returncode=0))
        for patcher in (bench_patch, mock.patch.object(bench.opts, "chat_agent", "mock")):
            patcher.start()
            self.addCleanup(patcher.stop)

    def workspaces(self):
        if self.opened and not self.moved:
            self.reads += 1
            if self.reads >= 2:
                self.shown["dock"] = "pending_tab_new" if self.reads == 2 else "new"
        panes = [{"id": pane, "selected_tab": tab, "tabs": [{"kind": "conversation", "id": tab}]}
                 for pane, tab in self.shown.items()]
        return [{"id": "ws", "name": "typing chat", "screens": [{"panes": panes}]}]

    def surfaces(self):
        return [{"pane": pane, "selected_tab": tab, "shown_tab": tab, "focused": True}
                for pane, tab in self.shown.items()]

    def action(self, name, *args, **kwargs):
        self.events.append((name, kwargs.get("focus")))
        if name == "palette.newAgentChat":
            self.opened = True
        return {"error": {"not_run": False, "state": "in_progress"}}

    def rpc(self, method, params, **kwargs):
        action = params["action"]
        pane = params.get("pane")
        self.events.append((action, pane))
        if action == "tab.moveToNewSplit":
            self.assertEqual(params["target"], "tab:new")
            self.assertEqual(params["args"], {"direction": "right"})
            self.shown = {"dock": "old", "split": "new"}
            self.moved = True
        return {"pane": pane or "dock", "engine": "cef", "document_ready": True, "composer_visible": True}

    def test_late_open_moves_only_the_fresh_tab_out_of_a_shared_dock(self):
        self.load.update(agentpane_pane="dock", agentpane_ws="ws")
        self.assertEqual(bench.open_agent_chat(), ("split", "cef"))
        self.assertEqual(self.events.count(("palette.newAgentChat", True)), 1)
        self.assertIn(("select_session", "split"), self.events)
        self.assertNotIn(("select_session", "dock"), self.events)
        self.assertNotIn(("readiness", None), self.events)

    def test_no_new_tab_does_not_attach_to_old_chat_or_repeat_the_action(self):
        self.load.update(agentpane_pane="dock", agentpane_ws="ws")
        self.reads = -20
        with self.assertRaisesRegex(RuntimeError, "new chat"):
            bench.open_agent_chat()
        self.assertEqual(self.events, [("palette.newAgentChat", True)])

    def test_focused_workspace_and_new_tab_precede_agent_probe(self):
        bench.ensure_agentpane()
        self.assertEqual(self.events[0][:2], ("workspace", "create"))
        self.assertIn("--focus", self.events[0])
        self.assertLess(self.events.index(("palette.newAgentChat", True)), self.events.index(("readiness", "dock")))

    def test_failed_load_cannot_be_reused(self):
        with mock.patch.dict(bench.LOADSPEC, busy=0, chats=1, cpu=False), \
                mock.patch.object(bench, "open_agent_chat", side_effect=RuntimeError("no new chat")):
            with self.assertRaises(RuntimeError):
                bench.make_load(None)
            self.assertFalse(self.load["made"])

    def test_mock_stream_requires_a_reply_from_the_requested_pane(self):
        good = {"pane": "a", "deltas": 10, "chars": 100}
        replies = [good, dict(good, pane="b"), dict(good, error="timeout"), dict(good, deltas=0), {}]
        with mock.patch.object(bench, "rpc", side_effect=replies):
            stream = bench.chat_streams(["a"])
            for i in range(len(replies)):
                stream.step(i)
            self.assertEqual(bench.stream_successes([stream], 0, float("inf")), {"a": 1})
            self.assertEqual(bench.chat_streams(["a"]).deliveries, [])

    def test_warmup_and_late_replies_do_not_prove_streaming_during_typing(self):
        stream = mock.Mock(deliveries=[("warmup", 0, 1), ("during", 1, 3), ("late", 4, 5)])
        self.assertEqual(bench.stream_successes([stream], 2, 4), {"during": 1})


class ComposerFocus(unittest.TestCase):
    def test_reacquires_native_focus_in_the_selected_page_child_window(self):
        inactive = {"app_active": False, "key_window": None}
        active = {"app_active": True, "key_window": "CefNSWindow", "windows": [
            {"is_key": False, "model": {"resolved_pane": "chat", "resolved_tab": "tab"}}]}
        composer = {"pane": "chat", "focused": True, "native": True, "input_ready": True}
        def rpc(method, params=None, **kwargs):
            if method == "debug.focus":
                return active if activate.called else inactive
            return dict(composer, native=activate.called)

        with mock.patch.multiple(bench, rpc=rpc, wait=bounded_wait, LOAD={"chat_tabs": {"chat": "tab"}}), \
                mock.patch.object(bench, "foreground_activation", return_value={"focus": active}) as activate:
            reply, focus = bench.focus_agent_composer("chat")
            self.assertTrue(reply["native"])
            self.assertTrue(focus["app_active"])
            activate.assert_called_once()

    def test_lock_or_wrong_selected_tab_does_not_allow_typing(self):
        for locked in (True, False):
            report = {"app_active": True, "screen_locked": locked, "key_window": "CefNSWindow",
                      "windows": [{"model": {"resolved_pane": "chat", "resolved_tab": "other"}}]}
            composer = {"pane": "chat", "focused": True, "native": True, "input_ready": True}
            with mock.patch.multiple(bench, wait=bounded_wait, LOAD={"chat_tabs": {"chat": "tab"}},
                                     rpc=lambda method, *a, **k: report if method == "debug.focus" else composer), \
                    mock.patch.object(bench, "foreground_activation", return_value={"focus": report}) as activate:
                with self.assertRaises(RuntimeError):
                    bench.focus_agent_composer("chat")
                if locked:
                    activate.assert_not_called()


class StreamLoadMissing(unittest.TestCase):
    """cmux20-bench at 8372af35 (2026-11-20): all 18 real-agent chats stayed new_chat pending (attached=False), so L1,
    L2, L3 and L5 measured no stream while their runs read complete. A chat that never attached is named instead."""

    def test_a_real_chat_that_never_attached_names_the_missing_stream(self):
        with mock.patch.object(bench.opts, "chat_agent", "real"):
            attach = {"a": {"attached": True}, "b": {"attached": False}, "c": {"attached": False}}
            self.assertEqual(bench.stream_load_missing(["a", "b", "c"], attach),
                             "2 of 3 streaming chats never attached to the agent, so their streams never ran")
            self.assertEqual(bench.stream_load_missing(["d"], attach),
                             "1 of 1 streaming chats never attached to the agent, so their streams never ran")
            self.assertIsNone(bench.stream_load_missing(["a"], attach))
            self.assertIsNone(bench.stream_load_missing([], attach), "a mode with no stream misses none")

    def test_the_mock_agent_streams_without_a_session(self):
        with mock.patch.object(bench.opts, "chat_agent", "mock"):
            self.assertIsNone(bench.stream_load_missing(["b"], {"b": {"attached": False}}))


class SeedShort(unittest.TestCase):
    """cmux23 at f9ea9362 (2026-11-20): L3 seeded 99,999 of 100,000 rows (whole three-row turns) and read short."""

    def test_the_last_partial_turn_is_not_a_short_seed(self):
        self.assertFalse(bench.seed_short({"requested": 100000, "rows": 99999}))
        self.assertFalse(bench.seed_short({"requested": 100000, "rows": 100000}))

    def test_a_seed_a_turn_or_more_short_is_named(self):
        self.assertTrue(bench.seed_short({"requested": 100000, "rows": 99997}))
        self.assertTrue(bench.seed_short({"requested": 100000, "rows": 0}))


class LaunchProbe(unittest.TestCase):
    def test_only_chat_typing_uses_the_foreground_launch(self):
        with tempfile.TemporaryDirectory() as out, mock.patch.object(bench, "BenchApp") as app, \
                mock.patch.multiple(bench, OUT=out, LOAD={}, results={}, rpc=lambda *args: {"screen_locked": True},
                                    note=mock.Mock(), app=None, SESSION="light", SOCKET="", CONFIG="", LAUNCH_SWITCH=None):
            app.return_value.scratch = out
            for surface in ("home", "agentpane"):
                with mock.patch.object(bench.opts, "surfaces", surface):
                    bench.run_session("light", ["idle"], "blur-glassClear")
                    env = app.call_args.kwargs["env"]
                    self.assertEqual(env.get("CMUX_NEXT_NO_ACTIVATE", "1"), None if surface == "agentpane" else "1")

    def test_lazy_first_key_keeps_samples_from_repeated_launches_separate(self):
        paths, measured = [], []

        def rpc(method, *args, **kwargs):
            if method == "debug.key":
                # The app creates its probe on first use, after type_keys counted existing rows.
                path = app.call_args.kwargs["env"]["CMUX_NEXT_TYPING_PROBE"]
                paths.append(path)
                with open(path, "w") as output:
                    output.write(f"index,complete,commit_ms\n0,1,{len(paths)}\n")
            return {}

        def measure(phase, pid):
            rows, _, _ = bench.type_keys(1, {}, "commit_ms")
            measured.append([row["commit_ms"] for row in rows])

        with tempfile.TemporaryDirectory() as out, mock.patch.object(bench, "BenchApp") as app, \
                mock.patch.multiple(bench, OUT=out, PROBE=os.path.join(out, "typing.csv"), rpc=rpc,
                                    wait_until=mock.DEFAULT, results={"runs": []}, LOAD={}, app=None,
                                    SESSION="light", SOCKET="", CONFIG="", LAUNCH_SWITCH=None, ROUND=0, ARM=None), \
                mock.patch.multiple(bench.opts, surfaces="home", rounds=1, interval=0), \
                mock.patch.dict(bench.SURFACES, {"home": measure}):
            app.return_value.scratch = out
            for _ in range(2):
                bench.run_session("light", ["idle"], "blur-glassClear")

            self.assertEqual(measured, [["1"], ["2"]])
            self.assertEqual(paths[0], os.path.join(out, "typing.csv"))
            self.assertNotEqual(paths[0], paths[1])
            self.assertTrue(all(os.path.isfile(path) for path in paths))


class KeyVerdicts(unittest.TestCase):
    """A surface whose keys the key router consumes measures nothing, and before key_verdicts said nothing about why:
    #45273's fleet run typed 80 keys into the chat and read 0 probe rows with no reason named (2026-11-23). What
    `debug.key` answered for each key is kept beside the measurement."""

    def type_keys(self, replies):
        """type_keys over len(REPLIES) keys, each `debug.key` answering replies[i]; no probe row lands."""
        seen = iter(replies)
        with mock.patch.object(bench, "rpc", lambda *a, **k: next(seen)), \
             mock.patch.object(bench, "probe_rows", lambda: []), \
             mock.patch.object(bench, "wait_until", lambda *a, **k: None), \
             mock.patch.object(bench.opts, "words", False), \
             mock.patch.object(bench.opts, "interval", 0):
            return bench.type_keys(len(replies), {}, "key_to_frame_ms")

    def test_the_router_eating_every_key_is_named_in_the_verdicts(self):
        eaten = {"handled_by": "app", "action": "focusComposer", "window_kind": "main"}
        rows, trips, verdicts = self.type_keys([eaten] * 3)
        self.assertEqual(rows, [], "a key the router consumed opens no probe sample")
        self.assertEqual(verdicts, {"app/focusComposer@main": 3})

    def test_the_dispatched_route_and_an_error_are_counted_apart(self):
        rows, trips, verdicts = self.type_keys([
            {"handled_by": "page", "action": "insertText", "window_kind": "main"},
            {"handled_by": "page", "action": "insertText", "window_kind": "main"},
            {"error": "no focused window"},
            None,
        ])
        self.assertEqual(verdicts, {"page/insertText@main": 2, 'error:"no focused window"': 1,
                                    "no reply (NoneType)": 1})
        self.assertEqual(len(trips), 4, "every key is timed, whoever handled it")


if __name__ == "__main__":
    unittest.main()
