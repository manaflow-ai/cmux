#!/usr/bin/env python3
"""remote-commands-timing.py reads `debug.device_hub state`'s key/value table (its devices are JSON), so a
failed view records the hub's devices and last error; run 46546421017 parsed the table as JSON and kept none."""
from __future__ import annotations

import ast
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SOURCE = (ROOT / "scripts/measure/remote-commands-timing.py").read_text()
# The script runs on import (it parses argv and opens the app), so only its two parsers are taken.
tree = ast.parse(SOURCE)
wanted = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name in ("as_json", "as_table")]
scope: dict = {"json": json, "re": re}
exec(compile(ast.Module(body=wanted, type_ignores=[]), "remote-commands-timing.py", "exec"), scope)
as_table = scope["as_table"]

# The viewer's answer in run 46546421017 (job 142298321524), device ids shortened.
STATE = """connection   connecting
devices      [{"id":"2c68a444","name":"Mac-1796085346189.local","online":false,"platform":"macos","shared":false,"this":true}]
last_error   device hub 404 not_found: device not found
signed_in    true
status       ready
"""


class HubState(unittest.TestCase):
    def test_the_table_gives_devices_and_status(self):
        hub = as_table(STATE)
        self.assertEqual(hub["status"], "ready")
        self.assertEqual(hub["connection"], "connecting")
        self.assertEqual(hub["last_error"], "device hub 404 not_found: device not found")
        self.assertIs(hub["signed_in"], True)
        self.assertEqual([d["name"] for d in hub["devices"]], ["Mac-1796085346189.local"])

    def test_a_json_answer_is_kept_as_is(self):
        self.assertEqual(as_table('{"status":"ready","devices":[]}'), {"status": "ready", "devices": []})

    def test_nothing_gives_nothing(self):
        self.assertEqual(as_table(""), {})


if __name__ == "__main__":
    unittest.main()
