#!/usr/bin/env python3
"""scripts/measure/ui-proof-recording.py: a gesture's frames go into the look as baselined captures, the head's
cases are judged, and the bench-hook inert check is a step of the record (cmux#78469, 2026-12-10)."""
from __future__ import annotations

import importlib.util
import json
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("ui_proof_recording", ROOT / "scripts/measure/ui-proof-recording.py")
rec = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rec)
HEAD = "d" * 40


def png(path: Path, value: int, width: int = 8, height: int = 4) -> None:
    rows = b"".join(b"\x00" + bytes([value, value, value]) * width for _ in range(height))
    chunk = lambda kind, data: (struct.pack(">I", len(data)) + kind + data
                                + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def case(root: Path, name: str, values: list[int], order_after=None, error=None) -> None:
    d = root / name
    for i, v in enumerate(values):
        png(d / f"frame-{i:03d}.png", v)
    path = [{"at_s": 0, "down": [1, 1]}, {"at_s": 1.0, "recording": True},
            {"at_s": 1.5, "up": [1, 1], "recording_ms": 1000}]
    (d / "report.json").write_text(json.dumps({"case": name, "path": path, "order_before": ["a", "b"],
                                               "order_after": order_after or ["a", "b"],
                                               "report": {"error": error} if error else {"frames": len(values)}}))


def look(root: Path) -> Path:
    # ui_proof_verdict (ci-stable) fails a record whose after shot equals its before shot or whose light shot equals
    # its dark shot (cmux-infra 9740beb3bd, 2026-12-13; a pixel moves past 8 per channel to count), so the look's own
    # shots changed and differ by theme.
    out = root / "look"
    for side, light, dark in (("before", 200, 60), ("after", 210, 70)):
        png(out / side / "light.png", light)
        png(out / side / "dark.png", dark)
    (out / "receipt.json").write_text(json.dumps({"plan": {"head": HEAD, "layers": [], "base": "b" * 40},
                                                  "applied": {"app": {"how": "swap"}}, "errors": [], "steps": []}))
    return out


class RecordingTest(unittest.TestCase):
    def test_a_changed_landing_is_a_changed_capture_and_the_record_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = look(root)
            # Before: the landing flies (frames 5-6 differ from rest). After: nothing moves after the release.
            case(root / "rec/before", "b", [10, 10, 10, 10, 10, 90, 60, 20])
            case(root / "rec/after", "b", [30, 10, 10, 10, 40, 40, 40, 40])
            record = rec.merge(out, root / "rec/before", root / "rec/after", pr=78469, head=HEAD,
                               repo="manaflow-ai/cmux", inert_result={"inert": True, "max_ratio": 0.0})
            self.assertEqual(record["verdict"], "pass", record["runs"])
            names = {c["name"]: c["verdict"] for c in record["captures"]}
            self.assertEqual(names["after/drag-b-landing.png"], "changed")
            self.assertEqual(names["after/drag-b-hold.png"], "changed")
            self.assertGreaterEqual(record["visual"]["changed"], 1)
            self.assertIn("drag b", [r["name"].removeprefix("step ") for r in record["runs"]])
            self.assertTrue((out / "proof-record.md").read_text())

    def test_a_recorded_frame_equal_to_its_before_fails_the_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = look(root)
            case(root / "rec/before", "h", [10, 30, 20])
            case(root / "rec/after", "h", [10, 60, 45])
            record = rec.merge(out, root / "rec/before", root / "rec/after", pr=1, head=HEAD, repo="o/r",
                               inert_result={"inert": True, "max_ratio": 0.0})
            self.assertEqual(record["verdict"], "fail", record["runs"])
            notes = " ".join(r.get("note", "") for r in record["runs"] if r["result"] == "fail")
            self.assertIn("drag-h-hold.png unchanged", notes)

    def test_a_changed_tab_order_fails_the_case(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = look(root)
            case(root / "rec/before", "a", [10, 20])
            case(root / "rec/after", "a", [30, 40], order_after=["b", "a"])
            record = rec.merge(out, root / "rec/before", root / "rec/after", pr=1, head=HEAD, repo="o/r")
            self.assertEqual(record["verdict"], "fail")
            failed = [r for r in record["runs"] if r["result"] == "fail"]
            self.assertIn("tab order changed", failed[0]["note"])

    def test_no_recording_fails_and_a_bench_build_that_differs_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = look(root)
            (root / "rec/after").mkdir(parents=True)
            record = rec.merge(out, root / "rec/before", root / "rec/after", pr=1, head=HEAD, repo="o/r",
                               inert_result={"inert": False, "max_ratio": 0.4})
            notes = " ".join(r.get("note", "") for r in record["runs"] if r["result"] == "fail")
            self.assertIn("left no case folder", notes)
            self.assertIn("bench build differ", notes)

    def test_an_inert_check_with_nothing_to_compare_is_noted_not_failed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = look(root)
            case(root / "rec/before", "e", [10, 30, 20])
            case(root / "rec/after", "e", [30, 50, 50])
            record = rec.merge(out, root / "rec/before", root / "rec/after", pr=1, head=HEAD, repo="o/r",
                               inert_result={"pairs": {}, "max_ratio": None, "inert": False})
            self.assertEqual(record["verdict"], "pass", record["runs"])
            self.assertIn("not checked", json.loads((out / "receipt.json").read_text())["recording_note"])

    def test_inert_compares_same_named_shots(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            png(root / "n/light.png", 100)
            png(root / "b/light.png", 100)
            self.assertTrue(rec.inert(root / "n", root / "b")["inert"])
            png(root / "b/light.png", 30)
            result = rec.inert(root / "n", root / "b")
            self.assertFalse(result["inert"])
            self.assertEqual(rec.main(["inert", str(root / "n"), str(root / "missing")]), 2)

    def test_the_look_shoots_its_before_on_the_bench_base_when_there_is_one(self):
        """cmux#78469's look (2026-12-11): a release NIGHTLY has no debug.window_snapshot, so without a Screen Recording
        grant its before shots failed and the record said "did not run"; the bench base of the same commit takes them."""
        text = (ROOT / "scripts/measure/ui-proof-look.sh").read_text()
        look = next(line for line in text.splitlines() if " look " in line and "--side upl-look" in line)
        self.assertIn('--app "${base_app:-$app}"', look)
        self.assertLess(text.index('base_app="$("$side" path upl-base)"'), text.index(look))

    def test_release_index_follows_the_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            case(root, "e", [1] * 10)
            self.assertEqual(rec.release_index(root / "e", 10), 5)


if __name__ == "__main__":
    unittest.main()
