#!/usr/bin/env python3
"""The `cmux/ui-proof` status (scripts/ci/ui_proof_verdict.py, pr_router.py ui_status, pr-router.yml's
ui-proof-status job, hot-verify.py look --record): a visual head lands only with a look at that head diffed against
NIGHTLY, and new visible UI only whole.

    python3 -I tests/test_ci_ui_proof_verdict.py
"""

from __future__ import annotations

import json
import contextlib
import io
import os
import struct
import re
import runpy
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
import zlib
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import gh_expressions  # noqa: E402

own_sleep = runpy.run_path(str(Path(__file__).resolve().parent / "own_clock.py"))["own_sleep"]  # patches one module's time.sleep, never the process-wide one

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import gh_expressions  # noqa: E402
import proof_record  # noqa: E402
import ui_proof_verdict as u  # noqa: E402

HEAD = "a" * 40


def png(w: int, h: int, pixel=lambda x, y: (10, 20, 30), alpha: bool = False, filt: int = 0) -> bytes:
    """A PNG (color type 2 or 6, 8-bit) whose rows use filter FILT (0 none, 1 sub, 2 up), as screencapture's do."""
    ch = 4 if alpha else 3
    rows, prev = b"", bytes(w * ch)
    for y in range(h):
        line = bytearray()
        for x in range(w):
            line += bytes(pixel(x, y)) + (b"\xff" if alpha else b"")
        enc = bytearray(line)
        if filt == 1:
            for i in range(len(line) - 1, ch - 1, -1):
                enc[i] = (line[i] - line[i - ch]) & 255
        elif filt == 2:
            for i in range(len(line)):
                enc[i] = (line[i] - prev[i]) & 255
        rows += bytes([filt]) + bytes(enc)
        prev = bytes(line)

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6 if alpha else 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def record(suite="gui-flows", verdict="pass", diffed=True, captures=4, head=HEAD, video=True) -> dict:
    return {"kind": proof_record.KIND, "version": 1, "suite": suite, "repo": "o/r", "pr": 7, "head_sha": head,
            "selection": {"flows": []}, "runs": [{"name": "look", "result": "pass" if verdict == "pass" else "fail"}],
            "captures": [{"name": f"after/{i}.png", "verdict": "changed" if diffed else "new"} for i in range(captures)],
            "visual": {"screens": captures, "baselined": captures if diffed else 0, "changed": captures if diffed else 0,
                       "video": video, "diffed": diffed},
            "verdict": verdict, "timing": {"push_to_proof_s": 240}, "tool": "t"}


class PathsTest(unittest.TestCase):
    def test_visual_paths(self) -> None:
        self.assertEqual(u.affects(["webviews/src/chat/Composer.tsx"]), "web")
        self.assertEqual(u.affects(["Packages/macOS/Sources/CmuxNext/Sidebar/Row.swift"]), "app")
        self.assertEqual(u.affects(["webviews/src/a.tsx", "Packages/Shared/X/Y.swift"]), "app")
        self.assertEqual(u.affects(["Assets.xcassets/Icon.imageset/Contents.json"]), "app")

    def test_tier_zero_is_not_visual(self) -> None:
        # Leo's tier 0: copy, docs, tests, logging-only scripts, CI; iOS is cmux/ios-fast's.
        for path in ("docs/a.md", "webviews/test/chat.test.ts", "webviews/src/chat/Composer.test.tsx",
                     "Packages/macOS/Tests/CmuxNextTests/RowTests.swift", "Packages/macOS/Sources/X/Localizable.xcstrings",
                     "scripts/ci/pr_router.py", ".github/workflows/pr-router.yml", "cmux-tui/crates/x/src/lib.rs",
                     "cmux-next-ios/App/Root.swift", "Packages/iOS/Kit/Sources/A.swift", "webviews/bench/a.bench.ts",
                     "release-notes/next/x.md", "Resources/Info.plist", "Packages/macOS/CmuxNext/app-ffi-pin.json",
                     "Native/OptChat/optchat-chief/src/session_dir.rs", "Native/DiffSidecar/src/main.rs"):
            with self.subTest(path=path):
                self.assertEqual(u.affects([path]), "")

    def test_optchat_and_cmux_tui_sources_do_not_queue_a_ui_proof(self) -> None:
        # cmux#80580 changed helper and CLI Rust only; Native/ is broad for bundled app assets, so keep its helper
        # source tree explicitly nonvisual instead of sending backend-only changes to the CI fleet Mac queue.
        paths = [
            "Native/OptChat/optchat-chief/src/session_dir.rs",
            "cmux-tui/crates/acpmux/src/agent_tools.rs",
            "cmux-tui/crates/cmux-tui/src/cli/agents.rs",
            "cmux-tui/crates/cmux-tui/src/cli/agents/chat.rs",
            "cmux-tui/crates/cmux-tui/src/cli/agents/chat_control.rs",
            "cmux-tui/crates/cmux-tui/src/cli/docs.rs",
            "cmux-tui/crates/cmux-tui/src/cli/mcp/agent_tools.rs",
        ]
        self.assertEqual(u.affects(paths), "")

    def test_new_ui_is_a_new_view_or_component(self) -> None:
        views = {"Packages/macOS/Sources/A/TouchBar.swift": "struct CmuxTouchBar: View { var body: some View {} }",
                 "Packages/macOS/Sources/A/Planner.swift": "struct SidebarAutomaticPlanner { func plan() {} }"}
        got = u.new_ui(["webviews/src/chat/SummaryCard.tsx", "webviews/src/chat/SummaryCard.css",
                        "webviews/src/chat/fold.ts", "webviews/test/x.test.tsx", *views], read=views.__getitem__)
        self.assertEqual(got, ["webviews/src/chat/SummaryCard.tsx", "webviews/src/chat/SummaryCard.css",
                               "Packages/macOS/Sources/A/TouchBar.swift"])
        # Unread Swift counts: a gate that cannot read routes more, never less.
        self.assertEqual(u.new_ui(["Native/OptChat/New.swift"]), ["Native/OptChat/New.swift"])


class VerdictTest(unittest.TestCase):
    def v(self, need="app", body="", records=None, ui=(), off=False):
        return u.verdict(need, body, records or {}, list(ui), 7, off=off)

    def test_fix_title_without_new_ui_needs_no_look(self) -> None:
        # Leo, 2026-11-28 (c-601949839a): "you dont need to be waiting for screenshots in these cases if logically it
        # shoul go as you expect". The fix still shows itself moving (Leo, 2026-12-14): a video in its body.
        clip = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        for title in ("fix(next): preserve New Tab composer through lazy screen loading", "fix: row gap",
                      "Fix sidebar caret jump"):
            self.assertEqual(u.verdict("app", clip, {}, [], 7, title=title), ("success", u.FIX_NO_LOOK), title)
        for title in ("Update cards: fix stale badge", "Gallery health fix: shard timeouts", "Sidebar: fixes caret"):
            self.assertEqual(u.verdict("app", clip, {}, [], 7, title=title), ("success", u.FIX_NO_LOOK), title)
        for title in ("Popup windows: no omnibar focus ring", "Prefix: add a fixture panel", "Suffix: fixture"):
            self.assertEqual(u.verdict("app", "", {}, [], 7, title=title)[0], "pending", title)
        self.assertEqual(u.verdict("app", "", {}, [], 7, title="Split New Tab: composer pre-rendered")[0], "pending")
        self.assertEqual(u.verdict("app", "", {}, ["webviews/src/New.tsx"], 7, title="fix: add panel")[0], "pending")
        failed = {"verdict": "fail", "suite": "gui-flows", "runs": [{"name": "tabs", "result": "fail"}]}
        self.assertEqual(u.verdict("app", "", {"gui-flows": failed}, [], 7, title="fix: row gap")[0], "failure")

    def test_nothing_visual_passes_at_once(self) -> None:
        self.assertEqual(self.v(need="")[0], "success")

    def test_off_switch(self) -> None:
        self.assertEqual(self.v(off=True), ("success", "UI proof is off (vars.CI_UI_PROOF=0)"))

    def test_visual_head_waits_for_a_look_and_names_the_preview(self) -> None:
        state, desc = self.v()
        self.assertEqual(state, "pending")
        self.assertIn("cmux app try 7", desc)
        self.assertLessEqual(len(desc), 140)

    def test_a_look_at_head_diffed_against_nightly_passes(self) -> None:
        state, desc = self.v(records={"gui-flows": record()})
        self.assertEqual(state, "success")
        self.assertIn("vs NIGHTLY", desc)

    def test_a_look_with_nothing_diffed_still_waits(self) -> None:
        self.assertEqual(self.v(records={"gui-flows": record(diffed=False)})[0], "pending")

    def test_a_failed_look_fails(self) -> None:
        self.assertEqual(self.v(records={"gui-flows": record(verdict="fail")})[0], "failure")

    def test_a_web_gallery_does_not_prove_swift(self) -> None:
        self.assertEqual(self.v(records={"web-flows": record(suite="web-flows")})[0], "pending")
        self.assertEqual(self.v(need="web", records={"web-flows": record(suite="web-flows")})[0], "success")

    def test_new_visible_ui_ships_whole(self) -> None:
        # A passing diffed look with 3+ gallery captures and a video proves completeness automatically (no manual
        # Visible-UI: complete line needed; Visible-UI: complete stays accepted for backwards compatibility).
        recs = {"mac-flows": record(suite="mac-flows")}
        self.assertEqual(self.v(records=recs, ui=["webviews/src/New.tsx"])[0], "success")
        self.assertEqual(self.v(body="x\nVisible-UI: complete\n", records=recs, ui=["a.tsx"])[0], "success")
        # Fewer than 3 captures still holds new visible UI pending unless Visible-UI: none is declared.
        thin = {"mac-flows": record(suite="mac-flows", captures=2)}
        state, desc = self.v(records=thin, ui=["webviews/src/New.tsx"])
        self.assertEqual(state, "pending")
        self.assertIn(f"{u.MIN_GALLERY}+ gallery captures", desc)
        self.assertEqual(self.v(body="Visible-UI: complete", records=thin, ui=["a.tsx"])[0], "pending")
        self.assertEqual(self.v(body="Visible-UI: none (a helper file)", records=thin, ui=["a.tsx"])[0], "success")
        # Without a video, even 3+ captures still fails NO_VIDEO.
        no_video = {"mac-flows": record(suite="mac-flows", captures=4, video=False)}
        state, desc = self.v(records=no_video, ui=["webviews/src/New.tsx"])
        self.assertEqual(state, "failure")
        self.assertTrue(desc.startswith(u.NO_VIDEO), desc)

    def test_declared_no_visual_change_passes_and_is_counted(self) -> None:
        state, desc = self.v(body="Visual: none (logging only)")
        self.assertEqual(state, "success")
        self.assertTrue(desc.startswith("Declared"))
        self.assertEqual(u.classify_merge({"state": "success", "description": desc})[0], "declared")

    def test_report_counts_every_bypass(self) -> None:
        self.assertEqual(u.classify_merge(None)[0], "bypass")
        self.assertEqual(u.classify_merge({"state": "pending", "description": "x"})[0], "bypass")
        self.assertEqual(u.classify_merge({"state": "success", "description": "UI proof is off (x)"})[0], "off")
        self.assertEqual(u.classify_merge({"state": "success", "description": "gui-flows at this head"})[0], "proved")

    def test_report_times_push_to_proof_to_the_posted_record(self) -> None:
        sha, other = "a" * 40, "b" * 40

        def comment(head, suite, took, pushed, posted):
            rec = record(suite=suite, head=head)
            rec["timing"] = {"pushed_at": pushed, "push_to_proof_s": took}
            return {"body": proof_record.render(rec), "created_at": posted}

        comments = [comment(sha, "ios-flows", 400, "2026-11-29T10:05:50Z", "2026-11-29T12:08:19Z"),
                    comment(sha, "web-flows", 165, "2026-11-29T13:03:40Z", "2026-11-29T13:06:25Z"),
                    comment(other, "ios-flows", 60, "2026-11-29T13:03:40Z", "2026-11-29T13:04:40Z"),
                    {"body": "no record", "created_at": "2026-11-29T13:04:40Z"}]
        got = u.push_to_proof(comments, sha)
        self.assertEqual([r["suite"] for r in got], ["ios-flows", "web-flows"])
        self.assertEqual(got[0]["s"], 7349.0)  # posted 2 h late: the wait counts, not the look's 400 s
        self.assertEqual(got[1]["s"], 165.0)
        summary = u.time_summary(got)
        self.assertEqual(summary["all"]["n"], 2)
        self.assertEqual(summary["all"]["within_5_min"], 1)
        self.assertEqual(summary["web-flows"]["p50_min"], 2.8)


class PixelDiffTest(unittest.TestCase):
    def test_same_and_changed(self) -> None:
        a = png(20, 10)
        self.assertEqual(u.diff_ratio(a, png(20, 10, filt=1)), 0.0)
        b = png(20, 10, lambda x, y: (200, 0, 0) if x < 5 else (10, 20, 30), filt=2)
        self.assertEqual(u.diff_ratio(a, b), 0.25)
        self.assertEqual(u.diff_ratio(a, png(20, 10, alpha=True)), 0.0)
        self.assertEqual(u.diff_ratio(a, png(10, 10)), 1.0)
        self.assertIsNone(u.diff_ratio(b"not a png", a))

    def test_within_tolerance_is_same(self) -> None:
        self.assertEqual(u.diff_ratio(png(4, 4), png(4, 4, lambda x, y: (13, 22, 33))), 0.0)


def write_changed_frames(out: Path) -> None:
    """Both themes show the change and each pair shows the theme switch."""
    for stage, light, dark in (("before", 220, 20), ("after", 255, 55)):
        (out / stage).mkdir()
        for mode, shade in (("light", light), ("dark", dark)):
            (out / stage / f"{mode}.png").write_bytes(png(8, 8, lambda x, y: (shade,) * 3))


class RecordTest(unittest.TestCase):
    def test_a_look_dir_becomes_a_valid_record_the_gate_reads(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            write_changed_frames(out)
            (out / "steps").mkdir()
            (out / "steps" / "settings.png").write_bytes(png(8, 8))
            (out / "video.mp4").write_bytes(b"v")
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"layers": ["web", "rust"], "base": "b" * 40}, "app": {"commit": "c" * 40},
                "steps": [{"name": "settings", "ok": True}], "errors": [], "phases": {"total": 41.0}}))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD, pushed_at=1000.0, now=1240.0)
            self.assertEqual(proof_record.problems(rec), [])
            self.assertEqual(rec["suite"], "gui-flows")
            self.assertEqual(rec["visual"], {"screens": 3, "baselined": 2, "changed": 2, "video": True, "diffed": True})
            self.assertEqual(rec["timing"]["push_to_proof_s"], 240.0)
            self.assertEqual(rec["verdict"], "pass")
            comment = {"author_association": "MEMBER", "body": proof_record.render(rec, u.summary(rec)),
                       "created_at": "2026-11-27T03:00:00Z"}
            found = proof_record.find([comment], "gui-flows", HEAD)
            self.assertEqual(u.verdict("app", "", {"gui-flows": found}, [], 7)[0], "success")
            # A new push: the record is for an older head and no longer counts.
            self.assertIsNone(proof_record.find([comment], "gui-flows", "b" * 40))

    def test_a_failed_look_records_a_fail(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "after").mkdir()
            (out / "after" / "light.png").write_bytes(png(2, 2))
            (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": ["boom"]}))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual((rec["suite"], rec["verdict"]), ("web-flows", "fail"))
            self.assertFalse(rec["visual"]["diffed"])

    def test_a_look_without_after_light_names_the_missing_file_and_the_layout(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "after").mkdir()
            (out / "after" / "split-open.png").write_bytes(png(2, 2))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD, suite="mac-flows")
            look = rec["runs"][0]
            self.assertEqual((look["name"], look["result"], rec["verdict"]), ("look", "fail", "fail"))
            self.assertIn("missing after/light.png", look["note"])
            self.assertIn("split-open.png", look["note"])
            self.assertIn("after/{light,dark}.png", look["note"])
            (out / "after" / "light.png").write_bytes(png(2, 2))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD, suite="mac-flows")
            self.assertEqual(rec["runs"][0]["result"], "pass")
            self.assertTrue(rec["runs"][0]["note"].startswith("unverified"))  # no text.json: not read, not failed


    def test_a_look_that_built_the_swift_app_records_mac_flows_the_app_gate_reads(self) -> None:
        plan = {"layers": ["web"], "needs_build": True, "build": {"Swift": ["Packages/macOS/A/Sources/B/C.swift"]}}
        self.assertEqual(u.suite_of(plan), "mac-flows")
        self.assertIn(u.suite_of(plan), u.suites_for("app"))
        self.assertEqual(u.suite_of({"layers": ["web", "rust"], "build": {"Swift": ["x.swift"]}}), "gui-flows")
        self.assertEqual(u.suite_of({"layers": ["web"]}), "web-flows")


class LoadFailureTest(unittest.TestCase):
    """A look whose after shot is the app's error screen is a fail that says why (cmux#72893: a Vite overlay,
    `Failed to resolve import`, was recorded as `pass, 2 changed`)."""
    OVERLAY = ["[plugin:vite:import-analysis] Failed to resolve import "
               '"../../../../web/services/upstreamError" from "src/agent-session/acpmux/failureCopy.ts"',
               "Click outside, press Esc key, or fix the code to dismiss."]

    def look(self, out: Path, texts) -> None:
        write_changed_frames(out)
        (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": [], "phases": {"total": 5}}))
        if texts is not None:
            (out / "text.json").write_text(json.dumps(texts))

    def test_an_overlay_read_off_the_after_shot_fails_the_record_and_names_it(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            self.look(out, {"after/light.png": {"text": self.OVERLAY, "privacy": []},
                            "after/dark.png": {"text": self.OVERLAY, "privacy": []}})
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual((rec["verdict"], rec["runs"][0]["result"]), ("fail", "fail"))
            self.assertIn("after/light.png shows a load failure (vite import error)", rec["runs"][0]["note"])
            self.assertIn("Failed to resolve import", rec["runs"][0]["note"])
            self.assertEqual(proof_record.problems(rec), [])
            text = u.summary(rec)
            self.assertRegex(text.splitlines()[0], r"fail: after/(light|dark)\.png shows a load failure")
            self.assertNotIn("changed", text.splitlines()[0])
            self.assertNotIn("diffed against NIGHTLY", text)

    def test_a_step_shot_dom_text_and_console_are_read_too(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            self.look(out, {"after/light.png": {"text": ["Home"], "privacy": []},
                            "after/dark.png": {"text": ["Home"], "privacy": []}})
            (out / "steps").mkdir()
            (out / "steps" / "settings.png").write_bytes(png(8, 8))
            (out / "steps" / "settings.dom.json").write_text(json.dumps({"text": "x\nFailed to fetch dynamically imported module"}))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual(rec["verdict"], "fail")
            self.assertIn("steps/settings.png shows a load failure (module load failure)", rec["runs"][0]["note"])
            (out / "steps" / "settings.dom.json").unlink()
            (out / "steps" / "settings.png").unlink()
            (out / "page").mkdir()
            (out / "page" / "console.jsonl").write_text(json.dumps({"args": ["Failed to resolve import ./x"]}) + "\n")
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual(rec["verdict"], "fail")
            self.assertIn("the page console logged a load failure", rec["runs"][0]["note"])

    def test_clean_text_passes(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            self.look(out, {"after/light.png": {"text": ["Settings", "Error reporting", "Something went wrong is fine"],
                                                "privacy": []},
                            "after/dark.png": {"text": ["Settings"], "privacy": []}})
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual(rec["verdict"], "pass")
            self.assertNotIn("note", rec["runs"][0])
            self.assertTrue(u.summary(rec).splitlines()[0].endswith(": pass"))

    def test_an_unread_shot_is_unverified_not_a_fail(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            self.look(out, None)
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD)
            self.assertEqual(rec["verdict"], "pass")
            self.assertIn("unverified", rec["runs"][0]["note"])
            self.assertIn("unverified", u.summary(rec))
            (out / "text.json").write_text(json.dumps({"after/light.png": {"text": None, "why": "no reader"}}))
            self.assertEqual(u.build_record(out, repo="o/r", pr=7, head=HEAD)["verdict"], "pass")


class SwiftDrawsTest(unittest.TestCase):
    """cmux#61522 marked two statics `nonisolated` in CmuxNextActions/ActionArgument.swift and needed a hand-added
    `Visual: none`. Leo: "shouldn't a build check fail beforehand fast like fast-fail is useful ci all stuff" and "i
    feel like there's more we can simplify/etc". A Swift file that imports nothing that draws is not visual."""
    P = "Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionArgument.swift"

    def affects(self, text, base=None):
        texts = [text] + ([base] if base is not None else [])
        return u.affects([self.P], read=lambda p: texts)

    def test_ffi_pin_roll_is_not_visual(self) -> None:
        # The release bot's pin PR (cmux#60965): the pin JSON and a Package.swift that imports only PackageDescription.
        files = {"Packages/macOS/CmuxNext/Package.swift": ["// swift-tools-version: 6.0\nimport PackageDescription\n"]}
        self.assertEqual(u.affects(["Packages/macOS/CmuxNext/app-ffi-pin.json", "Packages/macOS/CmuxNext/Package.swift"],
                                   read=lambda p: files[p]), "")

    def test_stdlib_only_imports_are_not_visual(self) -> None:
        self.assertEqual(self.affects("import Foundation\nimport os\npublic struct A { nonisolated static let x = 1 }"), "")
        self.assertEqual(self.affects("@preconcurrency import Foundation\nimport struct Darwin.Foo\n"), "")

    def test_a_drawing_or_local_import_is_visual(self) -> None:
        for mod in ("SwiftUI", "AppKit", "CoreGraphics", "QuartzCore", "WebKit", "CmuxNextDesign", "GhosttyKit"):
            with self.subTest(mod=mod):
                self.assertEqual(self.affects(f"import Foundation\nimport {mod}\n"), "app")

    def test_no_import_unread_or_a_dropped_ui_import_stays_visual(self) -> None:
        self.assertEqual(self.affects("struct A {}"), "app")

        def unread(path):
            raise OSError(path)
        self.assertEqual(u.affects([self.P], read=unread), "app")
        self.assertEqual(u.affects([self.P]), "app")
        self.assertEqual(self.affects("import Foundation\n", base="import SwiftUI\nstruct V: View {}"), "app")

    def test_a_comment_only_change_is_not_visual(self) -> None:
        # cmux#80531: trailing `// timeout:` reasons on SwiftUI files held the PR for a look that failed.
        base = "import SwiftUI\nlet x = f(timeout: .seconds(1))\n/* a */\n"
        self.assertEqual(self.affects("import SwiftUI\nlet x = f(timeout: .seconds(1)) // timeout: why\n/* b */\n", base), "")
        # Code, a string literal (a `//` inside one is not a comment) or a new comment line's blank stays visual.
        self.assertEqual(self.affects("import SwiftUI\nlet x = f(timeout: .seconds(2))\n/* a */\n", base), "app")
        self.assertEqual(self.affects('import SwiftUI\nlet s = "// x"\n', 'import SwiftUI\nlet s = "// y"\n'), "app")
        self.assertEqual(self.affects("import SwiftUI\n// new\nlet x = f(timeout: .seconds(1))\n/* a */\n", base), "app")
        self.assertEqual(self.affects(base), "app")

    def test_only_swift_under_a_visual_root_is_read(self) -> None:
        def boom(path):
            raise AssertionError(path)
        self.assertEqual(u.affects(["webviews/src/a.tsx"], read=boom), "web")
        self.assertEqual(u.affects(["Assets.xcassets/I.imageset/Contents.json"], read=boom), "app")
        self.assertEqual(u.affects(["Packages/iOS/X.swift"], read=boom), "")

    def test_one_drawing_file_makes_the_head_visual(self) -> None:
        texts = {"A.swift": "import Foundation\n", "B.swift": "import AppKit\n"}
        root = "Packages/macOS/CmuxNext/Sources/M/"
        read = lambda p: [texts[p[len(root):]]]  # noqa: E731
        self.assertEqual(u.affects([root + "A.swift", root + "B.swift"], read=read), "app")
        self.assertEqual(u.affects([root + "A.swift"], read=read), "")

    def test_markdown_wrapped_declaration_counts(self) -> None:
        # cmux#68796 (2026-11-30): "**Visual:** none (...)" read as undeclared and stopped its land twice.
        for body in ("**Visual:** none (launch ordering only)", "**Visual: none** (launch ordering only)",
                     "- Visual: none (launch ordering only)", "* __Visual:__ none: launch ordering only",
                     "_Visual: none_ (launch ordering only)"):
            with self.subTest(body=body):
                state, why = u.verdict("app", body, {}, [], 7)
                self.assertEqual(state, "success")
                self.assertIn("launch ordering only", why)
        self.assertNotEqual(u.verdict("app", "no Visual: none here", {}, [], 7)[0], "success")
        self.assertTrue(u.DECLARED_COMPLETE.search("**Visible-UI:** complete"))
        self.assertTrue(u.DECLARED_NOT_NEW.search("- **Visible-UI: none** (a fix)"))

    def test_a_bare_visual_none_does_not_take_the_next_line_for_its_reason(self):
        # cmux#88618, #88719 (2026-12-25): the footer's emoji became the status text and GitHub refused it.
        for end in ("\n\n", "\r\n\r\n"):
            state, desc = u.verdict("app", f"Visual: none{end}\U0001f916 Generated with [Claude Code](x)", {}, [], 7)
            self.assertEqual((state, desc), ("success", "Declared no visual change: no reason given"))

    def test_a_status_is_posted_without_the_characters_github_refuses(self):
        sent = []
        real, u.api = u.api, lambda path, token, method="GET", body=None: sent.append(body)
        try:
            self.assertTrue(u.post_status("success", "Declared no visual change: \U0001f916 copy \u2014 only", "o/r", "a", ["t"]))
        finally:
            u.api = real
        self.assertEqual(sent[0]["description"], "Declared no visual change: copy \u2014 only")

    def test_declared_none_still_passes_a_drawing_file(self) -> None:
        state, why = u.verdict("app", "Visual: none (logging only)", {}, [], 7)
        self.assertEqual(state, "success")
        self.assertIn("logging only", why)

    def test_non_drawing_foundation_order_file_is_not_visual(self) -> None:
        cef_order = (
            "import Foundation\n"
            "@MainActor enum CEFTabNavigationOrder {\n"
            "    static func load(_ tab: CEFTab) { tab.runtime.devToolsOrder.post(1) { true } }\n"
            "}\n"
        )
        p = "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/CEFTabNavigationOrder.swift"
        self.assertFalse(u.swift_draws([cef_order], p))
        self.assertEqual(u.affects([p], read=lambda _: [cef_order]), "")


N = "Packages/macOS/CmuxNext/"
# A tree shaped like CmuxNext's: Compat and Wakeups each mix files that draw (AppKit, QuartzCore) with files that do
# not, Devices and Daemon build on them, App draws. The app FFI's C modules come from build-app-ffi.sh's header list.
MODULE_TREE = {
    N + "Package.swift": """// swift-tools-version: 6.2
import PackageDescription
let appFFI: Target = .binaryTarget(name: "CCmuxAppFFI", url: "https://x/y.zip", checksum: "0")
let package = Package(name: "CmuxNext", targets: [appFFI,
    .target(name: "CmuxNextCompat", dependencies: [.product(name: "Atomics", package: "swift-atomics")]),
    .target(name: "CmuxNextWakeups", dependencies: ["CCmuxAppFFI", "CmuxNextCompat"]),
    .target(name: "CmuxNextDaemon", dependencies: ["CmuxNextWakeups"], swiftSettings: daemonSwiftSettings),
    .target(name: "CmuxNextDevices", dependencies: ["CCmuxAppFFI", "CmuxNextCompat", "CmuxNextWakeups"],
            plugins: ["DeviceGlyphGeneratorPlugin"]),
    .target(name: "CmuxNextDesign", dependencies: ["CmuxNextCompat"]),
    .target(name: "CmuxNextApp", dependencies: ["CmuxNextDaemon", "CmuxNextDesign", "CmuxNextDevices"]),
    .target(name: "CCmuxShot", path: "Sources/CCmuxShot"),
    .testTarget(name: "CmuxNextDevicesTests", dependencies: ["CmuxNextDevices"]),
])
""",
    "scripts/cmux-next/build-app-ffi.sh": 'headers_in=("$crates/cmux-layout-reducer-ffi/include/l.h:CCmuxLayoutReducerFFI"\n'
                                          '            "$crates/cmux-rd/include/rd.h:CCmuxRdFFI")\n',
    "cmux-tui/crates/cmux-layout-reducer-ffi/include/l.h": "#include <stdint.h>\n#include <sys/types.h>\nint f(void);\n",
    "cmux-tui/crates/cmux-rd/include/rd.h": "#include <stdint.h>\n#import <QuartzCore/QuartzCore.h>\n",
    N + "Sources/CCmuxShot/include/module.modulemap": 'module CCmuxShot {\n    header "shot.h"\n    export *\n}\n',
    N + "Sources/CCmuxShot/include/shot.h": "#include <stdbool.h>\n",
    N + "Sources/CmuxNextCompat/Mutex.swift": "import Foundation\npublic struct Mutex<T> {}\n",
    N + "Sources/CmuxNextCompat/MenuTracking.swift": "public import AppKit\npublic enum MenuTracking {}\n",
    N + "Sources/CmuxNextCompat/Bundle+Icons.swift": "import AppKit\nextension Bundle {\n    public func warmIcons() {}\n}\n",
    N + "Sources/CmuxNextWakeups/Backoff.swift": "import CmuxNextCompat\npublic struct Backoff { let m = Mutex<Int>() }\n",
    N + "Sources/CmuxNextWakeups/WakeupLedger.swift": "import CmuxNextCompat\nimport os\npublic final class WakeupLedger {}\n",
    N + "Sources/CmuxNextWakeups/FrameScheduler.swift": "public import AppKit\nimport QuartzCore\n"
                                                        "@MainActor public final class FrameScheduler {}\n",
    N + "Sources/CmuxNextWakeups/InputWatch.swift": "import CmuxNextCompat\n// MenuTracking in a comment is no use.\n"
                                                    "enum InputWatch { static let t = MenuTracking.self }\n",
    N + "Sources/CmuxNextDaemon/Connection/RetryWake.swift": "import CmuxNextCompat\nimport Darwin\nimport Dispatch\n"
                                                             "import Foundation\npublic final class RetryWake {\n"
                                                             "    private let state = Mutex<Int>()\n}\n",
    N + "Sources/CmuxNextDevices/DeviceHub.swift": "import CmuxNextWakeups\nimport os\n@MainActor @Observable\n"
                                                   "public final class DeviceHub {\n    let backoff = Backoff()\n"
                                                   "    public private(set) var sharesMacScreen = false\n}\n",
    N + "Sources/CmuxNextDevices/DeviceHub+Derived.swift": "import CmuxNextCompat\nextension DeviceHub {\n"
                                                           "    nonisolated static func derive() -> [String: Bool] { [:] }\n}\n",
    N + "Sources/CmuxNextDevices/AppRules.swift": "import CCmuxLayoutReducerFFI\nenum AppRules {}\n",
    N + "Sources/CmuxNextDesign/Theme.swift": "import SwiftUI\npublic struct Theme {}\n",
    N + "Sources/CmuxNextApp/SidebarBridge.swift": "import AppKit\nimport CmuxNextDevices\nimport Observation\n"
                                                   "final class SidebarBridge { var hub: DeviceHub? }\n",
    N + "Sources/CmuxNextApp/SidebarBridge+Intents.swift": "import CmuxNextDaemon\nimport CmuxNextDevices\n"
                                                           "extension SidebarBridge { func rebuild() {} }\n",
    N + "Tests/CmuxNextDevicesTests/DeviceHubObservationTests.swift": "@testable import CmuxNextDevices\nimport Foundation\n"
                                                                      "import Observation\nimport Testing\n",
}


def module_read(tree):
    def read(path):
        if path not in tree:
            raise OSError(path)
        return tree[path]
    return read


class ModuleGraphTest(unittest.TestCase):
    """Leo, 2026-11-30: "if it didnt need it why did it have a look at ui check???". cmux#70551 (merged cdcc403d) made
    SwiftUI views refresh less often and changed no pixels, yet cmux/ui-proof asked for a look: DeviceHub.swift imports
    only CmuxNextWakeups and os, RetryWake.swift CmuxNextCompat, Darwin, Dispatch and Foundation, and any Cmux import
    counted as drawing. A module counts only for what in it can draw, read from the tree's Package.swift files."""
    FILES_70551 = (N + "Sources/CmuxNextApp/SidebarBridge+Intents.swift", N + "Sources/CmuxNextApp/SidebarBridge.swift",
                   N + "Sources/CmuxNextDaemon/Connection/RetryWake.swift",
                   N + "Sources/CmuxNextDevices/DeviceHub+Derived.swift", N + "Sources/CmuxNextDevices/DeviceHub.swift",
                   N + "Tests/CmuxNextDevicesTests/DeviceHubObservationTests.swift")

    def setUp(self) -> None:
        self.tree = dict(MODULE_TREE)
        self.modules = u.SwiftModules(list(self.tree), module_read(self.tree))

    def draws(self, path, text=None, modules=None):
        return u.swift_draws([self.tree[path] if text is None else text], path, modules or self.modules)

    def test_70551_files(self) -> None:
        want = {"SidebarBridge+Intents.swift": True, "SidebarBridge.swift": True, "RetryWake.swift": False,
                "DeviceHub+Derived.swift": False, "DeviceHub.swift": False}
        for path in self.FILES_70551[:5]:
            with self.subTest(path=path):
                self.assertEqual(self.draws(path), want[path.rsplit("/", 1)[1]])
                self.assertTrue(u.swift_draws([self.tree[path]]), "without the graph every Cmux import drew")
        read = lambda p: [self.tree[p]]  # noqa: E731
        self.assertEqual(u.affects(self.FILES_70551[2:], read=read, modules=self.modules), "")
        self.assertEqual(u.affects(self.FILES_70551[2:], read=read), "app")
        # The App's two files (an AppKit module, the sidebar's sharing flag) still want a look.
        self.assertEqual(u.affects(self.FILES_70551, read=read, modules=self.modules), "app")

    def test_modules_come_from_package_swift(self) -> None:
        m = self.modules
        self.assertEqual(m.module_of(N + "Sources/CmuxNextDaemon/Connection/RetryWake.swift"), "CmuxNextDaemon")
        self.assertEqual(m.module_of(N + "Tests/CmuxNextDevicesTests/DeviceHubObservationTests.swift"),
                         "CmuxNextDevicesTests")
        self.assertEqual(m.module_of("Packages/macOS/Other/X.swift"), None)
        self.assertIn("CCmuxAppFFI", m.opaque)
        self.assertEqual(sorted(m.draw_names("CmuxNextWakeups")), ["FrameScheduler", "InputWatch"])
        self.assertEqual(m.draw_names("CmuxNextCompat"), {("Bundle", ".warmIcons"), "MenuTracking"})

    def test_a_drawing_name_reached_through_a_module_draws(self) -> None:
        p = N + "Sources/CmuxNextDevices/DeviceHub.swift"
        for code in ("let s = FrameScheduler()", "let t = InputWatch.t", "func f() { Bundle.main.warmIcons() }"):
            with self.subTest(code=code):
                self.assertTrue(self.draws(p, "import CmuxNextWakeups\nimport CmuxNextCompat\n" + code))
        # Its own module's drawing declarations count too, and a name in a comment does not.
        self.tree[N + "Sources/CmuxNextDevices/Glyph.swift"] = "import AppKit\nstruct DeviceGlyph {}\n"
        modules = u.SwiftModules(list(self.tree), module_read(self.tree))
        self.assertTrue(self.draws(p, "import CmuxNextCompat\nlet g = DeviceGlyph()", modules))
        self.assertFalse(self.draws(p, "import CmuxNextCompat\n// DeviceGlyph is drawn elsewhere\nlet g = 1", modules))

    def test_a_framework_or_unreadable_import_draws(self) -> None:
        p = N + "Sources/CmuxNextDevices/DeviceHub.swift"
        for mod in ("SwiftUI", "AppKit", "QuartzCore", "Metal", "WebKit", "CmuxNextDesign", "GhosttyKit", "CCmuxRdFFI",
                    "CCmuxAppFFI"):
            with self.subTest(mod=mod):
                self.assertTrue(self.draws(p, f"import CmuxNextCompat\nimport {mod}\nlet x = Theme()"))
        # The C modules whose headers include only C library headers do not draw.
        self.assertFalse(self.draws(p, "import CCmuxLayoutReducerFFI\nimport CCmuxShot\nimport CmuxNextCompat\n"))

    def test_an_exported_import_comes_along(self) -> None:
        self.tree[N + "Sources/CmuxNextDaemon/Exports.swift"] = "@_exported import CmuxNextWakeups\n"
        modules = u.SwiftModules(list(self.tree), module_read(self.tree))
        p = N + "Sources/CmuxNextDevices/DeviceHub.swift"
        self.assertTrue(self.draws(p, "import CmuxNextDaemon\nlet s = FrameScheduler()", modules))
        self.assertFalse(self.draws(p, "import CmuxNextDaemon\nlet s = Backoff()", modules))

    def test_unread_stays_visual(self) -> None:
        p = N + "Sources/CmuxNextDevices/DeviceHub.swift"
        del self.tree[N + "Sources/CmuxNextWakeups/Backoff.swift"]
        paths = list(self.tree) + [N + "Sources/CmuxNextWakeups/Backoff.swift"]
        self.assertTrue(self.draws(p, None, u.SwiftModules(paths, module_read(self.tree))))
        # No import, a dropped drawing import at the base, a file outside every target: as before.
        self.assertTrue(self.draws(p, "struct A {}"))
        self.assertTrue(u.swift_draws([self.tree[p], "import AppKit\n"], p, self.modules))
        self.assertTrue(u.swift_draws(["import CmuxNextCompat\n"], "App/Main.swift", self.modules))
        self.assertTrue(u.swift_draws(["import CmuxNextCompat\n"], p, None))
        # A stdlib-only file stays not visual without reading anything.
        self.assertFalse(u.swift_draws(["import Foundation\n"], p, u.SwiftModules([], module_read({}))))

    def test_package_targets(self) -> None:
        got = u.package_targets(self.tree[N + "Package.swift"], N.rstrip("/"))
        self.assertIn(("target", "CmuxNextDaemon", N + "Sources/CmuxNextDaemon/"), got)
        self.assertIn(("target", "CCmuxShot", N + "Sources/CCmuxShot/"), got)
        self.assertIn(("testTarget", "CmuxNextDevicesTests", N + "Tests/CmuxNextDevicesTests/"), got)
        self.assertIn(("binaryTarget", "CCmuxAppFFI", N + "Sources/CCmuxAppFFI/"), got)
        self.assertEqual(u.package_targets('// .target(name: "Gone")\n.target(name: "A", path: "x/../y")', ""),
                         [("target", "A", "y/")])

    def test_the_real_70551_tree(self) -> None:
        """At cdcc403d itself, when this checkout has it (a full clone; CI's shallow checkout skips)."""
        sha = "cdcc403d182fde78e30c2e9acbb75b64cc84a626"
        import subprocess
        try:
            subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", sha + "^{commit}"], check=True,
                           capture_output=True, env=dict(os.environ, GIT_NO_LAZY_FETCH="1"))
        except (OSError, subprocess.CalledProcessError):
            self.skipTest("cdcc403d not in this checkout")
        cwd = os.getcwd()
        os.chdir(ROOT)
        try:
            modules = u.tree_modules(sha)
            self.assertIsNotNone(modules)
            for path in self.FILES_70551:
                text = subprocess.run(["git", "show", f"{sha}:{path}"], capture_output=True, text=True).stdout
                with self.subTest(path=path):
                    self.assertEqual(u.affects([path], read=lambda p: [text], modules=modules),
                                     "app" if "/CmuxNextApp/" in path else "")
        finally:
            os.chdir(cwd)


class RevertedHistoryTest(unittest.TestCase):
    """Before -> after on the data the gate was added on (cmuxterm-hq docs/findings/ui-regressions.md): the 25
    desktop UI PRs reverted or fixed forward 2026-10-16..11-27. Before: none carried a look at its head, all merged.
    After: each is held `pending` until one is posted; those adding new visible UI also until it ships whole."""
    # PR: (a file it changed, a file it added that is new visible UI or None)
    HISTORY = {
        22822: ("Packages/macOS/Sources/CmuxNext/AgentPane/LinkRouter.swift", None),
        23969: ("Packages/macOS/Sources/CmuxNext/Tabs/OutboundTab.swift", None),
        26551: ("webviews/src/gallery/Gallery.tsx", None),
        26568: ("webviews/src/chat/Composer.tsx", None),
        26988: ("webviews/src/chat/Inspector.tsx", "webviews/src/chat/SubagentSummaryCard.tsx"),
        29974: ("webviews/src/artifacts/index.tsx", "webviews/src/artifacts/ArtifactsPage.tsx"),
        31365: ("Packages/macOS/Sources/CmuxNext/App.swift", "Packages/macOS/Sources/CmuxNext/CmuxTouchBar.swift"),
        37777: ("Packages/macOS/Sources/CmuxNext/Home/Home.swift",
                "Packages/macOS/Sources/CmuxNext/Home/HomeConversationPage.swift"),
        41446: ("webviews/src/transcript/Transcript.tsx", None),
        49506: ("Packages/macOS/Sources/CmuxNext/Sidebar/SidebarModel.swift", None),
        50499: ("Packages/Shared/CmuxTheme/Sources/Glass.swift", None),
        52997: ("Packages/macOS/Sources/CmuxNext/Sidebar/ChiefRow.swift", None),
    }

    def test_every_one_is_held_until_a_look(self) -> None:
        for pr, (changed, added) in self.HISTORY.items():
            with self.subTest(pr=pr):
                files = [changed] + ([added] if added else [])
                need = u.affects(files)
                self.assertNotEqual(need, "")
                state, _ = u.verdict(need, "", {}, u.new_ui([added] if added else []), pr)
                self.assertEqual(state, "pending")

    def test_new_visible_ui_is_held_past_the_look(self) -> None:
        # Thin looks (< 3 gallery captures) still hold new visible UI pending; full looks (3+ captures + video) pass.
        thin = {"gui-flows": record(captures=2), "mac-flows": record(suite="mac-flows", captures=2)}
        full = {"gui-flows": record(), "mac-flows": record(suite="mac-flows")}
        for pr, (changed, added) in self.HISTORY.items():
            if added:
                with self.subTest(pr=pr):
                    need = u.affects([changed, added])
                    self.assertEqual(u.verdict(need, "", thin, u.new_ui([added]), pr)[0], "pending")
                    self.assertEqual(u.verdict(need, "", full, u.new_ui([added]), pr)[0], "success")


class ReadFailureTest(unittest.TestCase):
    def test_both_gates_report_http_metadata_without_secrets(self) -> None:
        for code in (403, 429, 503):
            for module, argv, target in ((u, ["gate"], "gate_now"),
                                         (proof_record, ["gate", "--suite", "ios-flows"], "pr_comments")):
                with self.subTest(code=code, module=module.__name__):
                    error = urllib.error.HTTPError(
                        "https://user:secret@api.github.com/repos/manaflow-ai/cmux/issues/7/comments?token=secret",
                        code, "secret response reason", {"X-GitHub-Request-Id": "ABCD:1234", "Retry-After": "60",
                        "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1795776600",
                        "Authorization": "Bearer secret"}, io.BytesIO(b"secret response body"))
                    stdout, stderr = io.StringIO(), io.StringIO()
                    with mock.patch.dict(os.environ, {"REPO": "manaflow-ai/cmux", "PR": "7", "SHA": HEAD,
                                                      "GH_TOKEN": "secret", "GATE_READ_BUDGET_S": "0"}), \
                            mock.patch.object(module, target, side_effect=error), \
                            contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                        # An unread proof is unknown (scripts/ci/gate_read.py): pending, never a pass, never a red.
                        # proof_record's gate exits UNREAD (its caller posts the pending); ui_proof_verdict's 0.
                        want = proof_record.UNREAD if module is proof_record else 0
                        self.assertEqual(module.main(argv), want)
                    self.assertTrue(stdout.getvalue().startswith("pending\tunknown: "))
                    self.assertIn(f"HTTPError {code}", stdout.getvalue())
                    self.assertIn("re-run this job", stdout.getvalue())
                    self.assertIn("::warning title=", stderr.getvalue())
                    details = json.loads(stderr.getvalue().splitlines()[0])
                    self.assertEqual(details["status"], code)
                    self.assertEqual(details["endpoint"], "/repos/manaflow-ai/cmux/issues/7/comments")
                    self.assertEqual(details["request_id"], "ABCD:1234")
                    self.assertEqual(details["retry_after"], "60")
                    self.assertEqual(details["rate_remaining"], "0")
                    self.assertEqual(details["rate_reset"], "1795776600")
                    self.assertNotIn("secret", stdout.getvalue() + stderr.getvalue())
                    self.assertEqual(error.fp.tell(), 0)

    def test_unknown_endpoint_and_unexpected_headers_are_omitted(self) -> None:
        error = urllib.error.HTTPError("https://example.com/secret?token=secret", 403, "secret",
                                       {"X-GitHub-Request-Id": "secret\nline", "Retry-After": "secret"}, None)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            self.assertEqual(proof_record.read_error(error), "HTTPError 403")
        self.assertEqual(json.loads(stderr.getvalue()), {"error": "HTTPError", "status": 403})

    def test_non_http_failure_keeps_its_type_without_exception_text(self) -> None:
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            self.assertEqual(proof_record.read_error(TimeoutError("secret")), "TimeoutError")
            self.assertEqual(proof_record.read_error(urllib.error.HTTPError(
                "https://api.github.com/repos/manaflow-ai/cmux/pulls/7", 500, "secret", None, None)),
                "HTTPError 500")
        self.assertNotIn("secret", stderr.getvalue())


class RouterTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        import pr_router
        cls.status = staticmethod(pr_router.ui_status)

    def event(self, base="feat-cmux-next", draft=False) -> dict:
        repo = {"full_name": "manaflow-ai/cmux"}
        return {"pull_request": {"draft": draft, "base": {"ref": base, "repo": repo}, "head": {"repo": repo}}}

    def test_route_states(self) -> None:
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}):
            self.assertEqual(self.status(self.event(), ["docs/a.md"])[0], "success")
            self.assertEqual(self.status(self.event(), ["webviews/src/a.tsx"])[0], "pending")
            self.assertEqual(self.status(self.event(), None)[0], "pending")
            self.assertEqual(self.status(self.event(draft=True), ["webviews/src/a.tsx"]), ("", ""))
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": "0"}):
            self.assertEqual(self.status(self.event(), ["webviews/src/a.tsx"])[0], "success")

    def test_workflow_posts_it_and_runs_the_gate_job(self) -> None:
        import yaml
        wf = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())
        route = wf["jobs"]["route"]
        self.assertIn("ui_status", route["outputs"])
        checkout = next(s for s in route["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        sparse = checkout["with"]["sparse-checkout"]
        self.assertIn("scripts/ci/ui_proof_verdict.py", sparse)
        self.assertIn("scripts/ci/proof_record.py", sparse)
        self.assertTrue(any(s.get("name") == "Post the UI proof status" for s in route["steps"]))
        job = wf["jobs"]["ui-proof-status"]
        self.assertEqual(job["name"], u.GATE_JOB)
        self.assertIn("needs.route.outputs.ui_status == 'pending'", job["if"])
        self.assertIn("ui_proof_verdict.py gate", job["steps"][-1]["run"])


class InfraLookTest(unittest.TestCase):
    """A look that could not run for the fleet's own reasons (the display Mac's Screen Recording refused, the
    controller's 503 or timeout) is no verdict on the change: its record says the look did not run and cmux/ui-proof
    stays pending, never failure. cmux#78138 (2026-12-10): "LookError: screencapture -l5703: could not create image
    from window" on a display Mac without Screen Recording posted a fail record and turned the gate red."""

    SHOT = "LookError: screencapture -l5703: could not create image from window"
    DOWN = "cmux-ci: controller unavailable, no verdict (infra): 15 tries over 577 s, last: TimeoutError: timed out"

    def look(self, errors: list[str]) -> dict:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "after").mkdir()
            (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": errors}))
            return u.build_record(out, repo="o/r", pr=7, head=HEAD)

    def gate(self, rec: dict, pr: int = 78138) -> tuple[str, str]:
        comment = {"author_association": "MEMBER", "body": proof_record.render(rec, u.summary(rec)),
                   "created_at": "2026-12-10T03:00:00Z"}
        found = proof_record.find([comment], rec["suite"], HEAD)
        return u.verdict("web", "", {rec["suite"]: found}, [], pr)

    def test_infra_reasons_are_the_fleets_not_the_changes(self) -> None:
        for why in (self.SHOT, "screencapture -D1: could not create image from display",
                    "video: the window recording did not start: no Screen Recording grant",
                    # media/record-window.swift writes its CaptureError to stderr as Swift prints the enum.
                    'video: the window recording did not start: message("no Screen Recording grant")',
                    'flow: flow share step 1 (shot): {"error": "screencapture -l9: could not create image from window"}',
                    "window screenshot exit 1: The window server gave no image of the window",
                    "computer-use: screen_capture denied",
                    # The controller's look_result when its 503s outlast the submit window (hot_verify_look.go keep).
                    "step none unsubmitted: the step could not be queued within 30m0s: HTTP 503 Service Unavailable",
                    # NIGHTLY's own copy refused too (hot-verify.py's before entry of a prebuilt-app look).
                    "before (NIGHTLY's copy, not the change): screencapture -l12: could not create image from window",
                    self.DOWN, "cmux-ci: the controller is restarting; trying again with back-off for up to 600 s"):
            with self.subTest(why=why):
                self.assertTrue(u.infra_reason(why))
        # A product step's own words that mention a controller, a timeout or Screen Recording are the change's.
        for why in ("boom", "step settings: text 'Agents' not found", "TypeError: x is undefined",
                    "missing after/light.png (after/ has: none)", LookFailedTest.CANCELLED, "",
                    "step settings: SettingsWindowController never showed: waitFor timed out",
                    "AbortController aborted: TimeoutError", "ViewController redrew after 5030 ms",
                    "controller state 'restarting'", "step share: text 'Screen Recording off' not found",
                    "step share: text 'Screen Recording denied' not found",
                    "step grant: text 'Screen Recording is not granted' not found",
                    # The fleet's exact words inside a product step's own answer are still the product's.
                    "step open: text 'controller returned HTTP 503' not found",
                    'flow: flow share step 2 (open): {"error": "text \'controller returned HTTP 503\' not found"}',
                    "text 'no Screen Recording grant' not found",
                    "step toast: expected 'could not create image from window' in the toast",
                    # The app's own RPC error, passed through by hot-verify's rpc(): no fleet producer writes it.
                    'flow: flow share step 2 (open): {"error": "controller returned HTTP 503"}',
                    "controller answered HTTP 503",
                    # The app's own RPC answer may say it too: only cmux-ci's line is the fleet's.
                    'flow: flow share step 2 (open): {"error": "the controller is restarting"}',
                    "the controller is restarting",
                    # Inside an app RPC answer even cmux-ci's and the controller's exact lines are the app's: no
                    # controller outage reaches a step's answer, only a shot's LookError does.
                    'flow: flow share step 2 (open): {"error": "cmux-ci: controller unavailable, no verdict (infra)"}',
                    '{"error": "cmux-ci: the controller is restarting; trying again"}',
                    '{"error": "the step could not be queued within 30m0s: HTTP 503"}',
                    "step 9f2 failed (exit 1): step share: text 'Agents' not found"):
            with self.subTest(why=why):
                self.assertEqual(u.infra_reason(why), "")

    def test_an_infra_look_records_a_run_that_did_not_run(self) -> None:
        for why in (self.SHOT, self.DOWN):
            with self.subTest(why=why):
                rec = self.look([why])
                self.assertEqual(proof_record.problems(rec), [])
                look = rec["runs"][0]
                self.assertEqual(look["result"], "error")
                self.assertTrue(look["reason"].startswith("infra: "))
                self.assertIn(why[:40], look["note"])
                text = u.summary(rec)
                self.assertNotIn(": fail", text)
                self.assertIn("did not run", text)

    def test_an_infra_look_never_turns_the_gate_red(self) -> None:
        for why in (self.SHOT, self.DOWN):
            with self.subTest(why=why):
                state, desc = self.gate(self.look([why]))
                self.assertEqual(state, "pending")
                # A LOOK_WAIT pending: the stale sweep still bounds it when no look comes.
                self.assertTrue(desc.startswith(u.LOOK_WAIT))
                self.assertIn("infra", desc)
                self.assertIn(u.LOOK_CMD.format(pr=78138), desc)
                self.assertLessEqual(len(desc), 140)

    def receipt(self, receipt: dict) -> dict:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "after").mkdir()
            (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, **receipt}))
            return u.build_record(out, repo="o/r", pr=7, head=HEAD)

    def test_a_capture_refused_before_or_inside_a_flow_is_infra(self) -> None:
        # hot-verify adds "its steps never ran" when the capture failed before the flow, and a shot step that
        # screencapture refused records ok false with the error in its answer: both are the fleet's.
        answer = json.dumps({"error": self.SHOT})
        for receipt in ({"errors": [self.SHOT, "flow: flow share: its steps never ran on the copy with the change in"]},
                        {"errors": [f"flow: flow share step 1 (shot): {answer}", "flow: flow share: 1 of 3 steps ran"],
                         "steps": [{"kind": "rpc", "name": "open", "ok": True},
                                   {"kind": "shot", "name": "shot", "ok": False, "answer": answer}]}):
            with self.subTest(receipt=receipt):
                rec = self.receipt(receipt)
                self.assertEqual(proof_record.problems(rec), [])
                self.assertTrue(u.record_infra([rec]))
                self.assertEqual(self.gate(rec)[0], "pending")
        # A product step's failure beside the refused shot is still the change's. The look's only error is the
        # refused shot, so the look itself is infra and the step's own class alone decides the gate.
        # Only a shot step's answer is hot-verify's own LookError: an rpc step's answer is the app's, whatever it says.
        for product in ("text 'Agents' not found", json.dumps({"error": "cmux-ci: controller unavailable"}), answer):
            with self.subTest(product=product):
                rec = self.receipt({"errors": [f"flow: flow share step 1 (shot): {answer}"],
                                    "steps": [{"kind": "shot", "name": "shot", "ok": False, "answer": answer},
                                              {"kind": "rpc", "name": "open", "ok": False, "answer": product}]})
                self.assertEqual(rec["runs"][0]["result"], "error")
                self.assertEqual([r["result"] for r in rec["runs"][1:]], ["error", "fail"])
                self.assertEqual(self.gate(rec)[0], "failure")
        self.assertEqual(self.gate(self.receipt({"errors": ["flow: flow share: its steps never ran on the copy"]}))[0],
                         "failure")

    def test_an_infra_record_is_no_answer_to_the_sweep(self) -> None:
        # A newer infra record must not make the sweep rerun the gate: that reposts the pending and restarts the
        # 6 h clock on every look the fleet cannot run.
        def comment(rec, at):
            return {"author_association": "MEMBER", "body": proof_record.render(rec, u.summary(rec)),
                    "created_at": at, "html_url": f"https://x/{at}"}
        infra = self.look([self.SHOT])
        for comments, want in (([comment(infra, "2026-12-10T09:00:00Z")], ""),
                               ([comment(record(suite="gui-flows"), "2026-12-10T08:00:00Z"),
                                 comment(infra, "2026-12-10T09:00:00Z")], "2026-12-10T08:00:00Z"),
                               ([comment(record(suite="web-flows", verdict="fail"), "2026-12-10T07:00:00Z"),
                                 comment(infra, "2026-12-10T09:00:00Z")], "2026-12-10T07:00:00Z")):
            with self.subTest(want=want), mock.patch.object(u.proof_record, "pr_comments", return_value=comments), \
                    mock.patch.object(u.proof_record, "writer_check", return_value=lambda login: True):
                self.assertEqual(u.record_at("o/r", 7, HEAD, "t", []), want)

    def test_capture_refused_on_both_copies_is_infra(self) -> None:
        # A prebuilt-app look shoots NIGHTLY's copy first; a Mac without Screen Recording refuses both.
        rec = self.look([f"before (NIGHTLY's copy, not the change): {self.SHOT}", self.SHOT])
        self.assertEqual(rec["runs"][0]["result"], "error")
        self.assertEqual(self.gate(rec)[0], "pending")

    def test_a_newer_infra_record_never_hides_an_earlier_answer(self) -> None:
        # A look that did not run answers nothing: the suite's earlier product failure (or pass) at this head stands.
        def comment(rec, at):
            return {"author_association": "MEMBER", "body": proof_record.render(rec, u.summary(rec)),
                    "created_at": at, "html_url": f"https://x/{at}"}
        infra = self.look([self.SHOT])
        for earlier, want in ((record(suite="web-flows", verdict="fail"), "failure"),
                              (record(suite="web-flows"), "success")):
            comments = [comment(earlier, "2026-12-10T07:00:00Z"), comment(infra, "2026-12-10T09:00:00Z")]
            got = u.answer_record(comments, "web-flows", HEAD, [], lambda login: True)
            self.assertEqual(u.verdict("web", "", {"web-flows": got}, [], 7)[0], want)
        alone = u.answer_record([comment(infra, "2026-12-10T09:00:00Z")], "web-flows", HEAD, [], lambda login: True)
        self.assertEqual(u.verdict("web", "", {"web-flows": alone}, [], 7)[0], "pending")

    def test_look_failed_for_infra_keeps_a_posted_failure(self) -> None:
        swept = {"context": u.STATUS_CONTEXT, "state": "failure",
                 "description": u.look_failed("no look result within 6 h of the pending post", 7)[1]}
        # A product failure a record posted stands too; and an unread status posts nothing (the gate's own stands).
        product = {"context": u.STATUS_CONTEXT, "state": "failure", "description": "Visual change: web-flows failed"}
        unread = OSError("HTTP 502")
        for status, posted in ((swept, 0), (product, 0), (unread, 0), (None, 1),
                               ({"state": "pending", "description": u.NO_LOOK}, 1)):
            read = {"side_effect": status} if isinstance(status, Exception) else {"return_value": status}
            with self.subTest(status=status), mock.patch.object(u, "current_status", **read), \
                    mock.patch.object(u, "pr_body", return_value=""), \
                    mock.patch.object(u, "post_status", return_value=True) as post, \
                    mock.patch.dict(os.environ, {"TOKENS": "t", "REPO": "r", "SHA": HEAD}), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(u.main(["look-failed", "--pr", "7", "--reason", self.DOWN]), 0)
            self.assertEqual(post.call_count, posted)

    def test_a_product_error_beside_an_infra_one_still_fails(self) -> None:
        rec = self.look([self.SHOT, "boom"])
        self.assertEqual(rec["runs"][0]["result"], "fail")
        self.assertEqual(self.gate(rec)[0], "failure")
        self.assertEqual(self.gate(self.look(["boom"]))[0], "failure")

    def test_an_infra_record_beside_a_failed_suite_still_fails(self) -> None:
        bad = record(suite="gui-flows", verdict="fail")
        infra = self.look([self.SHOT])
        self.assertEqual(u.verdict("web", "", {"web-flows": infra, "gui-flows": bad}, [], 7)[0], "failure")

    def test_the_record_command_exits_zero_for_a_look_that_did_not_run(self) -> None:
        for errors, rc in (([self.SHOT], 0), ([self.DOWN], 0), (["boom"], 1)):
            with self.subTest(errors=errors), tempfile.TemporaryDirectory() as d:
                (Path(d) / "after").mkdir()
                (Path(d) / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": errors}))
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(u.main(["record", "--out", d, "--pr", "7", "--repo", "o/r", "--head", HEAD]), rc)
                self.assertEqual("did not run" in err.getvalue(), rc == 0)

    def test_a_gate_rerun_keeps_the_sweeps_failure_over_an_infra_record(self) -> None:
        # The stale sweep's failure at this head stands: a body edit's rerun must not restart its 6 h clock.
        rec = self.look([self.SHOT])
        swept = {"context": u.STATUS_CONTEXT, "state": "failure",
                 "description": u.look_failed("no look result within 6 h of the pending post", 7)[1]}
        for status, want in ((swept, "failure"), (None, "pending")):
            def api(path, token, *a, **k):
                return {"statuses": [status] if status else []} if "/status" in path else {"body": ""}
            with self.subTest(status=status), mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}), \
                    mock.patch.object(u, "changed_files", return_value=["webviews/src/a.tsx"]), \
                    mock.patch.object(u, "added_files", return_value=[]), \
                    mock.patch.object(u, "api", side_effect=api), \
                    mock.patch.object(u, "carried_records", return_value=("", {})), \
                    mock.patch.object(u.proof_record, "writer_check", return_value=lambda login: True), \
                    mock.patch.object(u.proof_record, "pr_comments", return_value=[]), \
                    mock.patch.object(u.proof_record, "find", side_effect=lambda c, suite, *a: rec
                                      if suite == rec["suite"] else None):
                self.assertEqual(u.gate_now("manaflow-ai/cmux", "7", HEAD, "t", [])[0], want)

    def test_the_sweep_bounds_an_infra_pending(self) -> None:
        now = u.dt.datetime(2026, 12, 10, 12, 0, tzinfo=u.dt.timezone.utc)
        desc = u.look_infra("no screen capture", 7)[1]
        prs = [LookFailedTest.node(7, "PENDING", "2026-12-10T05:00:00Z", desc),
               LookFailedTest.node(8, "PENDING", "2026-12-10T11:00:00Z", desc)]
        self.assertEqual([s["pr"] for s in u.stale_pending(prs, now, 6)], [7])
        posts = []
        with mock.patch.object(u, "open_prs", return_value=prs):
            u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: posts.append(a) or True,
                    answered=lambda pr, sha: "", rerun=lambda sha: self.fail("no record, no rerun"), rules_at="")
        self.assertEqual([p[0] for p in posts], ["failure"])

    def test_a_look_that_could_not_run_for_infra_stays_pending(self) -> None:
        for why in (self.DOWN, "step none unsubmitted: the step could not be queued within 30m0s: HTTP 503 Service Unavailable", self.SHOT):
            with self.subTest(why=why):
                state, desc = u.look_failed(why, 7)
                self.assertEqual(state, "pending")
                self.assertTrue(desc.startswith(u.LOOK_WAIT))
                self.assertIn(u.LOOK_CMD.format(pr=7), desc)
                self.assertLessEqual(len(desc), 140)
        # capacity is not an infra fault of one run: the bound's failure stands
        self.assertEqual(u.look_failed(LookFailedTest.CANCELLED, 7)[0], "failure")


class LookFailedTest(unittest.TestCase):
    """A look that could not run posts failure with its reason within a bound, never an endless pending
    (cmux#61289, #61543, #61546 sat pending 4 h+ on 2026-11-27 while each look was cancelled)."""

    CANCELLED = "cancelled: no fleet Mac took the look within 3h0m0s"

    def test_look_failed_names_reason_and_next_step(self) -> None:
        state, desc = u.look_failed(self.CANCELLED, 61289)
        self.assertEqual(state, "failure")
        self.assertTrue(desc.startswith(u.LOOK_FAILED + ": " + self.CANCELLED))
        self.assertIn("cmux-ci hot-verify 61289 --look --record", desc)
        self.assertLessEqual(len(desc), 140)
        self.assertIn("one more look is queued", u.look_failed(self.CANCELLED, 1, again=True)[1])
        # one more look queued: no verdict yet, so pending, never failure; no look coming: failure
        self.assertEqual("pending", u.look_failed(self.CANCELLED, 1, again=True)[0])
        self.assertEqual("failure", u.look_failed(self.CANCELLED, 1)[0])
        self.assertLessEqual(len(u.look_failed("x " * 200, 1)[1]), 140)
        self.assertIn("no reason given", u.look_failed("", 1)[1])

    def test_a_look_that_could_not_run_keeps_a_declared_none(self) -> None:
        # cmux#39287 (2026-11-28): "Visual: none (...)" in the body, a stale look cancelled after 3 h, gate red.
        state, desc = u.look_failed_unless_declared("x\nVisual: none (deletes dead modules)\n", self.CANCELLED, 39287)
        self.assertEqual(state, "success")
        self.assertTrue(desc.startswith("Declared no visual change: deletes dead modules"))
        self.assertEqual(u.look_failed_unless_declared("no line", self.CANCELLED, 1)[0], "failure")
        self.assertEqual(u.look_failed_unless_declared(None, self.CANCELLED, 1)[0], "failure")

    def test_look_failed_reads_the_body_through_its_tokens(self) -> None:
        calls = []

        def api(path, token, *a, **k):
            calls.append((path, token))
            if token == "spent":
                raise RuntimeError("403")
            return {"body": "Visual: none (copy only)"}
        with mock.patch.object(u, "api", side_effect=api):
            self.assertEqual(u.pr_body("o/r", 7, ["spent", "ok"]), "Visual: none (copy only)")
        self.assertEqual(calls[-1], ("repos/o/r/pulls/7", "ok"))
        with mock.patch.object(u, "api", side_effect=RuntimeError("down")):
            self.assertIsNone(u.pr_body("o/r", 7, ["a"]))

    def test_look_reason_from_step_outputs(self) -> None:
        self.assertEqual(u.look_reason({"TAR": "false", "REASON": self.CANCELLED}), self.CANCELLED)
        self.assertEqual(u.look_reason({"TAR": "false"}), "the fleet sent no result")
        self.assertEqual(u.look_reason({"RESULT_OUTCOME": "failure"}), "the look's result was not read")
        self.assertIn("build", u.look_reason({"TAR": "true", "NEEDS_BUILD": "true"}))
        self.assertIn("nothing", u.look_reason({"TAR": "true", "NOTHING": "true"}))
        self.assertIn("receipt", u.look_reason({"TAR": "true", "NO_RECEIPT": "true"}))
        self.assertIn("unpacked", u.look_reason({"TAR": "true", "STAGE_OUTCOME": "failure"}))

    def test_gate_rerun_keeps_the_failure(self) -> None:
        failed = {"context": u.STATUS_CONTEXT, "state": "failure", "description": u.look_failed(self.CANCELLED, 7)[1]}
        self.assertEqual(u.kept_look_failure(failed), ("failure", failed["description"]))
        self.assertIsNone(u.kept_look_failure({"state": "failure", "description": "UI proof at this head failed: x"}))
        self.assertIsNone(u.kept_look_failure({"state": "pending", "description": failed["description"]}))
        self.assertIsNone(u.kept_look_failure(None))

    def test_look_failure_never_replaces_a_success(self) -> None:
        """cmux#64036: the router's no-UI success, then three look failures (capacity, queue, no receipt)."""
        ok = {"context": u.STATUS_CONTEXT, "state": "success", "description": "Touches nothing a user sees"}
        self.assertTrue(u.settled_success(ok))
        for status in (None, {"state": "pending", "description": "Visual change, no look at this head"},
                       {"state": "failure", "description": "UI proof at this head failed: x"}):
            self.assertFalse(u.settled_success(status))
        for reason in (self.CANCELLED, "the fleet's look queue was full (over 60 queued looks)",
                       "the look's pictures came without a receipt"):
            for state, posted in ((ok, 0), ({"state": "pending", "description": "x"}, 1)):
                with mock.patch.object(u, "current_status", return_value=state), \
                        mock.patch.object(u, "post_status", return_value=True) as post, \
                        mock.patch.dict(os.environ, {"TOKENS": "t", "REPO": "r", "SHA": HEAD}):
                    self.assertEqual(u.main(["look-failed", "--pr", "7", "--reason", reason]), 0)
                self.assertEqual(post.call_count, posted)

    def test_ui_free_paths_get_no_look(self) -> None:
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-hot-verify.yml").read_text())
        plan = next(s["run"] for s in wf["jobs"]["plan"]["steps"] if s.get("id") == "plan")
        stub = r"""
git() {
    case "$1" in
        merge-base|rev-parse) printf '%s\n' "$HEAD_SHA" ;;
        # The refs the plan points at the checkout it already has, and its look for the head's objects (cmux#86858).
        update-ref|cat-file) return 0 ;;
        diff)
            if [[ -n "$TOUCHED" ]]; then printf '%s\0' "$TOUCHED"; fi
            [[ "$FAILURE" != diff ]]
            ;;
        *) return 99 ;;
    esac
}
curl() { echo feed-read; return 1; }
timeout() {
    if [[ "$2" == git ]]; then return 0; fi
    printf '{}\n'
}
python3() {
    case "$1" in
        scripts/cmux-next/hot-verify-ci.py) printf 'eligible=true\nreason=planned\n' ;;
        scripts/ci/ui_proof_verdict.py)
            # A process can print a verdict before failing. The pipeline must check its exit status.
            command python3 "$@"
            [[ "$FAILURE" != classifier ]]
            ;;
        *) command python3 "$@" ;;
    esac
}
"""
        nonvisual = "webviews/scripts/intro-walk.mjs"
        for touched, failure, merged, eligible in (
            (nonvisual, "", False, False),
            ("webviews/src/pane.tsx", "", False, True),
            ("", "", False, True),
            (nonvisual, "diff", False, True),
            (nonvisual, "classifier", False, True),
            (nonvisual, "", True, True),
        ):
            with self.subTest(touched=touched, failure=failure, merged=merged), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "output"
                env = dict(os.environ, BASE_REF="feat-cmux-next", PR="7", HEAD_SHA=HEAD, MERGED=str(merged).lower(),
                           TOUCHED=touched, FAILURE=failure, RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(output),
                           GITHUB_STEP_SUMMARY=str(Path(tmp) / "summary"))
                env.pop("BASH_ENV", None)
                result = subprocess.run(["bash", "-c", stub + plan], cwd=ROOT, env=env,
                                        capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual("feed-read" in result.stdout, eligible)
                self.assertEqual([line for line in output.read_text().splitlines() if line.startswith("eligible=")],
                                 ["eligible=true" if eligible else "eligible=false"])

    def gate(self, status, records=None) -> tuple[str, str]:
        def api(path, token, *a, **k):
            if "/status" in path:
                if isinstance(status, Exception):
                    raise status
                return {"statuses": [status] if status else []}
            return {"body": ""}
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}), \
                mock.patch.object(u, "changed_files", return_value=["webviews/src/a.tsx"]), \
                mock.patch.object(u, "added_files", return_value=[]), \
                mock.patch.object(u, "api", side_effect=api), \
                mock.patch.object(u.proof_record, "pr_comments", return_value=[]), \
                mock.patch.object(u.proof_record, "find", return_value=None):
            return u.gate_now("manaflow-ai/cmux", "7", HEAD, "t", [])

    def test_gate_now_keeps_posted_failure_else_pending(self) -> None:
        desc = u.look_failed(self.CANCELLED, 7)[1]
        self.assertEqual(self.gate({"context": u.STATUS_CONTEXT, "state": "failure", "description": desc}),
                         ("failure", desc))
        self.assertEqual(self.gate(None)[0], "pending")
        self.assertEqual(self.gate(RuntimeError("403"))[0], "pending")

    @staticmethod
    def node(n, state, created, desc="Visual change, no look at this head: cmux-ci hot-verify 1 --look --record"):
        return {"number": n, "headRefOid": f"{n:040d}", "commits": {"nodes": [{"commit": {"status": {"context": (
            {"state": state, "createdAt": created, "description": desc} if state else None)}}}]}}

    def test_stale_pending_is_bounded(self) -> None:
        now = u.dt.datetime(2026, 11, 28, 0, 0, tzinfo=u.dt.timezone.utc)
        prs = [self.node(61289, "PENDING", "2026-11-27T14:12:00Z"),
               self.node(2, "PENDING", "2026-11-27T22:00:00Z"),
               self.node(3, "FAILURE", "2026-11-27T01:00:00Z"),
               self.node(4, None, None),
               self.node(5, "PENDING", "2026-11-27T01:00:00Z", "New visible UI (2 files) ships whole")]
        stale = u.stale_pending(prs, now, 6)
        self.assertEqual([s["pr"] for s in stale], [61289])
        self.assertEqual(stale[0]["sha"], f"{61289:040d}")

    def test_sweep_posts_failure_on_each_stale(self) -> None:
        now = u.dt.datetime(2026, 11, 28, 0, 0, tzinfo=u.dt.timezone.utc)
        posts = []
        prs = [self.node(61289, "PENDING", "2026-11-27T14:12:00Z"), self.node(2, "PENDING", "2026-11-27T23:00:00Z")]
        with mock.patch.object(u, "open_prs", return_value=prs):
            stale = u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: posts.append(a) or True,
                            answered=lambda pr, sha: "", rerun=lambda sha: self.fail("no record, no rerun"), rules_at="")
        self.assertEqual(len(posts), 1)
        state, desc, repo, sha = posts[0][:4]
        self.assertEqual((state, repo, sha), ("failure", "manaflow-ai/cmux", f"{61289:040d}"))
        self.assertTrue(desc.startswith(u.LOOK_FAILED + ": no look result within 6 h"))
        self.assertTrue(stale[0]["posted"])

    def test_sweep_regates_a_pending_whose_look_posted_a_record_after_it(self) -> None:
        # cmux#62379: a passing web-flows record at the head, the gate still pending 12 h on.
        now = u.dt.datetime(2026, 11, 28, 12, 0, tzinfo=u.dt.timezone.utc)
        prs = [self.node(62379, "PENDING", "2026-11-27T21:00:00Z"),  # record after: re-gate, no failure
               self.node(7, "PENDING", "2026-11-28T11:00:00Z"),      # record before the pending: gate read it
               self.node(8, "PENDING", "2026-11-27T20:00:00Z")]      # no record, past 6 h: failure
        records = {62379: "2026-11-27T22:16:00Z", 7: "2026-11-28T10:00:00Z", 8: ""}
        posts, reruns = [], []
        with mock.patch.object(u, "open_prs", return_value=prs):
            out = u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: posts.append(a) or True,
                          answered=lambda pr, sha: records[pr], rerun=lambda sha: reruns.append(sha) or "reran",
                          rules_at="")
        self.assertEqual(reruns, [f"{62379:040d}"])
        self.assertEqual([p[3] for p in posts], [f"{8:040d}"])
        self.assertEqual([(s["pr"], "rerun" in s) for s in out], [(62379, True), (8, False)])

    def test_sweep_regates_a_look_failure_answered_by_a_later_record(self) -> None:
        # cmux#63752: the sweep's failure at 11:25Z, a passing record at 11:37Z, and no gate rerun after it.
        now = u.dt.datetime(2026, 11, 28, 12, 0, tzinfo=u.dt.timezone.utc)
        failed = u.look_failed("no look result within 6 h of the pending post", 63752)[1]
        prs = [self.node(63752, "FAILURE", "2026-11-28T11:25:56Z", failed),  # record after: re-gate
               self.node(7, "FAILURE", "2026-11-28T11:00:00Z", failed),      # record before: the gate read it
               # A record's failure with a newer record: re-gated too since #8536 (cmux#81988).
               self.node(8, "FAILURE", "2026-11-28T11:00:00Z", "UI proof at this head failed: x"),
               self.node(9, "FAILURE", "2026-11-28T11:00:00Z", failed),      # no record: stands
               # No look's failure and no record's: a newer record does not answer it.
               self.node(10, "FAILURE", "2026-11-28T11:00:00Z", "Visual change with no video")]
        records = {63752: "2026-11-28T11:37:05Z", 7: "2026-11-28T10:00:00Z", 8: "2026-11-28T11:30:00Z", 9: "",
                   10: "2026-11-28T11:30:00Z"}
        posts, reruns = [], []
        with mock.patch.object(u, "open_prs", return_value=prs):
            out = u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: posts.append(a) or True,
                          answered=lambda pr, sha: records[pr],
                          rerun=lambda sha, after="": reruns.append((sha, after)) or "reran", rules_at="")
        self.assertEqual(reruns, [(f"{63752:040d}", "2026-11-28T11:37:05Z"), (f"{8:040d}", "2026-11-28T11:30:00Z")])
        self.assertEqual(posts, [])
        self.assertEqual([s["pr"] for s in out], [63752, 8])

    def test_rerun_gate_rest_skips_a_gate_that_already_read_the_record(self) -> None:
        def api(path, token, *a):
            if "workflows/pr-router.yml/runs" in path:
                return {"workflow_runs": [{"id": 1}]}
            if path.endswith("/jobs?per_page=100"):
                return {"jobs": [{"id": 5, "name": u.GATE_JOB, "status": "completed", "conclusion": "failure",
                                  "completed_at": "2026-11-28T11:40:00Z"}]}
            self.fail(f"no rerun expected: {path}")
        with mock.patch.object(u, "api", side_effect=api), \
                mock.patch.object(u.proof_record, "with_tokens", side_effect=lambda f, tokens: f(tokens[0])):
            self.assertIn("already read", u.rerun_gate_rest("r/r", "s", ["t"], "2026-11-28T11:37:05Z"))

    def test_sweep_rejudges_a_pending_posted_before_the_rules_changed(self) -> None:
        # cmux#62573: pending "Visual change, no look" at 16:01Z, FIX_NO_LOOK from 18:26Z passes it; nothing re-judged.
        now = u.dt.datetime(2026, 11, 28, 23, 0, tzinfo=u.dt.timezone.utc)
        prs = [self.node(62573, "PENDING", "2026-11-28T16:01:50Z"),  # older rules: re-judged, no failure
               self.node(7, "PENDING", "2026-11-28T19:00:00Z"),      # current rules, under 6 h: left
               self.node(8, "PENDING", "2026-11-28T10:00:00Z")]      # older, but its gate already re-ran: failure
        reruns, posts, at = [], [], "2026-11-28T18:26:45Z"

        def rerun(sha, after=""):
            reruns.append((sha, after))
            return "gate job 5 already read the record" if sha == f"{8:040d}" else "reran ui proof status (job 9)"
        with mock.patch.object(u, "open_prs", return_value=prs):
            out = u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: posts.append(a) or True,
                          answered=lambda pr, sha: "", rerun=rerun, rules_at=at)
        self.assertEqual(reruns, [(f"{62573:040d}", at), (f"{8:040d}", at)])
        self.assertEqual([p[3] for p in posts], [f"{8:040d}"])
        self.assertEqual([(s["pr"], bool(s.get("rejudged"))) for s in out], [(62573, True), (8, False)])

    def test_sweep_rejudges_at_most_rejudge_max_a_pass(self) -> None:
        now = u.dt.datetime(2026, 11, 28, 19, 0, tzinfo=u.dt.timezone.utc)
        prs = [self.node(n, "PENDING", "2026-11-28T17:00:00Z") for n in range(1, u.REJUDGE_MAX + 6)]
        with mock.patch.object(u, "open_prs", return_value=prs):
            out = u.sweep("manaflow-ai/cmux", ["t"], 6, now=now, post=lambda *a: self.fail("under 6 h"),
                          answered=lambda pr, sha: "", rerun=lambda sha, after="": "reran x")
        self.assertEqual(sum(1 for s in out if s.get("rejudged")), u.REJUDGE_MAX)

    def test_sweep_reads_the_newest_prs_first(self) -> None:
        self.assertIn("orderBy: {field: UPDATED_AT, direction: DESC}", u.SWEEP_QUERY)

    def test_record_at_is_the_newest_trusted_record_at_the_head(self) -> None:
        sha = "a" * 40
        good = {"html_url": "u1", "created_at": "2026-11-27T22:16:00Z", "body": "r"}
        with mock.patch.object(proof_record, "pr_comments", return_value=[good]), \
                mock.patch.object(proof_record, "find", side_effect=lambda c, suite, h, b, can_write=None: (
                    {"_comment": "u1"} if suite == "web-flows" and h == sha else None)):
            self.assertEqual(u.record_at("r/r", 1, sha, "t", []), "2026-11-27T22:16:00Z")
            self.assertEqual(u.record_at("r/r", 1, "b" * 40, "t", []), "")

    def test_open_prs_reads_every_page_newest_updated_first(self) -> None:
        # 4859 open PRs on 2026-11-28: a 10-page cap read 1000 of them, so cmux#63752's pending was never swept.
        pages, queries = 49, []

        def api(path, token, method="GET", body=None):
            queries.append(body)
            n = len(queries)
            return {"data": {"repository": {"pullRequests": {
                "pageInfo": {"hasNextPage": n < pages, "endCursor": f"c{n}"},
                "nodes": [{"number": n * 1000 + i} for i in range(100)]}}}}

        with mock.patch.object(u, "api", side_effect=api):
            nodes = u.open_prs("manaflow-ai/cmux", "t")
        self.assertEqual(len(nodes), pages * 100)
        self.assertEqual(len(queries), pages)
        self.assertIn("orderBy: {field: UPDATED_AT, direction: DESC}", queries[0]["query"])
        self.assertEqual(queries[1]["variables"]["after"], "c1")

    def test_open_prs_stops_at_page_cap_and_says_so(self) -> None:
        def api(path, token, method="GET", body=None):
            return {"data": {"repository": {"pullRequests": {
                "pageInfo": {"hasNextPage": True, "endCursor": "c"}, "nodes": [{"number": 1}]}}}}

        err = io.StringIO()
        with mock.patch.object(u, "api", side_effect=api), contextlib.redirect_stderr(err):
            nodes = u.open_prs("manaflow-ai/cmux", "t", max_pages=3)
        self.assertEqual(len(nodes), 3)
        self.assertIn("page cap 3 reached", err.getvalue())

    def test_post_status_falls_through_a_refused_token_and_says_why(self) -> None:
        calls = []

        def api(path, token, method="GET", body=None):
            calls.append(token)
            if token == "spent":
                raise urllib.error.HTTPError("u", 403, "Forbidden", {}, io.BytesIO(b'{"message":"API rate limit exceeded"}'))
            return {}

        err = io.StringIO()
        with mock.patch.object(u, "api", api), contextlib.redirect_stderr(err), own_sleep(u):
            self.assertTrue(u.post_status("failure", "x", "o/r", "a" * 40, ["spent", "pool"]))
            self.assertEqual(calls, ["spent", "pool"])
            self.assertIn("API rate limit exceeded", err.getvalue())  # the refusal's own words, not only "Forbidden"
            calls.clear()
            self.assertFalse(u.post_status("failure", "x", "o/r", "a" * 40, ["spent"]))

    def test_post_status_drops_a_401_token_names_its_slot_and_waits_out_the_live_ones(self) -> None:
        # 2026-12-01: 2 of 3 tokens answered 401 and the third was rate limited. The 401s are dropped (named, not
        # shown), and the round counts as all-limited, so the post waits the limit out instead of giving up.
        calls = []
        limited = {"n": 0}

        def api(path, token, method="GET", body=None):
            calls.append(token)
            if token.startswith("dead"):
                raise urllib.error.HTTPError("u", 401, "Unauthorized", {}, io.BytesIO(b'{"message":"Bad credentials"}'))
            if limited["n"] < 4:
                limited["n"] += 1
                raise urllib.error.HTTPError("u", 403, "Forbidden", {"x-ratelimit-remaining": "0"},
                                             io.BytesIO(b'{"message":"API rate limit exceeded"}'))
            return {}

        err = io.StringIO()
        with mock.patch.object(u, "api", api), contextlib.redirect_stderr(err), \
                own_sleep(u) as sleep, \
                mock.patch.dict(os.environ, {"TOKEN_NAMES": "CI_POOL_TOKEN_1 CI_POOL_TOKEN_2 github.token"}):
            self.assertTrue(u.post_status("failure", "x", "o/r", "a" * 40, ["dead1", "dead2", "job"]))
        self.assertEqual(calls.count("dead1"), 1)
        self.assertEqual(calls.count("dead2"), 1)
        self.assertIn("CI_POOL_TOKEN_1 answered 401", err.getvalue())
        self.assertIn("CI_POOL_TOKEN_2 answered 401", err.getvalue())
        self.assertNotIn("dead1", err.getvalue())
        self.assertIn(60, [c.args[0] for c in sleep.call_args_list])  # waited the limit out, not a 5 s retry

    def test_post_status_with_every_token_401_gives_up_at_once(self) -> None:
        def api(path, token, method="GET", body=None):
            raise urllib.error.HTTPError("u", 401, "Unauthorized", {}, io.BytesIO(b"{}"))

        with mock.patch.object(u, "api", api), contextlib.redirect_stderr(io.StringIO()), \
                own_sleep(u) as sleep:
            self.assertFalse(u.post_status("failure", "x", "o/r", "a" * 40, ["a", "b"]))
        sleep.assert_not_called()

    def test_post_record_falls_through_a_refused_token(self) -> None:
        calls = []

        def api(path, token, method="GET", body=None):
            calls.append((path, token, method))
            if token == "pool":
                raise urllib.error.HTTPError("u", 403, "Forbidden", {},
                                             io.BytesIO(b'{"message":"Resource not accessible by integration"}'))
            return {}

        with mock.patch.object(u, "api", api), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(u.post_record("o/r", 7, "rec", ["pool", "bot"]), (True, "", None))
            self.assertEqual(calls, [("repos/o/r/issues/7/comments", "pool", "POST"),
                                     ("repos/o/r/issues/7/comments", "bot", "POST")])
            ok, why, _ = u.post_record("o/r", 7, "rec", ["pool"])
            self.assertFalse(ok)
            self.assertIn("Resource not accessible by integration", why)

    def test_refused_record_post_is_a_pending_the_sweep_reposts(self) -> None:
        # The CI copy (cmux-infra) now leaves a refused post pending with a warning: the proof was built, GitHub only
        # refused the comment, and the sweep reposts it (POST_REFUSED).
        posts = []
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / "proof-record.md"
            f.write_text("rec")
            env = {"REPO": "o/r", "SHA": HEAD, "POST_TOKENS": "pool", "TOKENS": "gh"}
            out = io.StringIO()
            with mock.patch.dict(os.environ, env), \
                    mock.patch.object(u, "post_record", return_value=(False, "HTTPError: addComment refused", None)), \
                    mock.patch.object(u, "current_status", return_value=None), \
                    mock.patch.object(u, "post_status", lambda *a: posts.append(a) or True), \
                    contextlib.redirect_stdout(out):
                rc = u.main(["post-record", "--file", str(f), "--pr", "7"])
        self.assertEqual(rc, 0)
        self.assertIn("::warning title=cmux/ui-proof::" + u.POST_REFUSED, out.getvalue())
        state, desc, repo, sha, tokens = posts[0][:5]
        self.assertEqual((state, repo, sha, tokens), ("pending", "o/r", HEAD, ["gh"]))
        self.assertTrue(desc.startswith(u.POST_REFUSED + ": HTTPError"))
        self.assertIn("the sweep reposts after", desc)

    def test_workflow_posts_the_record_on_trusted_apps_in_turn(self) -> None:
        import yaml
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-hot-verify.yml").read_text())
        step = next(s for s in wf["jobs"]["publish"]["steps"] if s.get("name") == "Post the proof record")
        # 2026-11-28, cmux#62400: the pool's token alone (pull_requests: read) was refused, and nothing said so.
        posters = [match.group(0) for match in gh_expressions.EXPRESSION.finditer(step["env"]["POST_TOKENS"])]
        # The first poster is a cmux-bot App token minted with issues: write (the record is an issue comment), by
        # step id rather than one pinned name: cmux#65745 moved it to its own step and this test kept the old id.
        first = re.fullmatch(r"\$\{\{ steps\.([\w-]+)\.outputs\.token \}\}", posters[0])
        self.assertIsNotNone(first, posters[0])
        steps = wf["jobs"]["publish"]["steps"]
        minted = next((s for s in steps if s.get("id") == first.group(1)), None)
        self.assertIsNotNone(minted, f"no step {first.group(1)} in the publish job")
        self.assertIn("create-github-app-token", minted["uses"])
        self.assertEqual(minted["with"]["app-id"], "${{ vars.CMUX_BOT_APP_ID }}")
        self.assertEqual(minted["with"].get("permission-issues"), "write")
        self.assertLess(steps.index(minted), steps.index(step))
        self.assertGreater(len(posters), 1)
        self.assertNotIn("github.token", step["env"]["POST_TOKENS"])  # github-actions[bot]: the gate does not trust it
        self.assertIn("ui_proof_verdict.py post-record", step["run"])
        self.assertNotIn("gh pr comment", step["run"])
        self.assertIn("pipefail", step["run"])

    def test_workflows_post_it(self) -> None:
        import yaml
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-hot-verify.yml").read_text())
        job = wf["jobs"]["publish"]
        self.assertEqual(job["permissions"].get("statuses"), "write")
        step = next(s for s in job["steps"] if s.get("name") == "Post cmux/ui-proof for a look that could not run")
        self.assertIn("always()", step["if"])
        for out in ("tar == 'false'", "again == 'true'", "needs_build == 'true'"):
            self.assertIn(out, step["if"])
        self.assertIn("ui_proof_verdict.py look-failed", step["run"])
        # 2026-11-28: github.token alone was refused (403) on every failure post, so the status stayed pending for
        # the sweep's 6 h; the pool's secrets must follow it, as the sweep's do.
        toks = step["env"]["TOKENS"]
        self.assertTrue(toks.startswith("${{ github.token }}"))
        self.assertIn("${{ secrets.CI_POOL_TOKEN_1 }}", toks)
        self.assertIn("${{ secrets.CI_POOL_TOKEN_2 }}", toks)
        self.assertIn("ui_proof_verdict.py", "\n".join(
            s.get("with", {}).get("sparse-checkout", "") for s in job["steps"]) + str(job))
        sw = yaml.safe_load((ROOT / ".github/workflows/ui-proof-stale-sweep.yml").read_text())
        self.assertIn("schedule", sw[True])
        sj = sw["jobs"]["sweep"]
        self.assertEqual(sj["permissions"].get("statuses"), "write")
        self.assertIn("ui_proof_verdict.py sweep", sj["steps"][-1]["run"])

    def test_nothing_to_look_at_is_terminal_and_does_not_publish_empty_proof(self) -> None:
        import yaml
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-hot-verify.yml").read_text())
        steps = wf["jobs"]["publish"]["steps"]
        stage = next(s for s in steps if s.get("name") == "Unpack and stage")
        self.assertIn('echo "needs_build=false" >> "$GITHUB_OUTPUT"', stage["run"])
        for step in steps:
            if step.get("name") in {"Is the gallery advisory also on this head", "Install ffmpeg",
                                     "Check, upload and comment", "Mint the proof record's posting token",
                                     "Post the proof record"}:
                self.assertIn("steps.stage.outputs.nothing != 'true'", step["if"], step["name"])
        failed = next(s for s in steps if s.get("name") == "Post cmux/ui-proof for a look that could not run")
        self.assertNotIn("steps.stage.outputs.nothing == 'true'", failed["if"])



class LookHintTest(unittest.TestCase):
    """The hint an agent is told to run for a waiting look must parse as written: `hot-verify.py look --pr N --record`
    exits 2 (--source, --app, --out are required); `cmux-ci hot-verify N --look --record` works from any host."""

    WORKS = "cmux-ci hot-verify {pr} --look --record"

    def test_every_look_hint_names_a_command_that_parses(self) -> None:
        for rel in ("scripts/ci/ui_proof_verdict.py", "scripts/ci/pr_router.py", "scripts/ci/base_red_excuse.py"):
            text = (ROOT / rel).read_text()
            self.assertNotRegex(text, r"hot-verify\.py look --pr", f"{rel} hints a look command that exits 2")
        self.assertEqual(u.LOOK_CMD, self.WORKS)

    def test_pending_and_failed_descriptions_name_the_working_command(self) -> None:
        self.assertIn(self.WORKS.format(pr=7), u.look_failed("cancelled", 7)[1])
        state, desc = u.verdict("app", "", {}, [], 7)
        self.assertEqual(state, "pending")
        self.assertIn(self.WORKS.format(pr=7), desc)
        self.assertNotIn("hot-verify.py", desc)


class BaseMergeCarryTest(unittest.TestCase):
    """cmux#46235: a look at 0bbdc46b, the train's base merges to cca4e6ce and 4abda3b6, and each head waited 2 h for
    a new look."""
    OLD, MID, NEW, B1, B2 = ("1" * 40, "2" * 40, "3" * 40, "c" * 40, "d" * 40)
    FILES = ["webviews/src/a.tsx", "README.md"]

    def carry(self, chain, blobs=None, files=None, patches=None):
        """CHAIN: sha -> parents. BLOBS: ref -> {path: blob} (default: the same blobs at every ref). PATCHES:
        "BASE...REF" -> {path: patch} (absent: the compare reads no files)."""
        blobs, patches = blobs or {}, patches or {}

        def call(path, token):
            if "/compare/" in path:
                files_ = patches.get(path.split("/compare/", 1)[1], {})
                return {"files": [{"filename": f, **({} if v is None else {"patch": v})} for f, v in files_.items()]}
            if "/git/commits/" in path:
                sha = path.rsplit("/", 1)[1]
                return {"parents": [{"sha": p} for p in chain.get(sha, [])]}
            d, ref = path.split("/contents/", 1)[1].split("?ref=")
            have = blobs.get(ref, {"webviews/src/a.tsx": "x", "README.md": "y"})
            return [{"path": p, "sha": v} for p, v in have.items() if p.rpartition("/")[0] == urllib.parse.unquote(d)]
        return u.base_merge_carry("o/r", self.OLD, self.NEW, files or self.FILES, "t", call)

    def test_one_base_merge_carries(self) -> None:
        self.assertEqual(self.carry({self.NEW: [self.OLD, self.B1]}), "")

    def test_two_base_merges_carry(self) -> None:
        self.assertEqual(self.carry({self.NEW: [self.MID, self.B2], self.MID: [self.OLD, self.B1]}), "")

    def test_a_push_of_its_own_does_not_carry(self) -> None:
        self.assertIn("not a merge", self.carry({self.NEW: [self.OLD]}))
        self.assertIn("not a merge", self.carry({self.NEW: [self.MID, self.B1], self.MID: [self.OLD]}))

    def test_a_changed_pr_file_does_not_carry(self) -> None:
        moved = {self.NEW: {"webviews/src/a.tsx": "z", "README.md": "y"}}
        self.assertIn("webviews/src/a.tsx", self.carry({self.NEW: [self.OLD, self.B1]}, moved))
        gone = {self.OLD: {"README.md": "y"}}  # added by the merge resolution: absent at the look
        self.assertIn("differ", self.carry({self.NEW: [self.OLD, self.B1]}, gone))

    # cmux#65423, 2026-11-29: looked at 76b57638; the train merged feat-cmux-next (#65784 rewrote ComputerIcon in
    # ComposerContext.tsx, a file the PR also edits) into 95a67abc. Its own diff stayed byte-identical (git patch-id
    # equal for all 7 files), but the blob moved and the gate said "the PR's own files differ" and waited for a new look.
    OWN = "@@ -40,6 +40,7 @@ function BranchChip() {\n   const x = 1;\n+  return <BranchGlyph />;\n }\n"
    OWN_SHIFTED = "@@ -44,6 +44,7 @@ function BranchChip() {\n   const x = 1;\n+  return <BranchGlyph />;\n }\n"

    def base_rewrote_the_file(self, old_patch, new_patch):
        moved = {self.NEW: {"webviews/src/a.tsx": "z", "README.md": "y"}}
        patches = {f"{self.B1}...{self.OLD}": {"webviews/src/a.tsx": old_patch},
                   f"{self.B1}...{self.NEW}": {"webviews/src/a.tsx": new_patch}}
        return self.carry({self.NEW: [self.OLD, self.B1]}, moved, patches=patches)

    def test_a_base_edit_to_a_pr_file_carries_when_its_own_patch_is_unchanged(self) -> None:
        # before: "the PR's own files differ from 111111111111: webviews/src/a.tsx"; after: carries
        self.assertEqual(self.base_rewrote_the_file(self.OWN, self.OWN_SHIFTED), "")

    def test_a_changed_own_hunk_does_not_carry(self) -> None:
        resolved = self.OWN_SHIFTED.replace("<BranchGlyph />", "<BranchGlyph small />")  # a conflict resolution
        self.assertIn("own changes differ", self.base_rewrote_the_file(self.OWN, resolved))
        self.assertIn("own changes differ", self.base_rewrote_the_file(None, None))  # no patch text: unread

    def test_two_merges_read_the_first_and_last_merged_base(self) -> None:
        moved = {self.NEW: {"webviews/src/a.tsx": "z", "README.md": "y"}}
        patches = {f"{self.B1}...{self.OLD}": {"webviews/src/a.tsx": self.OWN},
                   f"{self.B2}...{self.NEW}": {"webviews/src/a.tsx": self.OWN_SHIFTED}}
        chain = {self.NEW: [self.MID, self.B2], self.MID: [self.OLD, self.B1]}
        self.assertEqual(self.carry(chain, moved, patches=patches), "")

    def test_seven_base_merges_carry(self) -> None:
        # cmux#39685: a look at e6768a42, then 7 base merges (the train and cmux-bot, 11 h); the old cap of 6 refused it
        shas = [self.OLD] + [f"{i:040x}" for i in range(1, 7)] + [self.NEW]
        chain = {shas[i + 1]: [shas[i], f"{0xb0 + i:040x}"] for i in range(7)}
        self.assertEqual(self.carry(chain), "")

    def test_caps_and_unread_carry_nothing(self) -> None:
        far = {self.NEW: [self.MID, self.B1], self.MID: [self.MID, self.B2]}  # never reaches OLD
        self.assertIn("within", self.carry(far))
        self.assertIn("directories", self.carry({self.NEW: [self.OLD, self.B1]},
                                                files=[f"d{i}/f" for i in range(u.CARRY_MAX_DIRS + 1)]))
        self.assertIn("unread", u.base_merge_carry("o/r", self.OLD, self.NEW, [], "t", lambda *a: {}))

    def gate(self, carry_why: str) -> tuple[str, str]:
        rec = record(suite="web-flows", head=self.OLD)
        comment = {"body": f"<!-- {proof_record.KIND} web-flows {self.OLD} -->", "html_url": "u"}

        def find(comments, suite, sha, *a):
            return rec if (sha == self.OLD and suite == "web-flows") else None

        def api(path, token, *a, **k):
            return {"statuses": []} if "/status" in path else {"body": ""}
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}), \
                mock.patch.object(u, "changed_files", return_value=self.FILES), \
                mock.patch.object(u, "added_files", return_value=[]), \
                mock.patch.object(u, "api", side_effect=api), \
                mock.patch.object(u, "base_merge_carry", return_value=carry_why), \
                mock.patch.object(u.proof_record, "writer_check", return_value=lambda login: True), \
                mock.patch.object(u.proof_record, "pr_comments", return_value=[comment]), \
                mock.patch.object(u.proof_record, "find", side_effect=find), \
                contextlib.redirect_stderr(io.StringIO()):
            return u.gate_now("manaflow-ai/cmux", "7", self.NEW, "t", [])

    def test_gate_carries_an_older_heads_look(self) -> None:
        state, desc = self.gate("")
        self.assertEqual(state, "success")
        self.assertIn(f"carried from {self.OLD[:12]} (base merges only)", desc)

    def test_gate_without_a_carry_still_waits(self) -> None:
        state, desc = self.gate("x is not a merge commit")
        self.assertEqual(state, "pending")
        self.assertTrue(desc.startswith(u.NO_LOOK))


def math_proof_payload(assertions=None, *, passed=True, checked=None, failed=None, schema_version=1,
                       runner="warm-web-daemon", renders=None) -> dict:
    if assertions is None:
        assertions = [
            {"name": "plus_button_hover_shift", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "pt", "passed": True},
            {"name": "scroll_drift", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "px", "passed": True},
            {"name": "cls", "op": "==", "actual": 0.0, "expected": 0.0, "passed": True},
            {"name": "contrast", "op": ">=", "actual": 7.1, "expected": 4.5, "passed": True},
        ]
    if checked is None:
        checked = len(assertions)
    if failed is None:
        failed = sum(1 for a in assertions if isinstance(a, dict) and a.get("passed") is False)
    payload = {
        "schema_version": schema_version,
        "runner": runner,
        "passed": passed,
        "checked": checked,
        "failed": failed,
        "assertions": assertions,
    }
    if renders is not None:
        payload["renders"] = renders
    return payload


def math_record(*, suite="math-proof", verdict="pass", mp=None, captures=None, head=HEAD,
                push_to_proof_s=14, video=False, diffed=False, runs=None) -> dict:
    rec = {
        "kind": proof_record.KIND,
        "version": 1,
        "suite": suite,
        "repo": "o/r",
        "pr": 7,
        "head_sha": head,
        "selection": {"flows": []},
        "runs": runs if runs is not None else [{"name": suite, "result": "pass" if verdict == "pass" else "fail"}],
        "captures": [] if captures is None else captures,
        "visual": {"screens": len(captures or []), "baselined": 0, "changed": 0, "video": video, "diffed": diffed},
        "verdict": verdict,
        "timing": {"push_to_proof_s": push_to_proof_s},
        "tool": "scripts/cmux-next/ui_proof_math.py",
    }
    if mp is not None:
        rec["math_proof"] = mp
    return rec


class MathProofTest(unittest.TestCase):
    def test_passing_math_proof_passes_without_video_for_fix_perf_refactor(self) -> None:
        rec = math_record(mp=math_proof_payload())
        for need in ("web", "app"):
            for title in ("fix(sidebar): 0.0pt hover shift", "perf(editor): -87% keystroke latency",
                          "refactor(theme): bootstrap ordering", ""):
                with self.subTest(need=need, title=title):
                    state, desc = u.verdict(need, "", {"math-proof": rec}, [], 7, title=title)
                    self.assertEqual(state, "success")
                    self.assertTrue(desc.startswith("math-proof at this head: 4/4 invariants passed ("))
                    self.assertIn("plus_button_hover_shift=0.0pt", desc)
                    self.assertIn("14s push to proof", desc)
                    self.assertLessEqual(len(desc), 140)
                    self.assertEqual(u.classify_merge({"state": state, "description": desc})[0], "proved")

    def test_passing_visual_suite_with_math_proof_passes_without_video(self) -> None:
        web_rec = math_record(suite="web-flows", mp=math_proof_payload())
        state, desc = u.verdict("web", "", {"web-flows": web_rec}, [], 7, title="perf(web): zero diff")
        self.assertEqual(state, "success")
        self.assertTrue(desc.startswith("web-flows at this head: 4/4 invariants passed"))
        # A web-flows record still does not prove Swift (need="app").
        self.assertEqual(u.verdict("app", "", {"web-flows": web_rec}, [], 7)[0], "pending")
        mac_rec = math_record(suite="mac-flows", mp=math_proof_payload())
        self.assertEqual(u.verdict("app", "", {"mac-flows": mac_rec}, [], 7)[0], "success")

    def test_failing_math_assertion_fails_and_names_assertion(self) -> None:
        bad_mp = math_proof_payload(
            assertions=[
                {"name": "plus_button_hover_shift", "op": "<=", "actual": 2.5, "expected": 0.0, "unit": "pt",
                 "passed": False},
                {"name": "cls", "op": "==", "actual": 0.0, "expected": 0.0, "passed": True},
            ],
            passed=False,
        )
        rec = math_record(verdict="fail", mp=bad_mp)
        state, desc = u.verdict("web", "", {"math-proof": rec}, [], 7, title="fix: hover")
        self.assertEqual(state, "failure")
        self.assertTrue(desc.startswith("UI proof failed: "))
        self.assertIn("plus_button_hover_shift (2.5pt, expected <= 0.0pt)", desc)
        self.assertLessEqual(len(desc), 140)
        # Even on a fix PR with a body video, a failed math proof fails.
        clip = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        self.assertEqual(u.verdict("web", clip, {"math-proof": rec}, [], 7, title="fix: hover")[0], "failure")
        # Beside an undiffed visual record (no diffed look), the failed math proof still fails.
        undiffed = record(suite="web-flows", diffed=False)
        self.assertEqual(u.verdict("web", "", {"math-proof": rec, "web-flows": undiffed}, [], 7)[0], "failure")
        # If a passing diffed visual look with video exists at the same head, that look still passes.
        good_look = record(suite="web-flows", diffed=True, video=True)
        self.assertEqual(u.verdict("web", "", {"math-proof": rec, "web-flows": good_look}, [], 7)[0], "success")
        # Failure description matches ANSWERABLE_FAILURES so sweep re-gates on a newer record.
        self.assertTrue(desc.startswith(u.ANSWERABLE_FAILURES))

    def test_empty_malformed_and_inconsistent_math_proof_rejected(self) -> None:
        cases = [
            ("missing payload", math_record(mp=None)),
            ("empty dict", math_record(mp={})),
            ("zero checked empty assertions", math_record(mp={"schema_version": 1, "passed": True, "checked": 0,
                                                              "failed": 0, "assertions": []})),
            ("passed false", math_record(mp=math_proof_payload(passed=False))),
            ("checked count mismatch", math_record(mp=math_proof_payload(checked=5))),
            ("failed count nonzero", math_record(mp=math_proof_payload(failed=1))),
            ("bool checked", math_record(mp=math_proof_payload(
                assertions=[{"name": "a", "passed": True}], checked=True, failed=0))),
            ("bool failed", math_record(mp=math_proof_payload(
                assertions=[{"name": "a", "passed": True}], checked=1, failed=False))),
            ("bad schema version", math_record(mp=math_proof_payload(schema_version=2))),
            ("missing assertion name", math_record(mp=math_proof_payload(
                assertions=[{"name": "   ", "passed": True}]))),
            ("non-bool assertion passed", math_record(mp=math_proof_payload(
                assertions=[{"name": "cls", "passed": "true"}]))),
            ("partial failure claiming passed", math_record(mp=math_proof_payload(
                assertions=[
                    {"name": "cls", "op": "==", "actual": 0.0, "expected": 0.0, "passed": True},
                    {"name": "scroll_drift", "op": "<=", "actual": 3.0, "expected": 0.0, "unit": "px",
                     "passed": False},
                ], passed=True, checked=2, failed=0))),
            ("duplicate light/dark capture", math_record(
                mp=math_proof_payload(),
                captures=[
                    {"name": "after/light.png", "sha256": "same", "verdict": "changed"},
                    {"name": "after/dark.png", "sha256": "same", "verdict": "changed"},
                ])),
            ("load failure in run note", math_record(
                mp=math_proof_payload(),
                runs=[{"name": "math-proof", "result": "pass", "note": "Failed to resolve import ./broken"}])),
        ]
        for label, rec in cases:
            with self.subTest(label=label):
                self.assertTrue(u.math_proof_failures(rec), label)
                state, desc = u.verdict("web", "", {"math-proof": rec}, [], 7)
                self.assertEqual(state, "failure", (label, desc))

    def test_added_ui_still_requires_visual_captures_and_video(self) -> None:
        clip = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        new_ui = ["webviews/src/NewPanel.tsx"]
        # No captures/renders -> pending requiring MIN_GALLERY+ captures.
        bare = math_record(mp=math_proof_payload())
        state, desc = u.verdict("web", "", {"math-proof": bare}, new_ui, 7)
        self.assertEqual(state, "pending")
        self.assertIn(f"{u.MIN_GALLERY}+ gallery captures", desc)
        # Fewer than MIN_GALLERY renders -> still pending.
        two_renders = math_record(mp=math_proof_payload(renders=[
            {"name": "s1", "path": "s1.png", "width": 560, "height": 134},
            {"name": "s2", "path": "s2.png", "width": 560, "height": 134},
        ]))
        self.assertEqual(u.verdict("web", clip, {"math-proof": two_renders}, new_ui, 7)[0], "pending")
        # 3+ valid renders without video -> fails NO_VIDEO.
        three_renders = math_record(mp=math_proof_payload(renders=[
            {"name": f"s{i}", "path": f"s{i}.png", "width": 560, "height": 134} for i in range(3)
        ]))
        state, desc = u.verdict("web", "", {"math-proof": three_renders}, new_ui, 7)
        self.assertEqual(state, "failure")
        self.assertTrue(desc.startswith(u.NO_VIDEO))
        # 3+ valid renders + video -> passes.
        self.assertEqual(u.verdict("web", clip, {"math-proof": three_renders}, new_ui, 7)[0], "success")
        # Visible-UI: none escape hatch allows math-proof alone.
        self.assertEqual(u.verdict("web", "Visible-UI: none (helper)", {"math-proof": bare}, new_ui, 7)[0], "success")
        # Passing diffed visual look (3+ captures + video) beside bare math-proof passes.
        full_look = record(suite="web-flows", captures=4, diffed=True, video=True)
        self.assertEqual(u.verdict("web", "", {"math-proof": bare, "web-flows": full_look}, new_ui, 7)[0], "success")

    def test_math_proof_infra_error_stays_pending(self) -> None:
        infra = math_record(
            verdict="fail", mp=None,
            runs=[{"name": "math-proof", "result": "error", "reason": "infra: controller down"}],
        )
        state, desc = u.verdict("web", "", {"math-proof": infra}, [], 7)
        self.assertEqual(state, "pending")
        self.assertTrue(desc.startswith(u.LOOK_INFRA))

    def test_long_assertion_list_truncates_cleanly_within_140_chars(self) -> None:
        assertions = [{"name": f"invariant_metric_number_{i}", "op": "<=", "actual": 0.0, "expected": 0.0,
                       "unit": "px", "passed": True} for i in range(12)]
        rec = math_record(mp=math_proof_payload(assertions=assertions), push_to_proof_s=19)
        state, desc = u.verdict("web", "", {"math-proof": rec}, [], 7)
        self.assertEqual(state, "success")
        self.assertLessEqual(len(desc), 140)
        self.assertIn("12/12 invariants passed", desc)
        self.assertIn("...", desc)
        self.assertIn("19s push to proof", desc)

    def test_build_record_summary_and_round_trip_for_math_proof(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "math-proof.json").write_text(json.dumps(math_proof_payload()))
            rec = u.build_record(out, repo="o/r", pr=7, head=HEAD, suite="math-proof", pushed_at=100, now=114)
            self.assertEqual(rec["suite"], "math-proof")
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(proof_record.problems(rec), [])
            md = u.summary(rec)
            self.assertIn("**UI proof** (math-proof)", md)
            self.assertIn("4/4 invariants passed", md)
            self.assertIn("| `plus_button_hover_shift` | `0.0pt` | `<= 0.0pt` | pass |", md)
            body = proof_record.render(rec, md)
            comment = {"author_association": "MEMBER", "body": body, "created_at": "2026-12-21T10:00:00Z",
                       "html_url": "u"}
            found = proof_record.find([comment], "math-proof", HEAD)
            self.assertIsNotNone(found)
            state, desc = u.verdict("web", "", {"math-proof": found}, [], 7)
            self.assertEqual(state, "success")
            self.assertIn("4/4 invariants passed", desc)

            # Failing math-proof.json records a fail verdict and names the failed assertion in summary.
            bad = math_proof_payload(
                assertions=[{"name": "hover_shift", "op": "<=", "actual": 1.2, "expected": 0.0, "unit": "pt",
                             "passed": False}],
                passed=False,
            )
            (out / "math-proof.json").write_text(json.dumps(bad))
            fail_rec = u.build_record(out, repo="o/r", pr=7, head=HEAD, suite="math-proof")
            self.assertEqual(fail_rec["verdict"], "fail")
            fail_md = u.summary(fail_rec)
            self.assertIn("fail: hover_shift (1.2pt, expected <= 0.0pt)", fail_md)
            self.assertIn("| `hover_shift` | `1.2pt` | `<= 0.0pt` | fail |", fail_md)

    def test_record_at_and_base_merge_carry_recognize_math_proof(self) -> None:
        rec = math_record(mp=math_proof_payload())
        body = proof_record.render(rec, u.summary(rec))
        comment = {"author_association": "MEMBER", "body": body, "created_at": "2026-12-21T10:00:00Z", "html_url": "u"}
        with mock.patch.object(proof_record, "pr_comments", return_value=[comment]),                 mock.patch.object(proof_record, "writer_check", return_value=lambda login: True):
            self.assertEqual(u.record_at("o/r", 7, HEAD, "t", []), "2026-12-21T10:00:00Z")
        old_sha, new_sha = "1" * 40, "2" * 40
        old_rec = math_record(mp=math_proof_payload(), head=old_sha)
        old_comment = {"author_association": "MEMBER", "body": proof_record.render(old_rec, u.summary(old_rec)),
                       "created_at": "2026-12-21T10:00:00Z", "html_url": "u"}

        def api(path, token, *a, **k):
            return {"statuses": []} if "/status" in path else {"body": "", "title": "perf: fast"}

        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}),                 mock.patch.object(u, "changed_files", return_value=["webviews/src/chat/Composer.tsx"]),                 mock.patch.object(u, "added_files", return_value=[]),                 mock.patch.object(u, "api", side_effect=api),                 mock.patch.object(u, "base_merge_carry", return_value=""),                 mock.patch.object(u.proof_record, "writer_check", return_value=lambda login: True),                 mock.patch.object(u.proof_record, "pr_comments", return_value=[old_comment]),                 contextlib.redirect_stderr(io.StringIO()):
            state, desc = u.gate_now("manaflow-ai/cmux", "7", new_sha, "t", [])
        self.assertEqual(state, "success")
        self.assertIn(f"math-proof carried from {old_sha[:12]} (base merges only)", desc)

def _available_cpus():
    import os as _os
    from pathlib import Path as _Path
    try:
        cpus = len(_os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = _os.cpu_count() or 1
    try:
        raw = _Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(_Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(_Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_unit(item):
    cls_name, method_names = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(m) for m in method_names])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(grouped_classes=(), priority_classes=()):
    import multiprocessing as _mp
    import time as _time
    t0 = _time.monotonic()
    loader = unittest.defaultTestLoader
    grouped_set = set(grouped_classes)
    prio_rank = {c: i for i, c in enumerate(priority_classes)}
    units = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            methods = list(loader.getTestCaseNames(obj))
            if not methods:
                continue
            if obj.__name__ in grouped_set:
                units.append((prio_rank.get(obj.__name__, 999), obj.__name__, tuple(methods)))
            else:
                for m in methods:
                    units.append((prio_rank.get(obj.__name__, 999), obj.__name__, (m,)))
    units.sort(key=lambda row: (row[0], row[1], row[2]))
    work = [(cls_name, methods) for _, cls_name, methods in units]
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0
    ctx = _mp.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        outcomes = list(pool.imap_unordered(_run_one_parallel_unit, work, chunksize=1))
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite unit tests
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite unit tests
    total_run = sum(r[0] for r in outcomes)
    all_failures = [x for r in outcomes for x in r[1]]
    all_errors = [x for r in outcomes for x in r[2]]
    total_skipped = sum(r[3] for r in outcomes)
    total_xfail = sum(r[4] for r in outcomes)
    total_xpass = sum(r[5] for r in outcomes)
    elapsed = _time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    import multiprocessing as _mp, os as _os, threading as _th
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and _os.environ.get("TEST_CI_UI_PROOF_VERDICT_SERIAL") != "1"
        and _available_cpus() > 1
        and _th.active_count() == 1
        and not _mp.current_process().daemon
        and "fork" in _mp.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(grouped_classes=('RouterTest',), priority_classes=('LookFailedTest', 'ModuleGraphTest', 'RouterTest', 'InfraLookTest')))
    unittest.main()
