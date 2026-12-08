#!/usr/bin/env python3
"""The tab-content lane's pure parts and its page server (no app, no browser).

Run: python3 tests/test_tab_content_lane.py
"""

from __future__ import annotations

import importlib.util, json, os, struct, sys, time, unittest, urllib.request, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))

import tab_content_pages as pages  # noqa: E402
import tab_content_targets as targets  # noqa: E402

spec = importlib.util.spec_from_file_location("lane", os.path.join(ROOT, "scripts", "cmux-next", "large_session_lane_tab_content.py"))
lane = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lane)


class Summary(unittest.TestCase):
    def test_a_row_is_each_sides_spread_and_what_it_missed(self):
        pairs = [{"chromium": {"content": 100.0}, "chrome": {"content": 80.0}},
                 {"chromium": {"content": 300.0}, "chrome": {"content": 90.0}},
                 {"chromium": {}, "chrome": {"content": 85.0}}]
        row = lane.summarize(pairs, ("chromium", "webkit", "chrome"), "content")
        self.assertEqual(row["chromium"]["n"], 2)
        self.assertEqual(row["chromium"]["max"], 300.0)
        self.assertEqual(row["chrome"]["p50"], 85.0)
        self.assertIsNone(row["webkit"])
        self.assertEqual(row["missed"], {"chromium": 1})

    def test_ready_rows_pair_cmux_with_its_target_and_say_within_ten_percent(self):
        rows = {"browser_new:light": {"chromium": {"p50": 109.0}, "webkit": {"p50": 111.0}, "chrome": {"p50": 100.0}},
                "browser_new:media": {"chromium": {"p50": 50.0}, "chrome": None}}
        ready = lane.ready_rows(rows, {"chromium": "chrome", "webkit": "chrome"})
        self.assertEqual([(r["kind"], r["within_10pct"]) for r in ready],
                         [("browser_new:light:chromium", True), ("browser_new:light:webkit", False)])
        self.assertEqual(ready[1]["ratio"], 1.11)

    def test_a_round_without_a_number_never_becomes_a_pass_row(self):
        self.assertEqual(lane.ready_rows({"x": {"chromium": None, "chrome": {"p50": 1.0}}}, {"chromium": "chrome"}), [])


class ShellMarks(unittest.TestCase):
    def test_the_first_spawn_and_prompt_of_a_token(self):
        text = ("spawn 100.5 11 tokA Apple_Terminal\nspawn 101.0 12 tokB ghostty\nprompt 100.9 11 tokA Apple_Terminal\n"
                "prompt 102.0 11 tokA Apple_Terminal\ngarbage\nprompt x 12 tokB ghostty\n")
        self.assertEqual(targets.parse_marks(text, "tokA"), {"spawn": 100.5, "term": "Apple_Terminal", "prompt": 100.9})
        self.assertEqual(targets.parse_marks(text, "tokB"), {"spawn": 101.0, "term": "ghostty"})
        self.assertEqual(targets.parse_marks(text, "none"), {})

    def test_the_bench_shell_reads_the_accounts_own_startup_files(self):
        for text in (targets.ZSHENV, targets.ZSHRC):
            self.assertIn('source "$HOME/', text)
        self.assertIn("spawn $EPOCHREALTIME", targets.ZSHENV)
        self.assertIn("prompt $EPOCHREALTIME", targets.ZSHRC)


class Pages(unittest.TestCase):
    def test_a_png_is_a_valid_image_of_its_size(self):
        data = pages.png(64, 36, 3)
        self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
        width, height = struct.unpack(">II", data[16:24])
        self.assertEqual((width, height), (64, 36))
        size = struct.unpack(">I", data[33:37])[0]
        self.assertEqual(len(zlib.decompress(data[41:41 + size])), 36 * (1 + 64 * 3))

    def test_every_page_carries_the_marks_script_and_says_its_content_is_there(self):
        for kind, build in pages.BUILDERS.items():
            html = build("tok")
            self.assertIn("first-contentful-paint", html, kind)
            self.assertIn("bench-input", html, kind)
        self.assertIn("benchContent()", pages.heavy_script())
        self.assertGreater(len(pages.heavy_script()), 1_000_000)

    def test_the_server_keeps_marks_by_token_on_one_clock(self):
        server = pages.Pages(images=2)
        try:
            began = time.time()
            with urllib.request.urlopen(server.url("light", "tokA"), timeout=10) as reply:
                self.assertIn(b"bench light", reply.read())
            body = json.dumps({"n": "tokA", "mark": "fcp", "at": (began + 0.05) * 1000}).encode()
            urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{server.port}/mark", data=body), timeout=10).close()
            bad = json.dumps({"n": "tokA", "mark": "nonsense", "at": 1}).encode()
            urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{server.port}/mark", data=bad), timeout=10).close()
            for path in ("/heavy.js", "/media.json?n=tokA", "/img/1.png"):
                with urllib.request.urlopen(f"http://127.0.0.1:{server.port}{path}", timeout=10) as reply:
                    self.assertEqual(reply.status, 200)
            since = server.marks.since("tokA", began)
            self.assertEqual(sorted(since), ["fcp", "request"])
            self.assertAlmostEqual(since["fcp"], 50.0, delta=1.0)
            self.assertIsNone(server.marks.wait("tokA", "content", after=began, timeout=0.05))
            # A second load of the same token (a discarded tab's reload) is read from its own start.
            later = time.time()
            urllib.request.urlopen(server.url("light", "tokA"), timeout=10).close()
            self.assertEqual(list(server.marks.since("tokA", later)), ["request"])
        finally:
            server.close()


class Extension(unittest.TestCase):
    def test_the_chrome_extension_is_three_small_files_with_only_the_tabs_permission(self):
        manifest = json.loads(targets.EXTENSION["manifest.json"])
        self.assertEqual(manifest["permissions"], ["tabs"])
        for name in ("benchDiscard", "benchActivate", "benchClose"):
            self.assertIn(name, targets.EXTENSION["page.js"])


if __name__ == "__main__":
    unittest.main()
