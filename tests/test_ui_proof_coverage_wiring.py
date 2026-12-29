#!/usr/bin/env python3
"""Unit tests for optional proof_relevance coverage wiring in ui_proof_verdict.py."""

from __future__ import annotations

import json
import struct
import sys
import tempfile
import types
import unittest
import unittest.mock
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import proof_record  # noqa: E402
import ui_proof_verdict  # noqa: E402


def _png(path: Path, rgb: tuple[int, int, int], w: int = 4, h: int = 4) -> None:
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


class CoverageWiringTests(unittest.TestCase):
    def test_build_record_attaches_advisory_coverage_without_failing_pass(self) -> None:
        head = "a" * 40
        fake_cov = {
            "status": "unchanged-generic-smoke",
            "mode": "generic-walk",
            "summary": "0/2 captures changed on generic walk — targeted galleries: `markdown.gallery.ts`",
            "flags": ["unchanged-generic-smoke"],
        }
        fake_mod = types.SimpleNamespace(
            analyze_proof=lambda _c, _r, _caps, _runs: fake_cov,
            format_coverage_markdown=lambda cov: f"Proof coverage: **{cov['status']}** — {cov['summary']}",
        )
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            _png(out / "before/light.png", (220, 220, 220))
            _png(out / "after/light.png", (180, 220, 220))
            _png(out / "before/dark.png", (20, 20, 20))
            _png(out / "after/dark.png", (40, 20, 20))
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"head": head, "layers": ["web"], "changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"]},
                "errors": [],
                "app": {"commit": "b" * 40},
            }))
            with unittest.mock.patch.object(ui_proof_verdict, "_load_proof_relevance", return_value=fake_mod):
                rec = ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=86737, head=head)
                md = ui_proof_verdict.summary(rec)
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(proof_record.problems(rec), [])
            self.assertEqual(rec["coverage"], fake_cov)
            self.assertIn("Proof coverage: **unchanged-generic-smoke**", md)

    def test_missing_helper_or_legacy_receipt_leaves_record_and_summary_unchanged(self) -> None:
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            _png(out / "before/light.png", (220, 220, 220))
            _png(out / "after/light.png", (200, 10, 10))
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"head": head, "layers": ["web"]},
                "errors": [],
                "app": {"commit": "b" * 40},
            }))
            rec = ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=1, head=head)
            self.assertNotIn("coverage", rec)
            self.assertNotIn("Proof coverage:", ui_proof_verdict.summary(rec))

    def test_summary_formats_coverage_even_without_helper_module(self) -> None:
        rec = {
            "suite": "web-flows",
            "head_sha": "a" * 40,
            "pr": 1,
            "verdict": "pass",
            "runs": [{"name": "look", "result": "pass"}],
            "captures": [{"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0}],
            "baseline": {"sha": "b" * 40},
            "visual": {"screens": 1, "baselined": 1, "changed": 0, "video": False},
            "coverage": {"status": "unchanged-generic-smoke", "summary": "0/1 captures changed on generic walk"},
        }
        with unittest.mock.patch.object(ui_proof_verdict, "_load_proof_relevance", return_value=None):
            md = ui_proof_verdict.summary(rec)
        self.assertIn("Proof coverage: **unchanged-generic-smoke** — 0/1 captures changed on generic walk", md)


if __name__ == "__main__":
    unittest.main()
