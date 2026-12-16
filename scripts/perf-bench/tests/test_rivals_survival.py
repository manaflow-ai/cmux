#!/usr/bin/env python3
"""An incomplete idle soak must not count as a memory drop or zero renderer births."""
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import rivals  # noqa: E402


class Survival(unittest.TestCase):
    def sample(self, lost_at=None, pressure=False):
        now = 0

        def window(seconds, per_pid=False):
            nonlocal now
            now += seconds
            return dict(cpu_pct=1, wakeups_per_s=1, disk_kb_per_s=0, threads=2, processes=2, kinds={})

        def memory(per_pid=False):
            # A bundle helper can outlive the launched PID. Its memory is still measurable.
            pids = [dict(pid=42, kind="helper", command="helper", footprint_mb=25)]
            if lost_at is None or now < lost_at:
                pids.append(dict(pid=41, kind="main", command="app", footprint_mb=100))
            kinds = {p["kind"]: p["footprint_mb"] for p in pids}
            return dict(mb=sum(kinds.values()), kinds=kinds, pids=pids if per_pid else [])

        instance = SimpleNamespace(pid=41, window=window, memory=memory)
        app = SimpleNamespace(name="cmux", instance=instance, socket_dir=None)
        run = rivals.Run.__new__(rivals.Run)
        run.args = SimpleNamespace(soak=30, sample=10, settle_cut=0, trough_every=10 if pressure else 0)
        run.pressure = pressure
        run.completed_soaks = set()
        with tempfile.TemporaryDirectory() as out, patch.object(rivals.time, "monotonic", lambda: now), \
                patch.object(rivals, "memory_pressure", return_value=True) as signal, patch.object(rivals, "log"):
            run.samples_path = Path(out) / "samples.jsonl"
            run.record("cmux", 1, "warm-window", 120)
            run.soak(app, 1)
            samples = [json.loads(line) for line in run.samples_path.read_text().splitlines()]
        return samples, [call.args[0] for call in signal.call_args_list]

    def test_lost_main_omits_the_whole_soak_not_the_launch(self):
        for lost_at in (10, 20, 30):
            with self.subTest(lost_at=lost_at):
                samples, _ = self.sample(lost_at)
                self.assertEqual(list(rivals.aggregate(samples)), ["warm-window"])
                self.assertEqual(rivals.growth_by_process_lines(samples, ["cmux"]), [])
                self.assertIn("41", samples[-1]["note"])
                self.assertEqual(samples[-1]["points"], [[t, 125] for t in range(10, lost_at, 10)])

    def test_lost_main_during_pressure_is_not_a_drop(self):
        samples, signals = self.sample(lost_at=20, pressure=True)
        self.assertNotIn("soak-memory-pressure-drop", rivals.aggregate(samples))
        self.assertEqual(signals, ["warn", "normal"])
        self.assertEqual(samples[-1]["points"], [[10, 125]])

    def test_live_app_can_really_have_zero_births(self):
        samples, _ = self.sample()
        self.assertEqual(rivals.aggregate(samples)["soak-memory-end"]["cmux"]["median"], 125)
        self.assertEqual(samples[-1]["split"]["renderer"]["born"], 0)


if __name__ == "__main__":
    unittest.main()
