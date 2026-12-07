#!/usr/bin/env python3
"""scripts/cmux-next/real-app-proof.py: the real-app before/after runner reads its scenarios, refuses a malformed one
before it launches an app (a GUI host's slot is not spent on a typo), and the shipped scenarios stay valid.

Lawrence, 2026-12-07: the #76597 capture script, made reusable for other real-app before/after proofs.
"""
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/real-app-proof.py"
SCENARIOS = ROOT / "scripts/cmux-next/real-app-proof"

_spec = importlib.util.spec_from_file_location("real_app_proof", SCRIPT)
proof = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(proof)


def minimal(**extra):
    scenario = {"steps": [{"action": "splitRight"}, {"shot": "one"}]}
    scenario.update(extra)
    return scenario


class ScenarioTests(unittest.TestCase):
    def test_shipped_scenarios_are_valid(self):
        names = sorted(path.stem for path in SCENARIOS.glob("*.json"))
        self.assertIn("table-cover", names)
        for name in names:
            with self.subTest(name=name):
                scenario = proof.load_scenario(name)
                self.assertTrue(any("shot" in step for step in scenario["steps"]))

    def test_table_cover_keeps_the_76597_proof(self):
        scenario = proof.load_scenario("table-cover")
        shots = [step["shot"] for step in scenario["steps"] if "shot" in step]
        self.assertEqual(shots, ["1-chat", "2-open", "3-escape"])
        self.assertEqual(scenario["chat"]["prompt"], "surfaces-tour")
        records = {step["record"] for step in scenario["steps"] if "record" in step}
        self.assertEqual(records, {"panel_title", "covers_attr", "escape_closed"})

    def test_minimal_scenario_without_chat(self):
        self.assertEqual(proof.validate(minimal())["steps"][1], {"shot": "one"})

    def assertRefused(self, scenario, words):
        with self.assertRaises(ValueError) as caught:
            proof.validate(scenario)
        self.assertIn(words, str(caught.exception))

    def test_refusals(self):
        self.assertRefused({"steps": []}, "steps is a non-empty list")
        self.assertRefused(minimal(colour="x"), "unknown keys")
        self.assertRefused(minimal(window="40,40,1180"), "window is X,Y,WIDTH,HEIGHT")
        self.assertRefused(minimal(chat={"prompt": "surfaces-tour"}), "chat needs a prompt and the selector")
        self.assertRefused({"steps": [{"action": "splitRight"}]}, "no shot step")
        self.assertRefused({"steps": [{"shot": "a", "key": "escape"}]}, "one of action, page, key, shot, record")
        self.assertRefused({"steps": [{"shot": "a"}, {"shot": "a"}]}, "shot 'a' twice")
        self.assertRefused({"steps": [{"shot": "../a"}]}, "a shot name is letters")
        self.assertRefused({"steps": [{"page": "drag", "selector": "x"}, {"shot": "a"}], "page": "cmux.agent"},
                           "page verb is one of")
        self.assertRefused({"steps": [{"page": "click"}, {"shot": "a"}], "page": "cmux.agent"}, "needs a selector")
        self.assertRefused({"steps": [{"record": "k", "count": "x", "text": "y"}, {"shot": "a"}], "page": "p"},
                           "record takes count or text")
        self.assertRefused({"steps": [{"record": "k", "text": "y", "until": 0}, {"shot": "a"}], "page": "p"},
                           "until waits on a count")
        self.assertRefused({"steps": [{"page": "click", "selector": "x"}, {"shot": "a"}]}, "need a chat")

    def test_apps(self):
        self.assertEqual(proof.parse_apps(["before=/a.app", "after=/b.app"]),
                         [("before", "/a.app"), ("after", "/b.app")])
        for bad, words in ((["/a.app"], "LABEL=PATH"), (["a/b=/x.app"], "letters"),
                           (["x=/a.app", "x=/b.app"], "repeat")):
            with self.subTest(bad=bad), self.assertRaises(ValueError) as caught:
                proof.parse_apps(bad)
            self.assertIn(words, str(caught.exception))

    def test_main_check_launches_nothing(self):
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(proof.main(["--scenario", "table-cover", "--check"]), 0)
        self.assertNotIn("bench_memory", sys.modules)
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "bad.json")
            with open(path, "w") as handle:
                json.dump({"steps": []}, handle)
            with redirect_stdout(io.StringIO()):
                self.assertEqual(proof.main(["--scenario", path, "--check"]), 2)
        with redirect_stdout(io.StringIO()):
            self.assertEqual(proof.main(["--scenario", "table-cover", "--themes", "sepia", "--check"]), 2)
            self.assertEqual(proof.main(["--scenario", "table-cover", "--app", "a=/x.app"]), 2)  # no --out


if __name__ == "__main__":
    unittest.main()
