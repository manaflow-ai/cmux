"""ios-terminal-scroll bench: TerminalScrollWhileStreamingUITests' `SCROLL_BENCH <case> {json}` lines into rows.

Fixture (fixtures/ios-terminal-scroll/ui-console.txt): two cases in the shape the suite prints
(cmux-next-ios/UITests/TerminalScrollWhileStreamingUITests.swift), a line that is not JSON, a line of another
bench, and xcodebuild noise.
"""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benchlib.registry import load_all  # noqa: E402

FIX = Path(__file__).resolve().parent / "fixtures" / "ios-terminal-scroll"


def ingest(path: Path) -> Context:
    bench = load_all()["ios-terminal-scroll"]
    ctx = Context(bench=bench, build={"channel": "sha", "version": None, "sha": "2390ccd4aafc" + "0" * 28},
                  host_role="fleet", host={"name": "fleet-mini", "role": "fleet", "os": "macOS 27.2", "chip": "Apple M5 Pro"})
    bench.ingest(ctx, path)
    return ctx


def find(ctx: Context, metric: str, **labels: str) -> dict:
    hits = [r for r in ctx.rows if r["metric"] == metric and all(r["labels"].get(k) == v for k, v in labels.items())]
    if len(hits) != 1:
        raise AssertionError(f"{metric} {labels}: {len(hits)} rows")
    return hits[0]


class ScrollBenchLines(unittest.TestCase):
    def test_console(self):
        ctx = ingest(FIX / "ui-console.txt")
        blank = find(ctx, "blank_frames", case="agent", phase="interacting", flood="yes")
        self.assertEqual(blank["value"], 8)
        self.assertEqual(blank["unit"], "count")
        self.assertEqual(blank["better"], "lower")
        self.assertEqual(find(ctx, "blank_frames", case="agent", phase="reading", flood="no")["value"], 0)
        self.assertAlmostEqual(find(ctx, "hitch_ms_per_s", case="agent", phase="interacting")["value"], 11.1)
        self.assertAlmostEqual(find(ctx, "worst_frame_ms", case="agent", phase="interacting")["value"], 116.6)
        self.assertEqual(find(ctx, "follow_lag_rows_p95", case="agent")["value"], 7)
        self.assertAlmostEqual(find(ctx, "process_cpu_ms_per_s", case="agent")["value"], 270.5)
        self.assertEqual(find(ctx, "frames", case="agent", phase="following")["better"], "none")
        self.assertEqual(find(ctx, "wrong_state_steps", case="agent")["value"], 0)
        self.assertEqual(find(ctx, "wrong_state_steps", case="rate")["value"], 1)
        self.assertEqual(find(ctx, "reader_moved_pt", case="rate")["value"], 16)
        self.assertEqual({r["labels"]["case"] for r in ctx.rows}, {"agent", "rate"})
        self.assertTrue(any("agent interacting+flood: blankFrames 8" in n for n in ctx.notes))
        self.assertTrue(any("rate reading+flood: readerMovedFrames 3" in n for n in ctx.notes))

    def test_attachments_with_an_empty_console(self):
        record = {"scroll": {"unexpectedSteps": 0, "phases": {"following": {"frames": 120, "blankFrames": 0, "hitchMsPerS": 1.5}}}}
        manifest = [{"testIdentifier": "TerminalScrollWhileStreamingUITests/testAFingerScrollsWhileABusyAgentStreams()",
                     "attachments": [{"suggestedHumanReadableName": "scroll-bench-result-finger-light_0_ABC.txt", "exportedFileName": "ABC.txt"},
                                     {"suggestedHumanReadableName": "state-light-1-idle-following_0_DEF.png", "exportedFileName": "DEF.png"}]}]
        with tempfile.TemporaryDirectory() as tmp:
            z = Path(tmp) / "evidence.zip"
            with zipfile.ZipFile(z, "w") as out:
                out.writestr("ui-console.txt", "")
                out.writestr("ui-attachments/manifest.json", json.dumps(manifest))
                out.writestr("ui-attachments/ABC.txt", json.dumps(record))
            ctx = ingest(z)
        self.assertAlmostEqual(find(ctx, "hitch_ms_per_s", case="finger-light", phase="following", flood="no")["value"], 1.5)

    def test_a_phones_result_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "duo-agent.json"
            f.write_text(json.dumps({"summary": {"scroll": {"phases": {"interacting+flood": {"frames": 900, "hitchMsPerS": 0.4}}}},
                                     "seconds": []}))
            ctx = ingest(f)
        self.assertAlmostEqual(find(ctx, "hitch_ms_per_s", case="duo-agent", phase="interacting", flood="yes")["value"], 0.4)

    def test_nothing_to_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "ui-console.txt"
            empty.write_text("no bench lines\n")
            with self.assertRaises(BenchError):
                ingest(empty)


if __name__ == "__main__":
    unittest.main()
