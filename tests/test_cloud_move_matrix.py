#!/usr/bin/env python3
"""Verify how the signed Cloud move matrix scopes its bundled CLI."""

import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from runpy import run_path
from unittest.mock import Mock, call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/measure/cloud-move-matrix.py"


class CloudMoveMatrixTests(unittest.TestCase):
    def test_paused_rows_require_the_chat_machine_to_be_paused(self):
        matrix = run_path(str(SCRIPT))
        thread, machine = "th_chat", "machine_chat"
        for name in ("sc_paused_vm", "sc_paused_then_back"):
            with self.subTest(scenario=name):
                cli = Mock()
                cli.bridge.side_effect = [
                    (0, {"thread_id": thread, "machine_id": machine}, ""),
                    (0, {"machine_id": machine, "state": "pausing"}, "still pausing"),
                ]
                scenario = matrix["Scenario"](cli, "claude", name, Path("repo"), Path("out"), "other-machine")
                scenario.move = Mock(return_value={"ok": True, "thread": thread})
                matrix[name](scenario)
                self.assertEqual(cli.bridge.call_args_list, [
                    call(["cloud", "status", thread, "--json"], 60, "cloud-status"),
                    call(["cloud", "machines", "pause", machine, "--json"], 120, "cloud-pause"),
                ])
                scenario.move.assert_called_once_with("other-machine")
                cli.assert_not_called()
                self.assertEqual(scenario.row["fail_step"], "pause the machine")

    def test_paused_send_requires_the_new_turn_to_reply(self):
        matrix = run_path(str(SCRIPT))
        thread, machine = "th_chat", "machine_chat"
        reply = {"thread_id": thread, "machine_id": machine, "sent": True, "state": "ended", "timed_out": False,
                 "reply": matrix["PAUSED_REPLY"]}
        for change, expected in (({}, True), ({"state": "running"}, False), ({"reply": "ok"}, False),
                                 ({"machine_id": "different_machine"}, False)):
            with self.subTest(change=change):
                cli = Mock()
                cli.bridge.return_value = (0, {**reply, **change}, "receipt")
                scenario = matrix["Scenario"](cli, "claude", "paused-vm", Path("repo"), Path("out"), "cloud")
                scenario.send_on_paused_cloud_thread(thread, machine)
                self.assertEqual(scenario.row["steps"][0]["ok"], expected)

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


if __name__ == "__main__":
    unittest.main()
