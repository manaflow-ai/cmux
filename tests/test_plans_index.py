#!/usr/bin/env python3
"""plans-index.py: an index of plans/cmux-next with one line per doc and folder (CMUX-2259)."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("plans_index", ROOT / "scripts/cmux-next/plans-index.py")
plans_index = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(plans_index)


class PlansIndexTests(unittest.TestCase):
    def test_each_doc_and_folder_is_one_line_with_its_title_and_pointers(self):
        with tempfile.TemporaryDirectory() as root:
            plans = Path(root)
            (plans / "b-DESIGN.md").write_text("intro\n# Bee: a **design** with [a link](x.md)\n\nCode: `a.swift`\nTests: `t.swift`\n")
            (plans / "a.md").write_text("> RESUME NOTE (a quote first)\nmore\n")
            (plans / "empty.md").write_text("\n")
            (plans / "notes.txt").write_text("# not a doc\n")
            (plans / "folder").mkdir()
            (plans / "folder" / "README.md").write_text("# The folder\n")
            (plans / "bare").mkdir()
            (plans / "INDEX.md").write_text("# old\n")
            rows = plans_index.render(plans).split("\n\n", 2)[2].splitlines()
        self.assertEqual(rows, [
            "- [a.md](a.md): RESUME NOTE (a quote first)",
            "- [b-DESIGN.md](b-DESIGN.md): Bee: a design with a link (Code, Tests)",
            "- [bare/](bare/)",
            "- [empty.md](empty.md): empty.md",
            "- [folder/](folder/README.md): The folder",
        ])

    def test_a_long_title_is_cut(self):
        title = plans_index.title("# " + "word " * 60, "x.md")
        self.assertLessEqual(len(title), plans_index.TITLE_LIMIT)
        self.assertTrue(title.endswith("…"))

    def test_every_doc_in_the_tree_has_a_line(self):
        plans = ROOT / "plans" / "cmux-next"
        text = plans_index.render(plans)
        docs = [p.name for p in plans.glob("*.md") if p.name != "INDEX.md"]
        self.assertGreater(len(docs), 1)
        for name in docs:
            self.assertIn(f"- [{name}]({name})", text)


if __name__ == "__main__":
    unittest.main()
