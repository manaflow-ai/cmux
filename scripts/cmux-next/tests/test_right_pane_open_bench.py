#!/usr/bin/env python3
"""right-pane-open-bench keeps missing and close samples visible instead of reporting a partial run as valid."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent.parent


def load_bench(*args):
    spec = importlib.util.spec_from_file_location("right_pane_open_bench", HERE / "right-pane-open-bench.py")
    module = importlib.util.module_from_spec(spec)
    with mock.patch.object(sys, "argv", ["right-pane-open-bench.py", "--app", "/tmp/fake.app", *args]):
        spec.loader.exec_module(module)
    return module


class MissingSampleTests(unittest.TestCase):
    def test_zero_and_partial_surfaces_are_missing(self):
        bench = load_bench("--conditions", "light", "--surfaces", "terminal,browser")
        summaries = {
            "terminal": {"light": {"n": 0, "ok": 0, "missed": 0, "errors": []}},
            "browser": {"light": {"n": 3, "ok": 2, "missed": 1, "errors": ["the click opened no tab"]}},
        }
        missing = bench.missing_surface_samples(("terminal", "browser"), "light", summaries)
        self.assertEqual([(row["surface"], row["ok"], row["n"]) for row in missing],
                         [("terminal", 0, 0), ("browser", 2, 3)])
        self.assertEqual(bench.missing_surface_error(missing), "surface samples missing: terminal 0/0 valid, browser 2/3 valid")

    def test_complete_surface_is_not_missing(self):
        bench = load_bench("--conditions", "light", "--surfaces", "terminal")
        summaries = {"terminal": {"light": {"n": 2, "ok": 2, "missed": 0, "errors": []}}}
        self.assertEqual(bench.missing_surface_samples(("terminal",), "light", summaries), [])


class ClickProbeTests(unittest.TestCase):
    def test_probe_reads_the_chat_pane_and_keeps_the_target(self):
        bench = load_bench("--conditions", "light", "--surfaces", "terminal")

        class Run:
            def __init__(self):
                self.calls = []

            def rpc(self, method, params):
                self.calls.append((method, params))
                return {"action": params["action"], "elements": [{"text": "body"}]}

        class Chat:
            pane = "chat-pane"

        run = Run()
        target = {"selector": '[data-quick-action="terminal"]'}
        probe = bench.click_probe(run, Chat(), target)
        self.assertEqual([params for _, params in run.calls], [
            {"action": "readiness", "pane": "chat-pane"},
            {"action": "query", "selector": target["selector"], "pane": "chat-pane"},
        ])
        self.assertEqual(probe["pane"], "chat-pane")
        self.assertEqual(probe["target"], target)
        self.assertEqual(probe["query"]["elements"][0]["text"], "body")


if __name__ == "__main__":
    unittest.main()
