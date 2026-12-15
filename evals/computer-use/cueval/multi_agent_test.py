# SPDX-License-Identifier: MIT
import json
import sys
import unittest
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval.multi_agent import chunks, interference, leased


class R:
    def __init__(self, is_error, body):
        self.is_error, self._t = is_error, json.dumps(body) if isinstance(body, dict) else body

    def text(self):
        return self._t


class MultiAgentTest(unittest.TestCase):
    def test_chunks_cover_the_text_in_order(self):
        self.assertEqual("".join(chunks("Ada Lovelace")), "Ada Lovelace")
        self.assertEqual(len(chunks("Ada Lovelace", 3)), 3)

    def test_interference_counts_pages_with_another_agents_text(self):
        owners = {"form_a": "Ada", "form_b": "Grace"}
        self.assertEqual(interference({"form_a": {"name": "Ada"}, "form_b": {"name": "Grace"}}, owners), 0)
        self.assertEqual(interference({"form_a": {"name": "AdGraace"}, "form_b": {"name": ""}}, owners), 1)
        self.assertEqual(interference({"form_a": {"name": "x"}}, {}), 1)

    def test_only_a_structured_window_leased_refusal_counts(self):
        body = {"code": "window_leased", "holder": {"agent": "Agent A"}, "expires_in_ms": 1}
        self.assertEqual(leased(R(True, body))["holder"]["agent"], "Agent A")
        self.assertIsNone(leased(R(False, body)))
        self.assertIsNone(leased(R(True, {"code": "app_denied"})))
        self.assertIsNone(leased(R(True, "not json")))


if __name__ == "__main__":
    unittest.main()
