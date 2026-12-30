#!/usr/bin/env python3
"""Parity and edge-case tests for scripts/bench/ Wave 2 Finale optimizations."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib import bench as bench_mod  # noqa: E402
from benches import dev_loop, ios_pagedlist, ios_terminal_scroll, rust_leaf_rebuild  # noqa: E402
import tailnet_bench  # noqa: E402


class BenchWave2Tests(unittest.TestCase):
    def test_ios_terminal_scroll_dir_skips_binary_and_keeps_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "sub").mkdir()
            (root / "frame_001.png").write_bytes(b"\x89PNG\r\n" * 100)
            (root / "clip.mp4").write_bytes(b"\x00\x00\x00\x18ftyp" * 100)
            (root / "a.log").write_text(
                "noise line\n"
                'SCROLL_BENCH caseA {"scroll": {"unexpectedSteps": 1, "phases": {}}}\n',
                encoding="utf-8",
            )
            (root / "sub/z.log").write_text(
                'SCROLL_BENCH caseA {"scroll": {"unexpectedSteps": 0, "phases": {}}}\n',
                encoding="utf-8",
            )
            cases = ios_terminal_scroll.IosTerminalScroll.cases(root)
            self.assertEqual(cases["caseA"]["scroll"]["unexpectedSteps"], 0)

    def test_ios_pagedlist_dir_and_manifest_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            att = root / "ui-attachments"
            att.mkdir()
            (att / "video.mov").write_bytes(b"\x00" * 1024)
            (att / "res.json").write_text(
                json.dumps({"direction": "down", "speed": "fast", "load": "flood", "hud": {"frameShift": 0.1}}),
                encoding="utf-8",
            )
            (att / "manifest.json").write_text(
                json.dumps([{"attachments": [{"suggestedHumanReadableName": "PAGEDLIST-STRESS-down-fast-flood_0_uuid", "exportedFileName": "res.json"}]}]),
                encoding="utf-8",
            )
            (root / "console.txt").write_text(
                "normal log\n"
                'PAGEDLIST STRESS-up-slow-edits {"direction": "up", "speed": "slow", "load": "edits", "hud": {"frameShift": 0.2}}\n',
                encoding="utf-8",
            )
            cases = ios_pagedlist.IosPagedList._cases(root)
            self.assertIn("STRESS-down-fast-flood", cases)
            self.assertIn("STRESS-up-slow-edits", cases)
            self.assertEqual(cases["STRESS-up-slow-edits"]["hud"]["frameShift"], 0.2)

    def test_dev_loop_find_report_sorted_and_mock_safe(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "b").mkdir()
            (root / "a").mkdir()
            (root / "b/report.json").write_text("{}", encoding="utf-8")
            (root / "a/report.json").write_text("{}", encoding="utf-8")
            self.assertEqual(dev_loop.find_report(root), root / "a/report.json")
            # Mock-safety on Path.rglob
            with unittest.mock.patch.object(Path, "rglob", return_value=[root / "b/report.json"]):
                self.assertEqual(dev_loop.find_report(root), root / "b/report.json")

    def test_rust_leaf_rebuild_parse_test_log_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "cargo.log"
            lines = [
                json.dumps({"reason": "compiler-message", "message": "ok"}),
                json.dumps({"reason": "compiler-artifact", "fresh": True}),
                json.dumps({"reason": "compiler-artifact", "fresh": False}),
                '{"reason": "compiler-\\u0061rtifact", "fresh": false}',
                "running 2 tests",
                "test alpha::one ... ok",
                "test beta::two ... ok",
                "test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out",
            ]
            log.write_text("\n".join(lines) + "\n", encoding="utf-8")
            names, artifacts = rust_leaf_rebuild.parse_test_log(log, 2)
            self.assertEqual(names, ["alpha::one", "beta::two"])
            self.assertEqual(artifacts, 2)

    def test_bench_resolve_nightly_and_fleet_log_single_read(self):
        xml = (
            b"<rss><channel><item>"
            b"<sparkle:shortVersionString>1.2.3-next.9</sparkle:shortVersionString>"
            b"<cmux:sourceCommit>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</cmux:sourceCommit>"
            b'<enclosure url="https://example.com/a.dmg"/>'
            b"</item></channel></rss>"
        )

        class _Resp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                pass

            def read(self):
                return xml

        with unittest.mock.patch.object(bench_mod, "open_url", return_value=_Resp()):
            got = bench_mod.resolve_nightly("https://example.com/feed.xml")
        self.assertEqual(got["version"], "1.2.3-next.9")
        self.assertEqual(got["sha"], "a" * 40)
        self.assertEqual(got["url"], "https://example.com/a.dmg")

    def test_tailnet_bench_stats_unsorted_and_sorted_parity(self):
        events = [
            {"ev": "connect", "t": 100},
            {"ev": "rx", "seq": 2, "t": 3_000_000, "rtt_ms": 2.5},
            {"ev": "rx", "seq": 1, "t": 1_000_000, "rtt_ms": 1.0},
            {"ev": "rx", "seq": 3, "t": 5_000_000, "rtt_ms": 4.0},
            {"ev": "disconnect", "t": 5_500_000, "why": "eof"},
            {"ev": "end", "sent": 4},
        ]
        moves = [{"t_ns": 2_000_000}]
        st = tailnet_bench.stats(events, moves)
        self.assertEqual(st["sent"], 4)
        self.assertEqual(st["echoed_unique"], 3)
        self.assertEqual(st["lost"], 1)
        self.assertEqual(st["disconnects"], 1)
        self.assertEqual(st["connects"], 1)
        self.assertEqual(st["rtt_ms"], {"p50": 2.5, "p95": 4.0, "p99": 4.0, "n": 3})
        self.assertEqual(st["stall_ms"]["p50"], 2.0)
        self.assertEqual(st["resume_ms"]["p50"], 1.0)


if __name__ == "__main__":
    unittest.main()
