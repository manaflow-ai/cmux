#!/usr/bin/env python3
"""The iPhone Use judge's scoring and aggregation (scripts/iphone-use/judge_core.py), with no device."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CORE = os.path.join(ROOT, "scripts", "iphone-use", "judge_core.py")
JUDGE = os.path.join(ROOT, "scripts", "iphone-use", "judge")
sys.path.insert(0, os.path.dirname(CORE))
import judge_core as core  # noqa: E402


def load_judge():
    loader = importlib.machinery.SourceFileLoader("iphone_use_judge", JUDGE)
    spec = importlib.util.spec_from_loader("iphone_use_judge", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def node(kind, label="", frame=(0, 0, 10, 10), children=(), **extra):
    return dict({"type": kind, "label": label, "frame": list(frame), "children": list(children)}, **extra)


def step(sid, ok=True, action=100.0, settle=200.0, shot=150.0, tree_nodes=None, labelled=None, **extra):
    s = {"id": sid, "ok": ok, "action_ms": action, "settle_ms": settle, "screenshot_ms": shot}
    if tree_nodes is not None:
        s.update(tree_nodes=tree_nodes, labelled_fraction=labelled, tree_ms=50.0)
    s.update(extra)
    return s


class TreeQuality(unittest.TestCase):
    def test_counts_labelled_value_and_identifier(self):
        root = node("Application", "Settings", children=[
            node("Button", "General"), node("Other"), node("Cell", value="On"), node("Image", identifier="icon")])
        self.assertEqual(core.tree_quality(root), {"nodes": 5, "labelled": 4, "labelled_fraction": 0.8})

    def test_empty_tree(self):
        self.assertEqual(core.tree_quality(None)["nodes"], 0)
        self.assertEqual(core.tree_quality({"type": "Application"})["labelled_fraction"], 0.0)


class Finding(unittest.TestCase):
    def test_prefers_the_tappable_row_over_the_table(self):
        root = node("Application", children=[
            node("StaticText", "General", (34, 456, 97, 28)),
            node("Button", "General", (20, 444, 360, 52)),
            node("Button", "General", (0, 0, 0, 0)),  # off screen: skipped
        ])
        self.assertEqual(core.find_in_tree(root, "general")["frame"], [20, 444, 360, 52])

    def test_contains_reads_values_and_combined_labels(self):
        root = node("Application", children=[node("Button", "Model Name, iPhone Duo"), node("TextView", value="abc")])
        self.assertIsNone(core.find_in_tree(root, "Model Name"))
        self.assertIsNotNone(core.find_in_tree(root, "Model Name", contains=True))
        self.assertIsNotNone(core.find_in_tree(root, "abc", contains=True))

    def test_ocr_exact_then_contains(self):
        items = [{"text": "This domain is for use in documentation"}, {"text": "General"}]
        self.assertEqual(core.find_in_ocr(items, "general")["text"], "General")
        self.assertIsNotNone(core.find_in_ocr(items, "for use in documentation"))
        self.assertIsNone(core.find_in_ocr(items, "Example Domain"))

    def test_secure_prompt_phrases_not_settings_rows(self):
        self.assertTrue(core.secure_prompt_visible(['Enter iPhone Passcode for "XCTest"', "Enable UI Automation"]))
        self.assertFalse(core.secure_prompt_visible(["Face ID & Passcode", "Passwords", "General"]))


class Stats(unittest.TestCase):
    def test_median_and_percentile(self):
        self.assertEqual(core.median([3, 1, 2]), 2.0)
        self.assertEqual(core.median([1, 2, 3, 4]), 2.5)
        self.assertEqual(core.median([None]), None)
        self.assertEqual(core.percentile(range(1, 11), 90), 9.0)
        self.assertEqual(core.percentile([5], 90), 5.0)
        self.assertIsNone(core.percentile([], 50))


class Scoring(unittest.TestCase):
    def run_of(self, steps, driver="xctest", setup=None, status=core.RAN):
        return {"driver": driver, "phone": "P", "status": status, "steps": steps, "setup": setup or []}

    def test_summary_ignores_skipped_and_failed_timings(self):
        s = core.summarize(self.run_of([
            step("a", action=100, settle=100, tree_nodes=10, labelled=0.5),
            step("b", action=300, settle=300, tree_nodes=30, labelled=1.0),
            step("c", ok=False, action=9000, settle=9000),
            {"id": "d", "ok": None, "skipped": "app missing"},
        ]))
        self.assertEqual((s["steps"], s["passed"], s["skipped"]), (3, 2, 1))
        self.assertEqual(s["success_rate"], 0.667)
        self.assertEqual(s["step_ms_median"], 400.0)  # (200 + 600) / 2: the failed step's 18 s is not timing
        self.assertEqual(s["tree_nodes_median"], 20.0)
        self.assertEqual(s["labelled_fraction_median"], 0.75)

    def test_score_formula(self):
        s = core.summarize(self.run_of([step("a", action=1000, settle=1500, tree_nodes=10, labelled=0.5)],
                                       setup=[{"step": "x", "human": True}]))
        # success 50*1 + speed 20*(1 - 2500/5000) + seeing 15*0.5 + setup 15/(1+1)
        self.assertEqual(s["score"], 50 + 10 + 7.5 + 7.5)

    def test_not_run_scores_zero(self):
        s = core.summarize(self.run_of([], status=core.NEEDS_SETUP))
        self.assertEqual(s["score"], 0.0)

    def test_failures_outweigh_speed(self):
        slow_full = core.summarize(self.run_of([step(str(i), action=2000, settle=2000) for i in range(10)]))
        fast_half = core.summarize(self.run_of([step(str(i), ok=i < 5, action=50, settle=50) for i in range(10)]))
        self.assertGreater(slow_full["score"], fast_half["score"])


class Ordering(unittest.TestCase):
    def summary(self, driver, status=core.RAN, score=0.0, phone="P"):
        return {"driver": driver, "status": status, "score": score, "phone": phone}

    def test_ran_beats_setup_beats_not_runnable_and_sim_is_left_out(self):
        order = core.recommend_order([
            self.summary("sim", score=99),
            self.summary("mirroring", core.NEEDS_SETUP),
            self.summary("bluetooth", score=40, phone="A"),
            self.summary("bluetooth", core.NEEDS_SETUP, phone="B"),
            self.summary("xctest", score=80, phone="A"),
            self.summary("xctest", core.NEEDS_SETUP, phone="B"),
            self.summary("other", core.NOT_RUNNABLE),
        ])
        self.assertEqual(order, ["xctest", "bluetooth", "mirroring", "other"])

    def test_build_report_keeps_the_latest_run_per_driver_and_phone(self):
        old = {"driver": "xctest", "phone": "P", "started_at": "2026-12-10T01", "status": core.RAN,
               "steps": [step("a", ok=False)]}
        new = dict(old, started_at="2026-12-10T02", steps=[step("a")])
        report = core.build_report([new, old])
        self.assertEqual(len(report["runs"]), 1)
        self.assertEqual(report["summaries"][0]["passed"], 1)
        self.assertEqual(report["recommended_order"], ["xctest"])


class Tables(unittest.TestCase):
    def test_markdown_and_html_render_every_run(self):
        runs = [
            {"driver": "sim", "phone": "S", "phone_name": "simulator", "status": core.RAN,
             "steps": [step("settings.open", tree_nodes=16, labelled=0.9, screenshot="screens/a.png"),
                       {"id": "notes.open", "ok": None, "skipped": "Notes is not installed"}]},
            {"driver": "mirroring", "phone": "P", "phone_name": "phone", "status": core.NEEDS_SETUP,
             "reason": "paired to another phone", "steps": [], "setup": [{"step": "pair", "human": True,
                                                                          "state": "needed"}]},
        ]
        report = core.build_report(runs)
        md = core.markdown_table(report["summaries"], report["runs"], report["recommended_order"])
        self.assertIn("| sim | simulator | ran | 1/1 (1 skipped) |", md)
        self.assertIn("mirroring on phone: needs-setup: paired to another phone", md)
        self.assertIn("| sim | simulator | notes.open | skipped |", md)
        page = core.html_report(report["summaries"], report["runs"], report["recommended_order"])
        self.assertIn("<img loading=lazy src='screens/a.png'>", page)
        self.assertIn("needs-setup", page)


class Judge(unittest.TestCase):
    def test_every_step_kind_is_handled_and_draft_clear_deletes_only_typed_text(self):
        judge = load_judge()
        kinds = {s["do"] for s in core.all_steps()}
        self.assertLessEqual(kinds, {"home", "launch", "scroll", "tap", "back", "new_note", "type", "clear",
                                     "open_url"})
        clear = [s for s in core.all_steps() if s["do"] == "clear"][0]
        self.assertEqual(clear["text"], core.NOTE_TEXT)
        sent = []

        class Fake(judge.Driver):
            def key(self, key, modifiers=None, repeat=1):
                sent.append((key, modifiers, repeat))

        Fake("P", None).do_clear(core.NOTE_TEXT)
        self.assertEqual(sent, [("delete", None, len(core.NOTE_TEXT))])

    def test_back_button_found_by_identifier_anywhere(self):
        judge = load_judge()
        root = node("Application", children=[node("Button", "General", (20, 444, 360, 52)),
                                             node("Button", "", (884, 129, 38, 38), identifier="BackButton")])
        self.assertEqual(judge.nav_back_button(root, 951)["identifier"], "BackButton")

    def test_dry_run_and_report_only_touch_no_device(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = subprocess.run([sys.executable, JUDGE, "--dry-run", "--driver", "all,sim", "--phone", "X",
                                  "--results", tmp], capture_output=True, text=True, check=True)
            plan = json.loads(out.stdout)
            self.assertEqual([p["driver"] for p in plan], ["xctest", "bluetooth", "mirroring", "sim"])
            self.assertEqual(len(plan[0]["steps"]), len(core.all_steps()))
            run = {"driver": "xctest", "phone": "P", "status": core.RAN, "steps": [step("a")]}
            with open(os.path.join(tmp, "run-xctest-P.json"), "w") as f:
                json.dump(run, f)
            subprocess.run([sys.executable, JUDGE, "--report-only", "--results", tmp], capture_output=True,
                           check=True)
            for name in ("results.json", "table.md", "table.html"):
                self.assertTrue(os.path.exists(os.path.join(tmp, name)), name)


if __name__ == "__main__":
    unittest.main()
