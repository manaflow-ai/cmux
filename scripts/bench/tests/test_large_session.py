"""Import contract: only a measured large-session report enters the ledger."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchlib.bench import BenchError, Context
from benches.large_session import BENCH

SHA = "a" * 40


def report(verdict="pass"):
    # Synthetic contract values, not performance evidence.
    arm = lambda n: {"idle": {"app_cpu_pct": n}, "relaunch": {"first_window_frame_ms": 1000 * n},  # noqa: E731
                     "actions": {"new_tab": {"counts": {"rows_made": n}, "main_task_runs": n, "call_ms_p95": 10 * n},
                                 "split": {"error": "refused", "counts": {"rows_made": 99}}},
                     "chat_tab_load": {"stalled_ms_per_tab": {"min": 100 * n, "median": 200 * n, "max": 300 * n}, "over_100ms": n}}
    return {"verdict": verdict, "reasons": [], "host": "bench-host", "macos": "27.2", "arms": {"small": arm(1), "large": arm(2)}}


class LargeSessionImportTest(unittest.TestCase):
    def ingest(self, body):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            path.write_text(json.dumps(body), encoding="utf-8")
            ctx = Context(bench=BENCH, build={"channel": "sha", "sha": SHA}, host_role="fleet")
            BENCH.ingest(ctx, path)
            return ctx

    def test_rows_carry_arm_and_action(self):
        ctx = self.ingest(report("fail"))
        rows = {(r["metric"], r["labels"].get("arm"), r["labels"].get("action")): r["value"] for r in ctx.rows}
        self.assertEqual(rows[("rows_made", "large", "new_tab")], 2)
        self.assertEqual(rows[("launch_first_window_frame", "small", None)], 1000)
        self.assertFalse(any(key[2] == "split" for key in rows))
        self.assertEqual(rows[("chat_tab_under_load_stalled_median", "large", None)], 400)
        self.assertEqual(rows[("chat_tab_under_load_stalls_over_100ms", "small", None)], 1)

    def test_chat_tabs_that_were_not_made_enter_nothing(self):
        body = report("fail")
        body["arms"]["large"]["chat_tab_load"]["error"] = "5 of 5 chat tabs were not made"
        rows = {(r["metric"], r["labels"].get("arm")) for r in self.ingest(body).rows}
        self.assertIn(("chat_tab_under_load_stalled_median", "small"), rows)
        self.assertNotIn(("chat_tab_under_load_stalled_median", "large"), rows)

    def test_an_unmeasured_run_enters_nothing(self):
        for verdict in ("blind", "skipped", "crashed"):
            with self.assertRaises(BenchError):
                self.ingest(report(verdict))


if __name__ == "__main__":
    unittest.main()
