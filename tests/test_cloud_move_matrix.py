#!/usr/bin/env python3
"""Verify how the signed Cloud move matrix scopes its bundled CLI."""

import io
import json
import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from runpy import run_path
from unittest.mock import Mock, call, patch
from urllib.error import HTTPError

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/measure/cloud-move-matrix.py"


class CloudMoveMatrixTests(unittest.TestCase):
    def test_paused_rows_require_the_chat_machine_to_pause_for_inactivity(self):
        matrix = run_path(str(SCRIPT))
        thread, machine = "th_chat", "machine_chat"
        for name in ("sc_paused_vm", "sc_paused_then_back"):
            with self.subTest(scenario=name):
                cli = Mock()
                cli.bridge.return_value = (0, {"thread_id": thread, "machine_id": machine}, "")
                cli.wait_for_idle_pause.return_value = ({"status": "paused"}, "machine paused for no recorded reason")
                scenario = matrix["Scenario"](cli, "claude", name, Path("repo"), Path("out"), "other-machine")
                scenario.move = Mock(return_value={"ok": True, "thread": thread})
                matrix[name](scenario)
                cli.bridge.assert_called_once_with(["cloud", "status", thread, "--json"], 60, "cloud-status")
                cli.wait_for_idle_pause.assert_called_once_with(machine)
                scenario.move.assert_called_once_with("other-machine")
                cli.assert_not_called()
                self.assertEqual(scenario.row["fail_step"], "observe the machine pause for inactivity")

    def test_idle_pause_reads_the_v2_machine_list_and_accepts_only_a_pause(self):
        """#80014: a move makes a Cloud v2 machine (m_...), read from the v2 machine list, never v1 cloud.machine.get."""
        matrix = run_path(str(SCRIPT))
        cli_type = matrix["Cli"]
        machine = "m_chat"
        row = {"machine_id": machine, "state": "ready", "keep": False, "pooled": False, "idle_pause_ms": None,
               "last_active_at": 1}
        for later, expected in (({"state": "paused"}, ""),
                                ({"keep": True}, "is kept"),
                                ({"pooled": True}, "pooled standby"),
                                ({"state": "failed"}, "reached failed"),
                                (None, "has no row")):
            with self.subTest(later=later):
                cli = cli_type.__new__(cli_type)
                cli.cloud_url, cli.env = "https://cloud.example.test/v1/cloud/v2", {}
                second = [] if later is None else [{**row, **later}]
                cli.bridge = Mock(side_effect=[(0, {"machines": [row]}, ""), (0, {"machines": second}, "")])
                with patch.object(matrix["time"], "sleep"):
                    observed, failure = cli.wait_for_idle_pause(machine)
                self.assertIn(expected, failure) if expected else self.assertEqual(failure, "")
                cli.bridge.assert_called_with(["cloud", "machines", "list", "--json"], 60)
                if later == {"state": "paused"}:
                    self.assertEqual(observed["pause_reason"], "idle")
                    self.assertEqual(observed["last_active_at"], [1])

    def test_idle_pause_timeout_records_the_touches_and_the_idle_sweep(self):
        matrix = run_path(str(SCRIPT))
        cli_type = matrix["Cli"]
        cli = cli_type.__new__(cli_type)
        cli.cloud_url, cli.env = "https://cloud.example.test/v1/cloud/v2", {}
        rows = iter([1, 2, 2, 3])
        cli.bridge = Mock(side_effect=lambda *a, **k: (0, {"machines": [{"machine_id": "m_chat", "state": "ready",
                                                                          "last_active_at": next(rows, 3)}]}, ""))
        clock = iter(range(0, 100_000, 10))
        sweep = {"defaultIdleMs": 60000, "machines": [{"id": "m_chat", "idleMs": 5, "lastWhy": "person"}]}
        read = Mock(return_value=io.BytesIO(json.dumps(sweep).encode()))
        with patch.object(matrix["time"], "monotonic", side_effect=lambda: next(clock)), \
                patch.object(matrix["time"], "sleep"), \
                patch.object(cli_type, "__call__", return_value=(0, {"access_token": "fixture"}, "")), \
                patch.object(matrix["urllib"].request, "urlopen", read):
            observed, failure = cli.wait_for_idle_pause("m_chat")
        self.assertIn("no inactivity pause within", failure)
        self.assertEqual(observed["last_active_at"], [1, 2, 3])
        self.assertEqual(observed["idle_sweep"]["machine"]["lastWhy"], "person")
        self.assertEqual(read.call_args.args[0].full_url, "https://cloud.example.test/v1/cloud/v2/v1/edge/idle")

    def test_paused_send_requires_the_new_turn_to_reply(self):
        matrix = run_path(str(SCRIPT))
        thread, machine = "th_chat", "machine_chat"
        reply = {"thread_id": thread, "machine_id": machine, "sent": True, "state": "ended", "timed_out": False,
                 "reply": matrix["PAUSED_REPLY"]}
        for change, expected in (({}, True), ({"state": "running"}, False), ({"reply": "ok"}, False),
                                 ({"machine_id": "different_machine"}, False), ({"thread_id": "th_other"}, False)):
            with self.subTest(change=change):
                cli = Mock()
                cli.bridge.return_value = (0, {**reply, **change}, "receipt")
                scenario = matrix["Scenario"](cli, "claude", "paused-vm", Path("repo"), Path("out"), "cloud")
                scenario.send_on_cloud_thread(
                    thread, matrix["PAUSED_PROMPT"], expect_reply=matrix["PAUSED_REPLY"], machine=machine
                )
                self.assertEqual(scenario.row["steps"][0]["ok"], expected)

    def test_send_here_takes_its_own_time_as_the_first_reply(self):
        matrix = run_path(str(SCRIPT))
        answer = {"placement": "here", "reply": "ok", "sent": True, "turn": {"seq": 89, "status": "completed"}}
        for change, expected in (({}, True), ({"reply": ""}, False), ({"reply": "no"}, False)):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as out:
                cli = Mock(return_value=(0, {**answer, **change}, ""))
                scenario = matrix["Scenario"](cli, "claude", "twice", Path("repo"), Path(out), "cloud")
                scenario.send("here", expect_reply="ok")
                step = scenario.row["steps"][0]
                self.assertEqual(step["ok"], expected)
                if expected:
                    self.assertIsInstance(step["first_output_ms"], int)

    def test_round_trip_sends_the_cloud_turn_to_the_thread_returned_by_move(self):
        matrix = run_path(str(SCRIPT))
        thread, machine = "th_moved_chat", "machine_cloud_v2"
        cli = Mock(return_value=(0, {"turn_ms": {"first_output": 1}, "reply": "ok"}, ""))
        cli.bridge.return_value = (0, {"thread_id": thread, "machine_id": machine, "sent": True,
                                       "state": "ended", "timed_out": False, "reply": "ok"}, "")
        scenario = matrix["Scenario"](cli, "claude", "clean", Path("repo"), Path("out"), "other-machine")
        scenario.move = Mock(side_effect=[{"ok": True, "machine": None, "thread": thread}, {"ok": True}])

        matrix["round_trip"](scenario)

        cli.bridge.assert_called_once_with(["cloud", "send", thread, matrix["PROMPT"], "--wait", "--timeout",
                                            str(matrix["SEND_S"]), "--json"], matrix["SEND_S"] + 60, "cloud-send")
        self.assertEqual(scenario.move.call_args_list, [call("other-machine"), call("here")])
        self.assertEqual([step["ok"] for step in scenario.row["steps"]], [True, True])

    def test_both_edit_does_not_edit_the_mac_if_the_cloud_turn_fails(self):
        matrix = run_path(str(SCRIPT))
        thread = "th_moved_chat"
        cli = Mock(return_value=(1, {}, "Cloud send failed"))
        cli.bridge.return_value = (0, {"thread_id": thread, "machine_id": "machine_cloud_v2", "sent": True,
                                       "state": "running", "timed_out": True, "reply": "ok"}, "")
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            readme = folder / "README.md"
            readme.write_text("original\n")
            scenario = matrix["Scenario"](cli, "claude", "both-edit", folder, folder, "other-machine")
            scenario.hang_evidence = Mock()
            scenario.move = Mock(return_value={"ok": True, "machine": None, "thread": thread, "text": ""})

            matrix["sc_both_edit"](scenario)

            self.assertEqual(readme.read_text(), "original\n")
            scenario.move.assert_called_once_with("other-machine")
            self.assertEqual(scenario.row["fail_step"], "the Cloud agent edits README.md")

    def test_both_edit_requires_conflict_then_checks_the_cloud_edit_and_mac_backup(self):
        matrix = run_path(str(SCRIPT))
        thread = "th_moved_chat"
        backup_ref = "refs/cmux/move/before/20261210210000000"
        for error_code, backed_up, fail_step in (
            ("other_error", False, "bring back refuses to overwrite the Mac edit"),
            ("conflict", False, "the returned backup holds the Mac edit"),
            ("conflict", True, None),
        ):
            with self.subTest(error_code=error_code, backed_up=backed_up), tempfile.TemporaryDirectory() as directory:
                folder = matrix["make_folder"](Path(directory), "both-edit", "clean")
                readme = folder / "README.md"
                original = readme.read_text()
                git = matrix["git"]
                observed = []

                def move_cli(words, timeout, tag=""):
                    observed.append(words)
                    if tag == "move-cloud":
                        return 0, {"moves": [{"answer": {"status": "moved", "threadId": thread}}]}, ""
                    if "--dry-run" in words:
                        # #80981: a move to Cloud whose answer names no machine asks where the chat sits
                        # (`move --to here --dry-run`), so teardown deletes that machine.
                        return 0, {"moves": [{"path": "bring_back", "machine_id": "m_moved_to"}]}, ""
                    self.assertEqual(readme.read_text(), original + "mac side\n")
                    if "--force" not in words:
                        return 1, {}, json.dumps({"code": error_code, "message": "refusal"})
                    self.assertEqual(error_code, "conflict")
                    if backed_up:
                        git(folder, "add", "README.md")
                        tree = git(folder, "write-tree")
                        backup = git(folder, "commit-tree", tree, "-p", "HEAD", "-m", "Mac edit")
                        git(folder, "update-ref", backup_ref, backup)
                    readme.write_text(original + "cloud side\n")
                    return 0, {"moves": [{"answer": {"status": "moved", "backupRef": backup_ref}}]}, ""

                cli = Mock(side_effect=move_cli)
                cli.bridge.return_value = (0, {"thread_id": thread, "machine_id": "m_machine", "sent": True,
                                               "state": "ended", "timed_out": False, "reply": "ok"}, "")
                scenario = matrix["Scenario"](cli, "claude", "both-edit", folder, folder, "unused-machine")
                matrix["sc_both_edit"](scenario)

                self.assertEqual(scenario.row.get("fail_step"), fail_step)
                self.assertEqual(sum("--force" in words for words in observed), int(error_code == "conflict"))
                self.assertEqual(sum("--dry-run" in words for words in observed), 1)
                self.assertIn("m_moved_to", matrix["MOVED_TO"])

    def test_cli_keeps_only_the_selected_copys_acpmux_home(self):
        cli_type = run_path(str(SCRIPT))["Cli"]
        bundle_id = "com.cmuxterm.app.nightly.side-t"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "copy.app"
            contents = app / "Contents"
            binary = contents / "Resources/bin/cmux"
            binary.parent.mkdir(parents=True)
            binary.touch()
            with (contents / "Info.plist").open("wb") as info:
                plistlib.dump(
                    {
                        "CFBundleIdentifier": bundle_id,
                        "LSEnvironment": {"ACPMUX_HOME": str(root / "stale-plist-acpmux")},
                    },
                    info,
                )

            copy_home = str(root / "copy-acpmux")
            socket = str(root / "control.sock")
            foreign = ("ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_CI_SIGNIN_FILE")
            for shell_bundle, expected_home in ((bundle_id, copy_home), ("other-copy", None), (None, None)):
                with self.subTest(shell_bundle=shell_bundle):
                    env = {key: "caller-value" for key in foreign}
                    env["ACPMUX_HOME"] = copy_home
                    if shell_bundle is not None:
                        env["CMUX_BUNDLE_ID"] = shell_bundle
                    with patch.dict(os.environ, env, clear=True):
                        cli = cli_type(app, socket, root)
                    self.assertEqual(cli.env.get("ACPMUX_HOME"), expected_home)
                    self.assertEqual(cli.env["CMUX_BUNDLE_ID"], bundle_id)
                    self.assertEqual(cli.env["CMUX_SOCKET_PATH"], socket)
                    for key in foreign:
                        self.assertNotIn(key, cli.env)

    def test_sign_in_receipt_keeps_only_known_cli_refusal_codes(self):
        cloud_sign_in = run_path(str(SCRIPT))["cloud_sign_in"]
        with tempfile.TemporaryDirectory() as directory:
            for code, expected in (("app.transport", "app.transport"), ("socket.unreachable", "socket.unreachable"),
                                   ("unknown", None)):
                with self.subTest(code=code):
                    stderr = json.dumps({"code": code, "message": "private diagnostic"})
                    cli = Mock(socket="", return_value=(3, {}, stderr))
                    receipt = cloud_sign_in(cli, Path(directory), None)
                    self.assertEqual(receipt["refusal"], expected)
                    self.assertFalse(receipt["minted"])
                    self.assertNotIn("private diagnostic", json.dumps(receipt))


if __name__ == "__main__":
    unittest.main()
