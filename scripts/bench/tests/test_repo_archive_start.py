"""Parser and registration checks for the RFD 0065 archive-start bench."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import Context  # noqa: E402
from benchlib.registry import load_all  # noqa: E402

FIXTURE = BENCH_DIR / "tests" / "fixtures" / "repo-archive-start" / "sample.jsonl"


class RepoArchiveStartTest(unittest.TestCase):
    def test_registered_anywhere(self):
        bench = load_all()["repo-archive-start"]
        self.assertEqual(bench.hosts, ("anywhere",))
        self.assertEqual(bench.harness, "scripts/measure/repo-archive-start.py")

    def test_fixture_rows(self):
        bench = load_all()["repo-archive-start"]
        ctx = Context(bench=bench, build={"channel": "local", "version": "", "sha": "a" * 40},
                      host_role="anywhere", host={"name": "lane", "role": "anywhere", "os": "Linux", "chip": "x86_64"})
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sample.jsonl"
            path.write_text(FIXTURE.read_text(encoding="utf-8"), encoding="utf-8")
            bench.ingest(ctx, path)
        rows = {(row["metric"], row["labels"].get("arm")): row for row in ctx.rows}
        self.assertEqual(rows[("ready", "clone")]["value"], 1150.0)
        self.assertEqual(rows[("ready", "archive")]["p95"], 259.0)
        self.assertEqual(rows[("github_bytes", "archive")]["value"], 0.0)
        self.assertEqual(rows[("target_met", "archive")]["value"], 1.0)


if __name__ == "__main__":
    unittest.main()
