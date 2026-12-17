#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Display-free coexistence checks for evals/computer-use/cueval/tasks.py,
evals/computer-use/cueval/fake_server.py and evals/computer-use/fixtures/fixture_app.py.
The native fixture tests remain separate.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "evals/computer-use"))

from cueval.fake_server import Server  # noqa: E402
from cueval.tasks import TaskEnv, Transcript  # noqa: E402


class CoexistenceVerdictTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.env = TaskEnv({"id": "coexistence"}, tmp.name, trial=0, seed=0)
        self.state = Path(tmp.name) / "person.json"
        self.env.states["person"] = str(self.state)
        self.env.pointer = {"readable": True, "max_drift": 0, "samples": 2}
        self.clean = {"keys_received": [], "pointer_events_received": 0,
                      "focus_lost": 0, "has_focus": True, "typing_intact": True,
                      "typing_corrupted": False, "typed": "fixture notes"}
        self.state.write_text(json.dumps(self.clean))

    def verdict(self):
        return self.env._background(Transcript())

    def test_clean_native_evidence_passes(self):
        self.assertTrue(self.verdict()["ok"])

    def test_missing_or_moved_native_pointer_fails(self):
        for evidence in ({}, {"readable": True, "max_drift": 0, "samples": 1},
                         {"readable": False, "max_drift": None},
                         {"readable": True, "max_drift": 1, "samples": 2}):
            with self.subTest(evidence=evidence):
                self.env.pointer = evidence
                self.assertFalse(self.verdict()["ok"])

    def test_every_missing_person_field_fails(self):
        for field in ("keys_received", "pointer_events_received", "focus_lost",
                      "has_focus", "typing_intact", "typing_corrupted"):
            with self.subTest(field=field):
                state = dict(self.clean)
                del state[field]
                self.state.write_text(json.dumps(state))
                self.assertFalse(self.verdict()["ok"])

    def test_snapshot_acknowledgment_required(self):
        self.env.task["person_present"] = True
        self.assertFalse(self.verdict()["ok"])
        self.state.write_text(json.dumps({**self.clean, "snapshot_token": "old"}))
        self.env.finish_person_snapshot(timeout=0)
        self.assertFalse(self.env.person_snapshot_confirmed)
        self.assertFalse(self.verdict()["ok"])
        with patch.object(self.env, "read_state", side_effect=lambda _: {
            **self.clean, "snapshot_token": Path(self.env.states["person"] + ".snapshot").read_text()
        }):
            self.env.finish_person_snapshot(timeout=0.5)
            self.assertTrue(self.env.person_snapshot_confirmed)
            self.assertTrue(self.verdict()["ok"])
        self.state.write_text(json.dumps({**self.clean, "snapshot_token": self.env.person_snapshot_token}))
        self.env.person_snapshot_confirmed = False
        self.assertFalse(self.verdict()["ok"])

    def test_repaired_text_still_fails(self):
        self.state.write_text(json.dumps({**self.clean, "typing_corrupted": True}))
        self.assertFalse(self.verdict()["ok"])

    def test_fake_faults_change_verdict_independently(self):
        desktop = {"windows": [
            {"kind": "form", "title": "Form", "state": str(self.state.with_name("form.json"))},
            {"kind": "person", "title": "Person", "state": str(self.state)},
        ]}
        self.env.fake = True
        self.env.pointer = {}
        for fault, counter in [("", None), ("leak_keys", "keys_leaked"),
                               ("leak_click", "pointer_events_leaked"),
                               ("leak_scroll", "pointer_events_leaked"),
                               ("corrupt_notes", "typing_ok")]:
            with self.subTest(fault=fault), patch.dict(os.environ, {
                "CUEVAL_FAKE_DESKTOP": json.dumps(desktop),
                "CUEVAL_FAKE_DENIED": "[]",
                "CUEVAL_FAKE_FAULTS": fault,
            }):
                server = Server()
                for name, args in [
                    ("click", {"x": 110, "y": 20}),
                    ("type_text", {"text": "sample"}),
                    ("scroll", {"dy": 3}),
                ]:
                    reply = server.call(name, {"window_id": "1", **args})
                    self.assertFalse(reply.get("isError", False))
                bg = self.verdict()
                self.assertEqual(bg["ok"], fault == "")
                if counter == "typing_ok":
                    self.assertFalse(bg[counter])
                    self.assertEqual(bg["keys_leaked"], 0)
                elif counter:
                    self.assertGreater(bg[counter], 0)


if __name__ == "__main__":
    unittest.main()
