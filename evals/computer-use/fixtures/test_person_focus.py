# SPDX-License-Identifier: MIT
"""Native focus-event and typing regression for the synthetic person; use a disposable display."""

import argparse
import json
from pathlib import Path
import tempfile
import tkinter as tk
import unittest

from fixture_app import Person, TypingCadence


class PersonFocusTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name) / "person.json"
        self.person = Person(argparse.Namespace(
            mode="person", state=str(self.state), title="", geometry="420x260+20+20",
            wm_class="EvalPersonFocusTest", type_interval_ms=120))
        self.root = self.person.root
        self.addCleanup(self.root.destroy)
        self.other = tk.Toplevel(self.root)
        self.other.geometry("420x260+480+20")
        self.other_entry = tk.Entry(self.other)
        self.other_entry.pack()
        self.internal_entry = tk.Entry(self.root)
        self.internal_entry.pack()
        self.root.update()
        self.person.text.focus_force()
        self.root.update()
        self.assertIs(self.root.focus_get(), self.person.text)
        self.person.save()

    def arm(self):
        Path(str(self.state) + ".armed").touch()

    def recorded(self):
        return json.loads(self.state.read_text())

    def test_focus_loss_restored_before_timer_is_counted(self):
        self.arm()
        self.other_entry.focus_force()
        self.person.text.focus_force()
        self.root.update()
        self.assertIs(self.root.focus_get(), self.person.text)
        self.assertEqual(self.recorded()["focus_lost"], 1)

    def test_internal_widget_and_root_focus_changes_do_not_count(self):
        self.arm()
        for widget in (self.internal_entry, self.root, self.person.text):
            widget.focus_force()
            self.root.update()
            self.assertIs(self.root.focus_get(), widget)
        self.assertEqual(self.recorded()["focus_lost"], 0)

    def test_other_window_is_not_person_focus(self):
        self.arm()
        self.other_entry.focus_force()
        self.root.update()
        self.assertEqual(self.recorded()["focus_lost"], 1)
        self.assertFalse(self.recorded()["has_focus"])

    def test_setup_recovery_cannot_steal_focus_after_arming(self):
        self.other_entry.focus_force()
        self.root.update()
        self.assertEqual(self.recorded()["focus_lost"], 0)
        self.person._check_focus()
        self.arm()
        self.person._recover_setup_focus()
        self.root.update()
        self.assertIs(self.root.focus_get(), self.other_entry)
        self.assertEqual(self.recorded()["focus_lost"], 0)

    def test_expected_text_is_read_back_from_widget(self):
        self.arm()
        self.person.tick()
        self.person.save()
        self.assertTrue(self.recorded()["typing_intact"])
        self.assertFalse(self.recorded()["typing_corrupted"])
        self.person.text.delete("1.0", "end")
        self.person.save()
        self.assertFalse(self.recorded()["typing_intact"])
        self.assertTrue(self.recorded()["typing_corrupted"])
        self.person.text.insert("end", self.person.state["typed"])
        self.person.save()
        self.assertTrue(self.recorded()["typing_intact"])
        self.assertTrue(self.recorded()["typing_corrupted"])

    def test_unpaired_modifier_release_is_recorded(self):
        self.arm()
        self.person.text.event_generate("<KeyRelease>", keysym="Shift_L")
        self.root.update()
        self.assertEqual(self.recorded()["keys_received"], ["release:Shift_L"])
        self.person.text.event_generate("<KeyPress>", keysym="Control_L")
        self.root.update()
        self.assertEqual(self.recorded()["keys_received"], ["release:Shift_L", "Control_L"])
        self.assertTrue(self.recorded()["typing_intact"])

    def test_snapshot_request_forces_a_fresh_readback(self):
        self.arm()
        self.person.tick()
        self.person.save()
        self.assertNotIn("snapshot_token", self.recorded())
        before = self.recorded()["typed"]
        Path(str(self.state) + ".snapshot").write_text("first")
        self.person.tick()
        self.assertEqual(self.recorded()["snapshot_token"], "first")
        self.assertEqual(len(self.recorded()["typed"]), len(before) + 1)
        self.assertTrue(self.recorded()["typing_intact"])
        Path(str(self.state) + ".snapshot").write_text("second")
        self.person.tick()
        self.assertEqual(self.recorded()["snapshot_token"], "second")

    def test_typing_cadence_ignores_setup_and_records_long_gaps(self):
        meter = TypingCadence(120)
        self.assertFalse(meter.tick(0, False))
        self.assertFalse(meter.tick(1_000_000_000, True))
        self.assertEqual(meter.snapshot()["samples"], 0)
        self.assertIsNone(meter.snapshot()["mean_gap_ms"])
        self.assertFalse(meter.tick(1_120_000_000, True))
        self.assertTrue(meter.tick(1_480_000_000, True))
        self.assertEqual(meter.snapshot(), {
            "interval_ms": 120, "samples": 2, "mean_gap_ms": 240.0,
            "max_gap_ms": 360.0, "gaps_at_least_two_periods": 1,
            "last_tick_ns": 1_480_000_000,
        })


if __name__ == "__main__":
    unittest.main()
