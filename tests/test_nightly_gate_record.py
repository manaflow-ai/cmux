#!/usr/bin/env python3
"""nightly_gate_record.py: an advisory nightly gate's record of green real nightly-next runs, counted, not hand-written.

A new publish gate blocks only after 10 consecutive green real runs (.github/nightly-publish-gates.json,
tests/test_nightly_publish_gates.py). On 2026-12-03 the macOS matrix gate went from added to blocking in a day and no
nightly published for 7 h; nobody counted its runs. These check the count and the early-switch alarm.
"""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("nightly_gate_record", ROOT / "scripts/ci/nightly_gate_record.py")
gr = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(gr)

REGISTRY = {"min_green_runs": 3, "gates": [
    {"id": "vm", "job": "one", "step": "Wait for the VM verdict", "mode": "advisory", "switch": "vars.VM_BLOCKS",
     "record": {"job": "vm-verdict"}},
    {"id": "smoke", "job": "one", "step": "New smoke", "mode": "advisory"},
    {"id": "old", "job": "one", "step": "Old gate", "mode": "grandfathered"},
]}


def jobs(vm: str | None, smoke: str | None) -> list[dict]:
    out = [{"name": "one", "steps": [{"name": "New smoke", "conclusion": smoke}] if smoke else []}]
    if vm:
        out.append({"name": "vm-verdict", "conclusion": vm})
    return out


class RecordTest(unittest.TestCase):
    def test_a_streak_counts_green_runs_newest_first_and_stops_at_a_red(self) -> None:
        runs = [{"id": 6}, {"id": 5}, {"id": 4}, {"id": 3}, {"id": 2}, {"id": 1}]
        by_run = {6: jobs("success", "success"), 5: jobs("skipped", "success"), 4: jobs("success", "failure"),
                  3: jobs("success", "success"), 2: jobs("failure", "success"), 1: jobs("success", "success")}
        found = gr.streaks(REGISTRY, runs, lambda run_id: by_run[run_id])
        self.assertEqual(found["vm"], {"green_runs": [6, 4, 3], "broken_by": 2}, "a skipped run neither counts nor breaks")
        self.assertEqual(found["smoke"], {"green_runs": [6, 5], "broken_by": 4})
        self.assertNotIn("old", found, "only advisory gates are counted")

    def test_a_cancelled_or_absent_gate_is_neutral(self) -> None:
        runs = [{"id": 2}, {"id": 1}]
        by_run = {2: jobs(None, "cancelled"), 1: jobs("success", "success")}
        found = gr.streaks(REGISTRY, runs, lambda run_id: by_run[run_id])
        self.assertEqual(found["vm"]["green_runs"], [1])
        self.assertEqual(found["smoke"]["green_runs"], [1])

    def test_a_switch_on_before_the_record_is_named(self) -> None:
        found = {"vm": {"green_runs": [1, 2], "broken_by": None}, "smoke": {"green_runs": [], "broken_by": None}}
        self.assertEqual(gr.early_switches(REGISTRY, found, {"VM_BLOCKS": "1"}), ["vm"])
        self.assertEqual(gr.early_switches(REGISTRY, found, {"VM_BLOCKS": "false"}), [])
        found["vm"]["green_runs"] = [1, 2, 3]
        self.assertEqual(gr.early_switches(REGISTRY, found, {"VM_BLOCKS": "1"}), [], "the record holds: no alarm")

    def test_the_real_registrys_record_jobs_exist_in_nightly_yml(self) -> None:
        import json

        import yaml
        registry = json.loads((ROOT / ".github/nightly-publish-gates.json").read_text(encoding="utf-8"))
        jobs_ = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))["jobs"]
        names = {job.get("name") or key for key, job in jobs_.items()}
        for gate in registry["gates"]:
            record = gate.get("record") or {}
            if record.get("job"):
                self.assertIn(record["job"], names, f"{gate['id']}: its record job is not a nightly.yml job")


if __name__ == "__main__":
    unittest.main()
