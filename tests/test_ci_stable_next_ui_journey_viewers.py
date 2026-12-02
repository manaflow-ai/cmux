#!/usr/bin/env python3
"""The stable UI journey's markdown and diff steps fail on a blank viewer (scripts/ci/stable_next_ui_journey.py).

Lawrence, 2026-12-02, on 1.0.0-nightly.4680110030101: a Markdown file tab and the diff viewer showed only
their address bar. The journey now opens a Markdown file and a diff on the real signed app and reads each
viewer page's DOM node count (renderers.profile); a page that only draws its frame stays under the bound.
This checks the step's verdict offline against fake socket replies: a blank page fails, a rendered one
passes, hidden or other pages never count, and the fixtures hold the content the bounds assume.
"""
from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stable_next_ui_journey", ROOT / "scripts" / "ci" / "stable_next_ui_journey.py")
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)


class FakeJourney(ui.Journey):
    """A journey whose socket answers from PAGES (renderers.list) and NODES (renderers.profile by browser)."""

    def __init__(self, pages, nodes, env=None):
        super().__init__(process=None, socket_path=Path("/nonexistent"), env=env or {}, app=Path("/nonexistent.app"),
                         out=None, report={})
        self.pages, self.nodes, self.calls = pages, nodes, []

    def call(self, method, params=None, timeout=30.0):
        self.calls.append((method, params))
        if method == "renderers.list":
            return {"pages": self.pages}
        if method == "renderers.profile":
            browser = (params or {}).get("browser")
            if browser not in self.nodes:
                return {"error": f"no live page {browser}"}
            return {"browser": browser, "metrics": {"Nodes": self.nodes[browser]}}
        return {"error": f"unexpected {method}"}


def page(browser, host, hidden=False):
    return {"browser": browser, "url": f"cmux-page://{host}/", "hidden": hidden, "renderer_clients": []}


class ViewerStepTests(unittest.TestCase):
    def setUp(self):
        self._timeout = ui.VIEWER_TIMEOUT
        ui.VIEWER_TIMEOUT = 0.2

    def tearDown(self):
        ui.VIEWER_TIMEOUT = self._timeout

    def verdict(self, journey, name="markdown", host="cmux.markdown", opened={"ran": True}, minimum=ui.MARKDOWN_MIN_NODES):
        journey.viewer_step(name, host, opened, minimum)
        return journey.steps[-1]

    def test_blank_markdown_page_fails(self):
        # 72 nodes: what the nightly's markdown page held for a short document, far over an empty <main>.
        step = self.verdict(FakeJourney([page(3, "cmux.markdown")], {3: 72}))
        self.assertFalse(step["ok"])
        self.assertEqual(step["detail"]["page"]["nodes"], 72)

    def test_rendered_markdown_page_passes(self):
        step = self.verdict(FakeJourney([page(3, "cmux.markdown")], {3: ui.MARKDOWN_MIN_NODES + 50}))
        self.assertTrue(step["ok"], step)

    def test_no_viewer_page_fails(self):
        step = self.verdict(FakeJourney([page(1, "cmux.agent")], {1: 5000}))
        self.assertFalse(step["ok"])
        self.assertIsNone(step["detail"]["page"])

    def test_hidden_page_never_counts(self):
        # An earlier markdown page, hidden behind the new one, must not stand in for a blank shown page.
        journey = FakeJourney([page(2, "cmux.markdown", hidden=True), page(5, "cmux.markdown")], {2: 9000, 5: 10})
        self.assertFalse(self.verdict(journey)["ok"])

    def test_newest_shown_page_is_read(self):
        journey = FakeJourney([page(4, "cmux.diff"), page(9, "cmux.diff")], {4: 9000, 9: 30})
        step = self.verdict(journey, "diff", "cmux.diff", minimum=ui.DIFF_MIN_NODES)
        self.assertFalse(step["ok"])
        self.assertEqual(step["detail"]["page"]["browser"], 9)

    def test_profiler_off_fails(self):
        journey = FakeJourney([page(3, "cmux.markdown")], {})
        step = self.verdict(journey)
        self.assertFalse(step["ok"])
        self.assertIn("no live page", step["detail"]["page"]["error"])

    def test_failed_open_fails_without_reading(self):
        journey = FakeJourney([page(3, "cmux.markdown")], {3: 9000})
        step = self.verdict(journey, opened={"error": "no such file"})
        self.assertFalse(step["ok"])
        self.assertNotIn("renderers.profile", [method for method, _ in journey.calls])
        self.assertIn("pages", step["detail"])  # the failure lists what was there instead

    def test_launch_turns_the_profiler_on_without_writing_defaults(self):
        self.assertEqual(ui.PROFILER_ARGS, ["-CMUXPageProfiler", "YES"])
        source = (ROOT / "scripts" / "ci" / "stable_next_ui_journey.py").read_text(encoding="utf-8")
        self.assertIn("smoke.LAUNCH_ARGS = PROFILER_ARGS", source)
        self.assertIn("*LAUNCH_ARGS", (ROOT / "scripts" / "ci" / "fresh_home_launch_smoke.py").read_text(encoding="utf-8"))


@unittest.skipIf(shutil.which("git") is None, "needs git")
class FixtureTests(unittest.TestCase):
    def test_fixtures_hold_the_content_the_bounds_assume(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "TMPDIR": tmp, "HOME": tmp}
            doc, repo = FakeJourney([], {}, env=env).viewer_fixtures()
            items = [line for line in doc.read_text(encoding="utf-8").splitlines() if line.startswith("- item ")]
            self.assertEqual(len(items), ui.MARKDOWN_ITEMS)
            self.assertGreaterEqual(ui.MARKDOWN_MIN_NODES, ui.MARKDOWN_ITEMS)
            diff = subprocess.run(["git", "-C", str(repo), "diff", "--numstat"], capture_output=True, text=True,
                                  timeout=30, check=True).stdout.split()
            self.assertEqual(diff[:3], [str(ui.DIFF_LINES), str(ui.DIFF_LINES), "a.txt"])


if __name__ == "__main__":
    sys.exit(unittest.main())
