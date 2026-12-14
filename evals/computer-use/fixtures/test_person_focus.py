# SPDX-License-Identifier: MIT
"""Native focus-event regression for the synthetic person; use a disposable display."""

import argparse
import json
from pathlib import Path
import tempfile
import tkinter as tk
import unittest

from fixture_app import Person


class PersonFocusTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name) / "person.json"
        self.person = Person(argparse.Namespace(
            mode="person", state=str(self.state), title="", geometry="420x260+20+20",
            wm_class="EvalPersonFocusTest"))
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


if __name__ == "__main__":
    unittest.main()
