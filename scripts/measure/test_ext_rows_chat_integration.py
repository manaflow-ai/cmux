"""A route-only success must never close the chat-widget drawing row."""
import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location("chat_integration_driver", Path(__file__).with_name("ext-rows-nightly.py"))
driver = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = driver
spec.loader.exec_module(driver)


class ChatDrawingIntegrationTests(unittest.TestCase):
    def run_row(self, drawing_checks, route_ok=True, control="isolated"):
        fixture = SimpleNamespace(row_chat_widget_drawn=Mock(return_value={"checks": drawing_checks}))
        with patch.object(driver, "row_chat_widget_routes", return_value={"checks": {"matched": route_ok}}), \
                patch.object(driver, "load", return_value=fixture), contextlib.redirect_stdout(io.StringIO()):
            result = driver.run_rows(SimpleNamespace(control=control), ["chat_widget"])["chat_widget"]
        return result, fixture

    def test_route_success_cannot_hide_failed_or_missing_drawing(self):
        for checks in ({"drawn": False}, {}):
            with self.subTest(checks=checks):
                result, _ = self.run_row(checks)
                self.assertFalse(result["ok"])

    def test_drawing_success_cannot_hide_route_failure(self):
        result, _ = self.run_row({"drawn": True}, route_ok=False)
        self.assertFalse(result["ok"])

    def test_both_required_evidence_sets_pass(self):
        result, fixture = self.run_row({"drawn": True})
        self.assertTrue(result["ok"])
        fixture.row_chat_widget_drawn.assert_called_once()

    def test_experiment_off_reads_unproven_on_routes_never_passed(self):
        # The user-only experiment is the person's gesture: an unattended run is unproven, not red, not green.
        drawing = {"checks": {}, "unproven": "needs the person", "skipped_checks": {"drawn_capture": "x"}}
        fixture = SimpleNamespace(row_chat_widget_drawn=Mock(return_value=drawing))
        for route_ok, expected in ((True, None), (False, False)):
            with self.subTest(route_ok=route_ok), \
                    patch.object(driver, "row_chat_widget_routes", return_value={"checks": {"matched": route_ok}}), \
                    patch.object(driver, "load", return_value=fixture), contextlib.redirect_stdout(io.StringIO()):
                result = driver.run_rows(SimpleNamespace(control="isolated"), ["chat_widget"])["chat_widget"]
                self.assertIs(result["ok"], expected)
                self.assertEqual(result["skipped_checks"], {"drawn_capture": "x"})

    def test_headless_mode_is_skipped_not_proven(self):
        result, fixture = self.run_row({"drawn": True}, control=None)
        self.assertIsNone(result["ok"])
        self.assertIn("skipped", result)
        fixture.row_chat_widget_drawn.assert_not_called()


class TypedSdkNpmTests(unittest.TestCase):
    def test_unpublished_sdk_is_unproven_and_a_wrong_or_unread_version_still_fails(self):
        package = {"version": "0.3.0"}
        checks, extra = driver.npm_checks({"version": None, "error": "HTTP 404"}, package)
        self.assertEqual(checks, {})
        self.assertIn("on_npm_at_shipped_version", extra["skipped_checks"])
        self.assertIn("unproven", extra)
        for npm, ok in (({"version": "0.3.0"}, True), ({"version": "0.2.0"}, False),
                        ({"version": None, "error": "HTTP 503"}, False),
                        ({"version": None, "error": "URLError: timed out"}, False)):
            with self.subTest(npm=npm):
                self.assertEqual(driver.npm_checks(npm, package), ({"on_npm_at_shipped_version": ok}, {}))


fixture = driver.load("chat_drawing_fixture_test", Path(__file__).with_name("ext-rows-chat-widget.py"))


class ChatFixtureEvidenceTests(unittest.TestCase):
    def test_bundled_cli_creates_local_session_and_rejects_failed_creation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cli = root / "Contents/Resources/bin/acpmux"
            cli.parent.mkdir(parents=True)
            cli.touch(mode=0o700)
            ctx = SimpleNamespace(app=root, work=root, rpc=Mock(side_effect=[
                {}, {"created": ["ws_fixture"]}, {}, {}]))
            with patch.object(fixture, "_agent_script", return_value=root / "agent.py"), \
                    patch.object(fixture, "_acpmux_socket", return_value="isolated.sock"), \
                    patch.object(fixture, "_read_completed_tool", return_value={"ok": True}) as completed, \
                    patch.object(fixture.subprocess, "run", return_value=SimpleNamespace(
                        returncode=0, stdout='{"sessionId":"fixture-session"}', stderr="")) as run:
                # The open does not wait, so its reply names no workspace (step 8d7d2eff62ae31fdcab55305): the
                # fixture shows the key it gave, asking again while the app has not listed it yet.
                not_listed = {"error": {"code": "not_found", "message": "no workspace"}}
                ctx.rpc.side_effect = [{"ok": True}, {"ran": True, "waited": False, "created": []},
                                       not_listed, {"ok": True}, {"ok": True}]
                got = fixture._start_transcript(ctx)
                self.assertTrue(got["ok"])
                opened = ctx.rpc.call_args_list[1].args[1]
                self.assertEqual(opened["args"], {"session": "fixture-session", "key": got["key"]})
                self.assertNotIn("session", opened)
                self.assertEqual(got["workspace"], got["key"])
                self.assertEqual(got["show_tries"], 2)
                for call in ctx.rpc.call_args_list[2:4]:
                    self.assertEqual(call.args[1]["args"], {"workspace": got["key"]})
                argv = run.call_args.args[0]
                self.assertEqual(argv[:2], [str(cli), "new"])
                self.assertEqual(argv[argv.index("--machine") + 1], "local")
                self.assertEqual(run.call_args.kwargs["env"]["ACPMUX_SOCKET"], "isolated.sock")
                run.return_value.returncode = 1
                self.assertFalse(fixture._start_transcript(ctx)["ok"])
                completed.assert_called_once()

    def test_a_workspace_never_listed_or_a_refused_open_opens_nothing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cli = root / "Contents/Resources/bin/acpmux"
            cli.parent.mkdir(parents=True)
            cli.touch(mode=0o700)
            not_listed = {"error": {"code": "not_found"}}
            for replies in ([{"ok": True}, {"ran": True}] + [not_listed] * 4,
                            [{"ok": True}, {"error": {"code": "invalid_arguments"}}]):
                ctx = SimpleNamespace(app=root, work=root, rpc=Mock(side_effect=replies))
                with self.subTest(replies=replies[1]), \
                        patch.object(fixture, "SHOW_WAIT_S", 0), \
                        patch.object(fixture, "_agent_script", return_value=root / "agent.py"), \
                        patch.object(fixture, "_acpmux_socket", return_value="isolated.sock"), \
                        patch.object(fixture, "_read_completed_tool", return_value={"ok": True}), \
                        patch.object(fixture.subprocess, "run", return_value=SimpleNamespace(
                            returncode=0, stdout='{"sessionId":"s"}', stderr="")):
                    got = fixture._start_transcript(ctx)
                    self.assertFalse(got["ok"])
                    self.assertIsNone(got["workspace"])
                    self.assertIn("error", got["shown"])

    def test_the_drawn_row_removes_its_harness_even_when_the_proof_raises(self):
        base = SimpleNamespace(install_customize=Mock(return_value={"installed": True}),
                               capture_marker=Mock(return_value={"drawn": False}))
        for start in (Mock(return_value={"ok": False}), Mock(side_effect=RuntimeError("boom"))):
            ctx = SimpleNamespace(token="tok-12345678", rpc=Mock(return_value={"ok": True}))
            with self.subTest(start=start), \
                    patch.object(fixture, "_read_running_copy", return_value={"ok": True}), \
                    patch.object(fixture, "_start_transcript", start):
                if start.side_effect:
                    with self.assertRaises(RuntimeError):
                        fixture.row_chat_widget_drawn(ctx, base)
                else:
                    self.assertEqual(fixture.row_chat_widget_drawn(ctx, base)["harness_removed"], {"ok": True})
                removed = ctx.rpc.call_args_list[-1].args[1]
                self.assertEqual(removed["action"], "agent.harness.remove")
                self.assertEqual(removed["args"], {"id": fixture.HARNESS_ID})

    def test_config_check_never_writes_user_only_setting(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "cmux-next.json"
            self.assertFalse(fixture.prepare_test_copy_config(path)["ok"])
            self.assertFalse(path.exists())
            for value in (False, True):
                original = json.dumps({"experiments": {"chatWidgets": value}, "other": 42})
                path.write_text(original)
                self.assertEqual(fixture.prepare_test_copy_config(path)["ok"], value)
                self.assertEqual(path.read_text(), original)

    def test_unavailable_experiment_stops_without_mutation_or_fixture(self):
        for reply in ({"value": False}, {"error": {"code": "setting_user_only"}},
                      {"value": "true"}, {"value": True, "error": "denied"}):
            with self.subTest(reply=reply):
                ctx = SimpleNamespace(token="test12345", rpc=Mock(return_value=reply), ext=Mock())
                base = SimpleNamespace(install_customize=Mock(), capture_marker=Mock())
                with patch.object(fixture, "_start_transcript") as start:
                    result = fixture.row_chat_widget_drawn(ctx, base)
                self.assertEqual(result["checks"], {})
                self.assertIn("user-only experiments.chatWidgets", result["unproven"])
                self.assertIn("drawn_capture", result["skipped_checks"])
                ctx.rpc.assert_called_once_with("settings.get", {"path": "experiments.chatWidgets"}, timeout=30)
                ctx.ext.assert_not_called()
                start.assert_not_called()
                base.install_customize.assert_not_called()
                base.capture_marker.assert_not_called()

    def test_effective_true_setting_is_read_without_mutation(self):
        ctx = SimpleNamespace(rpc=Mock(return_value={"value": True}), ext=Mock())
        self.assertTrue(fixture._read_running_copy(ctx)["ok"])
        ctx.rpc.assert_called_once_with("settings.get", {"path": "experiments.chatWidgets"}, timeout=30)
        ctx.ext.assert_not_called()

    def event(self, kind, status, title="mcp__rowsprobe__get_thing", tool="widget-proof-tool"):
        return json.dumps({"dir": "in", "msg": {"method": "session/update", "params": {
            "update": {"sessionUpdate": kind, "status": status, "title": title, "toolCallId": tool}}}})

    def test_only_the_expected_completed_tool_passes(self):
        start = self.event("tool_call", "in_progress")
        done = self.event("tool_call_update", "completed")
        self.assertTrue(fixture._completed_tool_events(start + "\n" + done))
        for text in ("", start, done, start + "\n" + self.event("tool_call_update", "failed"),
                     self.event("tool_call", "completed", title="other"),
                     self.event("tool_call", "completed", tool="other"),
                     start + "\n" + done + "\nnot json"):
            with self.subTest(text=text):
                self.assertFalse(fixture._completed_tool_events(text))

    def test_final_status_overrules_earlier_completion(self):
        events = [self.event("tool_call", "completed"), self.event("tool_call_update", "failed")]
        self.assertFalse(fixture._completed_tool_events("\n".join(events)))

    def test_capture_refusal_cannot_pass_or_use_another_capture_path(self):
        base = SimpleNamespace(install_customize=Mock(return_value={"installed": True}),
                               capture_marker=Mock(return_value={"drawn": False, "error": "computer_use_off"}))
        ctx = SimpleNamespace(token="test12345")
        with patch.object(fixture, "_read_running_copy", return_value={"ok": True}), \
                patch.object(fixture, "_start_transcript", return_value={"ok": True}), \
                patch.object(fixture, "_chat_views", return_value=[{"status": "ready"}]):
            result = fixture.row_chat_widget_drawn(ctx, base)
        self.assertFalse(result["checks"]["drawn_capture"])
        base.capture_marker.assert_called_once_with(ctx, "chat-widget", "CHATWIDGETDRAWNest12345")


if __name__ == "__main__":
    unittest.main()
