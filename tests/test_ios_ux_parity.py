#!/usr/bin/env python3
"""scripts/ci/ios_ux_parity.py: the UX parity gate's verdict (rule 8, cmux-next-ios/docs/infinite-lists.md).

Small generated PNGs stand in for the parity suite's stills, laid out the way `xcresulttool export attachments`
writes them (manifest.json plus UUID-named files) or as plain files. Standard library only, no build.
Run: python3 tests/test_ios_ux_parity.py
"""

from __future__ import annotations

import importlib.util
import json
import plistlib
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "ios_ux_parity.py"
SIM = ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh"
SUITE = ROOT / "cmux-next-ios" / "UITests" / "WorkspacesParityUITests.swift"


def load():
    sys.path.insert(0, str(SCRIPT.parent))
    spec = importlib.util.spec_from_file_location("ios_ux_parity", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


parity = load()

W, H = 30, 60
WHITE = (255, 255, 255, 255)


def png(pixels: list[list[tuple[int, int, int, int]]]) -> bytes:
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + bytes(v for px in row for v in px) for row in pixels)
    header = struct.pack(">IIBBBBB", len(pixels[0]), len(pixels), 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def screen(paint: dict[tuple[int, int], tuple[int, int, int, int]] | None = None) -> bytes:
    rows = [[WHITE] * W for _ in range(H)]
    for (x, y), px in (paint or {}).items():
        rows[y][x] = px
    return png(rows)


def block(x0: int, y0: int, x1: int, y1: int, px=(0, 0, 0, 255)) -> dict:
    return {(x, y): px for x in range(x0, x1) for y in range(y0, y1)}


def write_run(directory: Path, stills: dict[str, bytes], manifest: bool = False) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    if not manifest:
        for name, data in stills.items():
            (directory / f"{name}.png").write_bytes(data)
        return
    attachments = []
    for i, (name, data) in enumerate(stills.items()):
        exported = f"{i:08X}-0000-0000-0000-000000000000.png"
        (directory / exported).write_bytes(data)
        attachments.append({"exportedFileName": exported, "suggestedHumanReadableName": f"{name}_0_{exported}",
                            "timestamp": 100 + i})
    (directory / "manifest.json").write_text(json.dumps([{"testIdentifier": "T/t", "attachments": attachments}]))


def name(state: str, look: str = "light", group: str = "g") -> str:
    return f"uistate~~{group}~~{state}~~{look}"


class ParityTests(unittest.TestCase):
    def run_parity(self, base: dict[str, bytes], head: dict[str, bytes], *extra: str, manifest: bool = False):
        tmp = Path(tempfile.mkdtemp())
        write_run(tmp / "base", base, manifest)
        write_run(tmp / "head", head, manifest)
        code = parity.main(["--base", str(tmp / "base"), "--head", str(tmp / "head"), "--out", str(tmp / "out"),
                            "--mask-top-pt", "2", *extra])
        verdict = json.loads((tmp / "out" / "verdict.json").read_text()) if (tmp / "out" / "verdict.json").exists() else None
        return code, verdict, tmp / "out"

    def test_identical_states_pass_and_keep_their_files(self):
        stills = {name("top"): screen(block(5, 10, 20, 20)), name("top", "dark"): screen()}
        code, verdict, out = self.run_parity(stills, stills, manifest=True)
        self.assertEqual(code, 0)
        self.assertTrue(verdict["pass"])
        self.assertEqual([(s["state"], s["look"], s["verdict"]) for s in verdict["states"]],
                         [("top", "dark", "PASS"), ("top", "light", "PASS")])
        for suffix in ("before", "after", "diff"):
            self.assertTrue((out / f"top-light-{suffix}.png").is_file(), suffix)
        self.assertIn("**PASS**: 2 of 2", (out / "REPORT.md").read_text())

    def test_a_moved_row_fails_with_where_it_changed(self):
        base = {name("middle"): screen(block(0, 20, W, 26))}
        head = {name("middle"): screen(block(0, 24, W, 30))}  # the row moved down 4 px
        code, verdict, out = self.run_parity(base, head)
        self.assertEqual(code, 1)
        state = verdict["states"][0]
        self.assertEqual(state["verdict"], "FAIL")
        self.assertEqual(state["differing"], 8 * W)
        # Scale 3 for an unknown width: rows 20-23 and 26-29 differ.
        self.assertEqual(state["box_pt"], [0.0, round(20 / 3, 1), 10.0, round(10 / 3, 1)])
        self.assertEqual(len(state["bands_pt"]), 1)
        diff = parity.gate.read_png((out / "middle-light-diff.png").read_bytes())
        row = parity.gate._rgba(parity.gate._rows(diff)[21], diff)
        self.assertEqual(row[0:4], parity.MAGENTA)
        self.assertIn("**FAIL**", (out / "REPORT.md").read_text())

    def test_noise_under_the_tolerance_and_a_tiny_change_pass(self):
        base = {name("top"): screen(block(0, 30, W, 40, (100, 100, 100, 255)))}
        # Every pixel of the block off by 10 (antialiasing), plus 4 real pixels (0.25% of the 1620 pixels the 2 pt status-bar mask leaves).
        head = {name("top"): screen({**block(0, 30, W, 40, (110, 92, 100, 255)), **block(0, 50, 4, 51)})}
        code, verdict, _ = self.run_parity(base, head)
        self.assertEqual(code, 0, verdict)
        self.assertEqual(verdict["states"][0]["differing"], 4)

    def test_the_status_bar_is_masked(self):
        base = {name("top"): screen(block(0, 0, W, 5))}  # 9:41 vs 9:42 in the top 6 px (2 pt at scale 3)
        head = {name("top"): screen(block(3, 0, W, 6))}
        code, verdict, out = self.run_parity(base, head)
        self.assertEqual(code, 0, verdict)
        self.assertEqual(verdict["states"][0]["differing"], 0)
        diff = parity.gate.read_png((out / "top-light-diff.png").read_bytes())
        top = parity.gate._rgba(parity.gate._rows(diff)[0], diff)
        self.assertEqual(top[4:8], bytes(parity.CYAN_WASH[v] for v in (255, 255, 255, 255)))

    def test_a_mask_rect_hides_a_caret(self):
        base = {name("search"): screen(block(10, 30, 11, 40))}
        head = {name("search"): screen()}
        self.assertEqual(self.run_parity(base, head, "--max-ratio", "0")[0], 1)
        code, _, _ = self.run_parity(base, head, "--max-ratio", "0", "--mask", "3,9,1,5")
        self.assertEqual(code, 0)

    def test_the_default_tolerance_sits_between_the_measured_noise_and_change(self):
        # 2026-12-03, Workspaces: same tree twice, at most 0.43% (a run at 0.5% flaked within 0.07%); the
        # smallest real change, shipped list against the PagedList port, 1.46%. Moving MAX_RATIO outside that
        # band needs a new control run (cmux-next-ios/verify/ux-parity/README.md).
        self.assertGreater(parity.MAX_RATIO, 0.0043 * 2)
        self.assertLess(parity.MAX_RATIO, 0.0146)

    def test_overlapping_masks_merge_into_one_span(self):
        spans = parity.mask_spans(30, 90, 3.0, 2, [(0, 0, 5, 1), (3, 0, 2, 1), (8, 20, 1, 1)])
        self.assertEqual(spans[0], [(0, 30)])  # the status bar row covers the rects inside it
        self.assertEqual(spans[60], [(24, 27)])
        self.assertEqual(parity.mask_spans(30, 60, 3.0, 0, [(0, 3, 2, 1), (1, 3, 2, 1)])[9], [(0, 9)])

    def test_a_missed_or_missing_state_fails(self):
        head_missed = {"uimiss~~g~~empty~~light~~no the empty state": screen(), name("top"): screen()}
        code, verdict, _ = self.run_parity({name("empty"): screen(), name("top"): screen()}, head_missed)
        self.assertEqual(code, 1)
        empty = next(s for s in verdict["states"] if s["state"] == "empty")
        self.assertEqual(empty["verdict"], "FAIL")
        self.assertIn("head missed the state: no the empty state", empty["note"])
        code, verdict, _ = self.run_parity({name("top"): screen()}, {name("top"): screen(), name("error"): screen()})
        self.assertEqual(code, 1)
        error = next(s for s in verdict["states"] if s["state"] == "error")
        self.assertEqual(error["note"], "no base still")

    def test_a_size_change_fails(self):
        small = png([[WHITE] * W for _ in range(H - 1)])
        code, verdict, _ = self.run_parity({name("top"): screen()}, {name("top"): small})
        self.assertEqual(code, 1)
        self.assertIn("size", verdict["states"][0]["note"])

    def test_the_group_is_found_or_named(self):
        tmp = Path(tempfile.mkdtemp())
        write_run(tmp / "b", {name("top", group="a"): screen(), name("top", group="b"): screen()})
        write_run(tmp / "h", {name("top", group="a"): screen()})
        self.assertEqual(parity.main(["--base", str(tmp / "b"), "--head", str(tmp / "h"), "--out", str(tmp / "o")]), 2)
        self.assertEqual(parity.main(["--base", str(tmp / "b"), "--head", str(tmp / "h"), "--out", str(tmp / "o"),
                                      "--group", "a"]), 0)
        self.assertEqual(json.loads((tmp / "o" / "verdict.json").read_text())["group"], "a")

    def test_retarget_points_the_ui_tests_at_another_app(self):
        tmp = Path(tempfile.mkdtemp())
        run = {"TestConfigurations": [{"TestTargets": [{
            "BlueprintName": "CmuxMobileAppUITests",
            "TestHostPath": "__TESTROOT__/Demo-iphonesimulator/CmuxMobileAppUITests-Runner.app",
            "UITargetAppPath": "__TESTROOT__/Demo-iphonesimulator/CmuxMobileApp.app",
            "DependentProductPaths": ["__TESTROOT__/Demo-iphonesimulator/CmuxMobileApp.app",
                                      "__TESTROOT__/Demo-iphonesimulator/CmuxMobileApp.app/PlugIns/N.appex",
                                      "__TESTROOT__/Demo-iphonesimulator/CmuxMobileAppUITests-Runner.app"],
        }]}], "__xctestrun_metadata__": {"FormatVersion": 2}}
        (tmp / "in.xctestrun").write_bytes(plistlib.dumps(run))
        base_app = tmp / "dd-base" / "CmuxMobileApp.app"
        self.assertEqual(parity.main(["retarget", str(tmp / "in.xctestrun"), str(tmp / "out.xctestrun"), str(base_app)]), 0)
        target = plistlib.loads((tmp / "out.xctestrun").read_bytes())["TestConfigurations"][0]["TestTargets"][0]
        self.assertEqual(target["UITargetAppPath"], str(base_app))
        # The runner stays the original's: __TESTROOT__ is the folder of the .xctestrun xcodebuild reads, and the
        # retargeted copy may live elsewhere, so it is resolved against the original's folder.
        runner = f"{tmp.resolve()}/Demo-iphonesimulator/CmuxMobileAppUITests-Runner.app"
        self.assertEqual(target["DependentProductPaths"], [str(base_app), f"{base_app}/PlugIns/N.appex", runner])
        self.assertEqual(target["TestHostPath"], runner)
        self.assertNotIn("__TESTROOT__", (tmp / "out.xctestrun").read_text(errors="replace"))
        (tmp / "none.xctestrun").write_bytes(plistlib.dumps({"TestConfigurations": []}))
        self.assertEqual(parity.main(["retarget", str(tmp / "none.xctestrun"), str(tmp / "x"), str(base_app)]), 1)


class WiringTests(unittest.TestCase):
    """The sim script's ux-parity mode and the Workspaces suite agree with the compare script."""

    def test_the_sim_script_runs_both_apps_and_the_compare(self):
        sim = SIM.read_text()
        self.assertIn('shots:ux-parity=*) parity_suite="${word#ux-parity=}"', sim)
        self.assertIn('set -- test "ui=$parity_suite" config=demo slim', sim)
        self.assertIn("ios_ux_parity.py retarget", sim)
        self.assertIn('keep_test_logs "$work/ui-base-test.log" "$work/ui-base.xcresult" ui-base', sim)
        self.assertIn('--base "$out/ui-base-attachments" --head "$out/ui-attachments"', sim)
        self.assertIn('if [[ "${parity_status:-0}" -ne 0 ]]; then exit "$parity_status"; fi', sim)
        # Standard iPhones only: iPhone 17 Pro by default, never an iPad or a foldable.
        self.assertIn('case "${sim_device:-iPhone,17,Pro}" in', sim)
        self.assertIn("ux-parity runs only on a standard iPhone", sim)

    def test_the_workspaces_suite_covers_every_rule_8_state(self):
        suite = SUITE.read_text()
        self.assertIn('static let group = "workspaces-parity"', suite)
        for state in ("top", "middle", "after-fling", "insert-above", "live-update", "section-change", "reorder",
                      "empty", "loading", "error"):
            self.assertIn(f'id: "{state}"', suite, state)


if __name__ == "__main__":
    unittest.main()
