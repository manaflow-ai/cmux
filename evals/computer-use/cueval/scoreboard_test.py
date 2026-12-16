# SPDX-License-Identifier: MIT
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import scoreboard as sb


def row(run_id, success, wall, task="t1"):
    return {"run_id": run_id, "arm": "cmux-cu", "task": task, "success": success, "partial": 1.0 if success else 0.5,
            "wall_s": wall, "input_tokens": 1000, "output_tokens": 100, "model": "m"}


class ScoreboardTest(unittest.TestCase):
    def test_entry_counts_ran_and_carried_apart(self):
        carried = [{"arm": "cmux-cu", "task": "t2", "ok": 3, "n": 3, "partial": 1.0, "wall_s": 30.0, "model": "m"}]
        e = sb.entry_from_rows([row("r", True, 10), row("r", False, 20)], carried, "cueval", "abc")
        self.assertEqual((e["ok"], e["n"], e["ran"], e["carried"], e["saved_s"]), (4, 5, 1, 1, 30.0))
        self.assertEqual((e["p50_wall_s"], e["total_wall_s"], e["tokens_p50"], e["tokens_total"]), (15.0, 30.0, 1100, 2200))
        self.assertEqual(e["partial"], round(2.5 / 3, 3))

    def test_tier_rows_leave_skipped_cases_out(self):
        e = sb.entry_from_cases([{"ok": True, "wall_s": 1}, {"ok": False, "wall_s": 2},
                                 {"ok": True, "skipped": True}], "tools", "abc")
        self.assertEqual((e["ok"], e["n"], e["note"]), (1, 2, "1 skipped"))

    def test_page_keeps_hand_text_and_sorts_newest_first(self):
        with tempfile.TemporaryDirectory() as d:
            sb.append({"at": "2026-12-01T00:00:00+00:00", "suite": "cueval", "ok": 47, "n": 60, "run_id": "old"}, d)
            md = os.path.join(d, "computer-use.md")
            with open(md) as f:
                page = f.read()
            with open(md, "w") as f:
                f.write("# Mine\n\nhand text\n\n" + page[page.index(sb.BEGIN):] + "\nfooter\n")
            sb.append({"at": "2026-12-15T00:00:00+00:00", "suite": "cueval", "ok": 59, "n": 60, "run_id": "new"}, d)
            with open(md) as f:
                page = f.read()
            self.assertIn("hand text", page)
            self.assertIn("footer", page)
            self.assertLess(page.index("59/60 (98%)"), page.index("47/60 (78%)"))
            with open(os.path.join(d, "computer-use.jsonl")) as f:
                self.assertEqual(len(f.readlines()), 2)

    def test_entry_for_out_takes_the_newest_run_with_its_carried_cases(self):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "results.jsonl"), "w") as f:
                for r in (row("20261201T000000-a", False, 5), row("20261202T000000-b", True, 7)):
                    f.write(json.dumps(r) + "\n")
            with open(os.path.join(d, "carried.jsonl"), "w") as f:
                f.write(json.dumps({"task": "t2", "ok": 1, "n": 1, "wall_s": 9, "carried_into": "20261202T000000-b"}) + "\n")
                f.write(json.dumps({"task": "t3", "ok": 1, "n": 1, "wall_s": 9, "carried_into": "20261201T000000-a"}) + "\n")
            e = sb.entry_for_out(d, "cueval", "abc")
            self.assertEqual((e["run_id"], e["ok"], e["n"], e["carried"]), ("20261202T000000-b", 2, 2, 1))


if __name__ == "__main__":
    unittest.main()
