#!/usr/bin/env python3
"""scripts/cmux-next/real-app-proof.py: the real-app before/after runner reads its scenarios, refuses a malformed one
before it launches an app (a GUI host's slot is not spent on a typo), and the shipped scenarios stay valid.

Lawrence, 2026-12-07: the #76597 capture script, made reusable for other real-app before/after proofs.
"""
import importlib.util
import subprocess
import json
import os
import sys
import tempfile
import unittest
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
        self.assertRefused({"steps": [{"action": "splitRight", "focus": False}, {"shot": "a"}]}, "runner's own")
        self.assertRefused({"steps": [{"page": ["click"], "selector": "x"}, {"shot": "a"}], "page": "p"},
                           "page verb is one of")
        self.assertRefused({"steps": [{"page": "wait", "selector": "x", "timeout_ms": 120000}, {"shot": "a"}],
                            "page": "p"}, "timeout_ms is 1 to 90000")
        for key in ("ok", "steps", "run", "error"):
            self.assertRefused({"steps": [{"record": key, "count": "x"}, {"shot": "a"}], "page": "p"}, "is taken")
        self.assertRefused({"steps": [{"record": "k", "count": "x"}, {"record": "k", "text": "y"}, {"shot": "a"}],
                            "page": "p"}, "is taken")
        self.assertRefused({"steps": [{"record": "k", "count": "x", "until": "0"}, {"shot": "a"}], "page": "p"},
                           "until is a count")
        self.assertRefused({"steps": [{"record": "k", "count": "x", "until": 0, "timeout": 0}, {"shot": "a"}],
                            "page": "p"}, "timeout is seconds")

    def test_apps(self):
        self.assertEqual(proof.parse_apps(["before=/a.app", "after=/b.app"]),
                         [("before", "/a.app"), ("after", "/b.app")])
        for bad, words in ((["/a.app"], "LABEL=PATH"), (["a/b=/x.app"], "letters"),
                           (["x=/a.app", "x=/b.app"], "repeat")):
            with self.subTest(bad=bad), self.assertRaises(ValueError) as caught:
                proof.parse_apps(bad)
            self.assertIn(words, str(caught.exception))

    def test_main_check_launches_nothing(self):
        # A fresh interpreter: --check validates and imports nothing of the app harness.
        code = ("import importlib.util, sys; spec = importlib.util.spec_from_file_location('p', sys.argv[1]); "
                "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); "
                "rc = m.main(sys.argv[2:]); print('BM', 'bench_memory' in sys.modules); sys.exit(rc)")
        env = {key: value for key, value in os.environ.items() if key != "NX_ARTIFACTS"}

        def run(*args):
            return subprocess.run([sys.executable, "-I", "-c", code, str(SCRIPT), *args], capture_output=True,
                                  text=True, env=env, timeout=60)

        done = run("--scenario", "table-cover", "--check")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("BM False", done.stdout)
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "bad.json")
            with open(path, "w") as handle:
                json.dump({"steps": []}, handle)
            self.assertEqual(run("--scenario", path, "--check").returncode, 2)
        self.assertEqual(run("--scenario", "table-cover", "--themes", "sepia", "--check").returncode, 2)
        self.assertEqual(run("--scenario", "table-cover", "--app", "a=/x.app").returncode, 2)  # no --out
        self.assertEqual(run("--scenario", "table-cover", "--check", "--app", "a/b=/x.app").returncode, 2)


class FakeApp:
    """The socket answers a run reads, scripted per method: no app."""

    def __init__(self, answers):
        self.answers = answers
        self.calls = []

    def action(self, action, **args):
        self.calls.append(("action", action))
        return self.answers.get(("action", action), {"action": action})

    def call(self, method, params=None, timeout=120, label=None):
        self.calls.append((method, (params or {}).get("action"), timeout))
        if method == "debug.window_snapshot":
            with open(params["path"], "wb") as handle:
                handle.write(b"still")
            return {"path": params["path"]}
        answer = self.answers.get((method, (params or {}).get("action")), {})
        return answer(params) if callable(answer) else answer


class RunTests(unittest.TestCase):
    """What makes a run ok: every shot written and still, and no step that answered an error."""

    def run_steps(self, steps, answers):
        scenario = proof.validate({"page": "cmux.agent", "steps": steps})
        with tempfile.TemporaryDirectory() as out:
            run = proof.Run(None, scenario, out, "after", "/x.app", "dark")
            os.makedirs(run.scratch)
            run.app, run.instance = FakeApp(answers), 1
            run.steps()
            return run

    def test_failure(self):
        self.assertIsNone(proof.failure({"clicked": True}))
        self.assertIsNone(proof.failure(3))
        self.assertEqual(proof.failure({"error": "no element matches x"}), "no element matches x")
        self.assertEqual(proof.failure({"matched": False, "error": ""}), "wait did not match")

    def test_shot_is_written_and_settled(self):
        run = self.run_steps([{"shot": "one"}], {})
        answer = run.row["steps"][0]["answer"]
        self.assertTrue(answer["ok"] and answer["settled"])
        self.assertIs(run.row["ok"], True)

    def test_failed_query_never_records_none_left(self):
        # The page is gone: the count fails, so "the panel closed" (until 0) is not recorded as true.
        run = self.run_steps([{"record": "closed", "count": ".panel", "until": 0, "timeout": 0.3}, {"shot": "one"}],
                             {("debug.page", "query"): {"error": "no live page cmux.agent"}})
        self.assertIsNone(run.row["closed"])
        self.assertIn("no live page", proof.failure(run.row["steps"][0]["answer"]))
        self.assertIs(run.row["ok"], False)
        self.assertIn("step 1: query .panel", run.row["failed"][0])

    def test_records_are_observations(self):
        # A before app whose panel stays open: recorded false, not an error.
        run = self.run_steps([{"record": "closed", "count": ".panel", "until": 0, "timeout": 0.3},
                              {"record": "title", "text": ".title"}, {"shot": "one"}],
                             {("debug.page", "query"): {"elements": [{"text": " Markdown "}]}})
        self.assertIs(run.row["closed"], False)
        self.assertEqual(run.row["title"], "Markdown")
        self.assertIsNone(proof.failure(run.row["steps"][0]["answer"]))
        self.assertIs(run.row["ok"], True)

    def test_failed_click_fails_the_run_and_the_shots_still_come(self):
        run = self.run_steps([{"page": "click", "selector": ".open"}, {"shot": "one"}],
                             {("debug.page", "click"): {"error": "no element matches .open"}})
        self.assertIs(run.row["ok"], False)
        self.assertEqual(run.row["failed"], ["step 1: no element matches .open"])
        self.assertTrue(run.row["steps"][1]["answer"]["ok"])

    def test_long_wait_gets_a_longer_socket_timeout(self):
        run = self.run_steps([{"page": "wait", "selector": ".x", "timeout_ms": 60000}, {"shot": "one"}],
                             {("debug.page", "wait"): {"matched": False, "error": "timeout"}})
        self.assertEqual(proof.failure(run.row["steps"][0]["answer"]), "timeout")
        self.assertIn(("debug.page", "wait", 65.0), run.app.calls)
        self.assertIs(run.row["ok"], False)


if __name__ == "__main__":
    unittest.main()
