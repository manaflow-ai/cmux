# SPDX-License-Identifier: MIT
"""Replay fixtures for scored-attempt and image identity."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

if __package__:
    from .call_replay import rebuild_call_rows
else:
    from call_replay import rebuild_call_rows


class CallReplayTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.calls = self.root / "calls.jsonl"
        self.parsed = []

    def write(self, path, rows):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")

    def score(self, arm, attempt=0, steps=1, run="r"):
        return {"tier": "agent", "run_id": run, "task": "mixed-case", "arm": arm, "trial": 0,
                "api_attempt": attempt, "steps": steps}

    def row(self, score, width, name="cu_screenshot", window="1", i=0):
        return {k: score[k] for k in ("run_id", "task", "arm", "trial")} | {
            "i": i, "name": name, "args": {"window_id": window}, "images": [{"w": width}]}

    def log(self, score, rows, attempt=None):
        attempt = score["api_attempt"] if attempt is None else attempt
        suffix = f"-a{attempt}" if attempt else ""
        path = self.root / "logs" / score["run_id"] / f"mixed-case-{score['arm']}-t0{suffix}.jsonl"
        self.write(path, rows)
        return path

    def parse(self, path, score):
        self.parsed.append(path.name)
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]

    def run_replay(self):
        rebuild_call_rows(str(self.root), self.parse)
        return [json.loads(line) for line in self.calls.read_text(encoding="utf-8").splitlines()]

    def test_arms_and_scored_retry(self):
        a, b = self.score("cmux-cu", 2), self.score("cua-driver-0.38.0")
        self.write(self.root / "results.jsonl", [a, b])
        self.write(self.calls, [self.row(a, 800), self.row(b, 1200)])
        self.log(a, [self.row(a, 10)], attempt=0)
        self.log(a, [self.row(a, 11)], attempt=1)
        self.log(a, [self.row(a, 0)])
        self.log(b, [self.row(b, 0)])
        rows = self.run_replay()
        self.assertEqual(self.parsed, ["mixed-case-cmux-cu-t0-a2.jsonl", "mixed-case-cua-driver-0.38.0-t0.jsonl"])
        self.assertEqual([r["images"][0]["w"] for r in rows], [800, 1200])
        self.assertEqual(self.run_replay(), rows)

    def test_changed_call_identity_does_not_inherit_images(self):
        a = self.score("cmux-cu")
        self.write(self.root / "results.jsonl", [a])
        self.write(self.calls, [self.row(a, 800)])
        self.log(a, [self.row(a, 1200, window="2")])
        self.assertEqual(self.run_replay()[0]["images"], [{"w": 1200}])

    def test_missing_log_preserves_complete_existing_calls(self):
        a, b = self.score("fake"), self.score("cmux-cu", steps=0)
        self.write(self.root / "results.jsonl", [a, b])
        self.write(self.calls, [self.row(a, 100)])
        self.log(b, [self.row(b, 999)])
        self.assertEqual(self.run_replay(), [self.row(a, 100)])
        self.assertEqual(self.parsed, [])

    def test_incomplete_replay_preserves_original_file(self):
        a = self.score("cmux-cu", steps=2)
        self.write(self.root / "results.jsonl", [a])
        self.write(self.calls, [self.row(a, 800), self.row(a, 900, i=1)])
        before = self.calls.read_bytes()
        self.log(a, [self.row(a, 0)])
        with self.assertRaisesRegex(ValueError, "incomplete call replay"):
            self.run_replay()
        self.assertEqual(self.calls.read_bytes(), before)

    def test_duplicate_scores_and_missing_results_preserve_original_file(self):
        a = self.score("cmux-cu")
        self.write(self.calls, [self.row(a, 800)])
        before = self.calls.read_bytes()
        with self.assertRaisesRegex(ValueError, "requires scored"):
            self.run_replay()
        self.write(self.root / "results.jsonl", [a, a])
        with self.assertRaisesRegex(ValueError, "duplicate scored"):
            self.run_replay()
        self.assertEqual(self.calls.read_bytes(), before)

    def test_incomplete_missing_log_and_wrong_call_identity_fail_closed(self):
        a, b = self.score("cmux-cu"), self.score("other")
        self.write(self.root / "results.jsonl", [a])
        with self.assertRaisesRegex(ValueError, "incomplete call replay"):
            self.run_replay()
        self.log(a, [self.row(b, 100)])
        with self.assertRaisesRegex(ValueError, "invalid or duplicate call identity"):
            self.run_replay()
        self.assertFalse(self.calls.exists())


if __name__ == "__main__":
    unittest.main()
