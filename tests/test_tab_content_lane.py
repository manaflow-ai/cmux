#!/usr/bin/env python3
"""The tab-content lane's pure parts and its page server (no app, no browser).

Run: python3 tests/test_tab_content_lane.py
"""

from __future__ import annotations

import importlib.util, json, os, struct, sys, time, unittest, urllib.request, zlib
from unittest import mock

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


def staged(content=12.0, local=2.0, **more):
    """A `debug.action_stages` reply of a new tab whose page was ready `content` ms after the action."""
    stages = {"dispatched": 0.2, "handler": 2.0, "local": local, "commit": 6.0, "chrome": 14.0, "content": content, "live": 14.0}
    missing = [name for name, value in stages.items() if value is None]
    return dict({"id": "new_tab_page_new", "ok": not missing, "timed_out": bool(missing), "input_wait_ms": 1.0, "missing": missing,
                 "stages_ms": stages, "content_kind": "agent"}, **more)


class StagedOpen(unittest.TestCase):
    """The New Tab page's row: the page shown ready, by the app's stage timer."""

    def test_a_round_keeps_the_stages_of_a_tabs_content_and_how_the_page_was_opened(self):
        entry = lane.staged_entry(staged(), call_ms=40.0, opening="spare")
        self.assertEqual((entry["commit"], entry["chrome"], entry["content"], entry["live"]), (6.0, 14.0, 12.0, 14.0))
        self.assertEqual((entry["applied"], entry["opening"], entry["content_kind"], entry["call_ms"]), (True, "spare", "agent", 40.0))
        self.assertNotIn("timed_out", entry)
        self.assertNotIn("error", entry)

    def test_a_page_that_never_reported_ready_is_a_timeout_and_never_a_time(self):
        entry = lane.staged_entry(staged(content=None), call_ms=15020.0)
        self.assertTrue(entry["timed_out"])
        self.assertNotIn("content", entry)
        self.assertTrue(entry["applied"])  # the tab showed: it is closed after the round

    def test_a_run_that_did_not_run_says_so_in_the_apps_words(self):
        self.assertEqual(lane.staged_entry({"error": "no such window"}, 3.0)["error"], "no such window")
        refused = lane.staged_entry({"id": "new_tab_page_new", "ok": False, "refused": True, "refusal": "No pane"}, 3.0)
        self.assertEqual(refused["error"], "refused: No pane")
        self.assertNotIn("applied", refused)
        never = lane.staged_entry(staged(local=None, content=None), 15000.0)
        self.assertIn("the tab never showed (missing: local, content)", never["error"])
        self.assertFalse(never["applied"])

    def test_the_apps_record_says_how_the_page_was_opened(self):
        spare, idle, cold = {"spare": True, "idle": False, "ms": 3.0}, {"spare": False, "idle": True, "ms": 2.0}, {"spare": False, "idle": False, "ms": 9.0}
        self.assertEqual(lane.opening_kind([], [spare]), "spare")
        self.assertEqual(lane.opening_kind([spare], [spare, idle]), "idle")
        self.assertEqual(lane.opening_kind([spare] * 64, [spare] * 63 + [cold]), "cold")  # the record is full: it shifts
        self.assertIsNone(lane.opening_kind([spare], [spare]))
        self.assertIsNone(lane.opening_kind(None, None))

    def test_the_row_counts_timeouts_and_carries_an_error_when_no_round_reached_a_ready_page(self):
        good = [{"round": i, "cmux": lane.staged_entry(staged(content=10.0 + i), 30.0, "spare")} for i in range(3)]
        row = lane.staged_row(good + [{"round": 3, "cmux": lane.staged_entry(staged(content=None), 15000.0, "cold")}])
        self.assertEqual((row["rounds"], row["timed_out"], row["cmux"]["content"]["n"], row["cmux"]["content"]["p50"]), (4, 1, 3, 11.0))
        self.assertEqual(row["openings"], {"spare": 3, "cold": 1})
        self.assertEqual(row["content_kinds"], {"agent": 4})
        self.assertNotIn("error", row)
        none = lane.staged_row([{"round": i, "cmux": lane.staged_entry(staged(content=None), 15000.0)} for i in range(2)])
        self.assertEqual(none["timed_out"], 2)
        self.assertIn("did not report ready within 15000 ms in any of 2 rounds", none["error"])
        refused = lane.staged_row([{"round": 0, "cmux": lane.staged_entry({"error": "no such window"}, 1.0)}])
        self.assertEqual((refused["error"], refused["errors"], refused["timed_out"]), ("no such window", 1, 0))

    def driver(self, replies, openings):
        """A lane on an arm that answers `debug.action_stages` from `replies` and `debug.new_tab` from `openings`."""
        calls, acted = [], []

        class Arm:
            def call(self, method, params=None, timeout=120):
                calls.append((method, params))
                if method == "debug.action_stages":
                    return replies.pop(0)
                return {"openings": openings.pop(0)} if method == "debug.new_tab" else {}

            def act(self, action, target=None, focus=True, **args):
                acted.append((action, target))
                return {"ran": True}

            def say(self, text):
                pass

        driver = lane.Lane.__new__(lane.Lane)
        driver.arm, driver.pairs, driver.result = Arm(), {}, {}
        return driver, calls, acted

    def test_the_new_tab_page_is_timed_by_the_stage_timer_and_its_tab_closed_each_round(self):
        spare = {"spare": True, "idle": False}
        driver, calls, acted = self.driver([staged(), staged(content=20.0)], [[], [spare], [spare], [spare, spare]])
        with mock.patch.object(lane.time, "sleep", lambda _seconds: None):
            driver.staged_open("new_tab_page_new", "new.newTabPage.tab", 2)
        sent = [params for method, params in calls if method == "debug.action_stages"]
        self.assertEqual([(p["run"], p["expect"], p["focus"], p["timeout_ms"]) for p in sent], [("new.newTabPage.tab", "tab", False, 15000)] * 2)
        self.assertNotIn("debug.chat_open_trace", [method for method, _ in calls])
        self.assertEqual(acted, [("closeTab", None)] * 2)
        row = driver.rows()["new_tab_page_new"]
        self.assertEqual((row["rounds"], row["timed_out"], row["cmux"]["content"]["p50"], row["openings"]), (2, 0, 12.0, {"spare": 2}))

    def test_two_timeouts_end_the_row_and_a_tab_that_never_showed_is_not_closed(self):
        driver, calls, acted = self.driver([staged(content=None), staged(local=None, content=None), staged()], [[]] * 6)
        with mock.patch.object(lane.time, "sleep", lambda _seconds: None):
            driver.staged_open("new_tab_page_new", "new.newTabPage.tab", 5)
        self.assertEqual(len(driver.pairs["new_tab_page_new"]), 2)
        self.assertEqual(acted, [("closeTab", None)])  # only the round whose tab showed
        row = driver.rows()["new_tab_page_new"]
        self.assertEqual((row["timed_out"], row["errors"]), (1, 1))
        self.assertIn("the tab never showed", row["error"])

    def test_the_pass_row_reads_the_page_shown_ready_against_chromes_light_page(self):
        driver, _, _ = self.driver([], [])
        driver.pairs = {"new_tab_page_new": [{"round": 0, "cmux": lane.staged_entry(staged(content=40.0), 60.0)}],
                        "chat_new": [{"round": 0, "cmux": {"loading_left": 300.0, "call_ms": 400.0}}],
                        "browser_new:light": [{"round": 0, "chromium": {"content": 90.0}, "chrome": {"content": 100.0}}]}
        ready = {row["kind"]: row for row in driver.finish()["content_ready"]}
        self.assertEqual((ready["new_tab_page_new"]["cmux_ms"], ready["new_tab_page_new"]["within_10pct"]), (40.0, True))
        self.assertEqual((ready["chat_new"]["cmux_ms"], ready["chat_new"]["within_10pct"]), (300.0, False))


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
