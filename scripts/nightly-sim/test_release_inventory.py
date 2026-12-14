#!/usr/bin/env python3
"""Exercise review coverage and drift without running a release workflow."""
from copy import deepcopy
from contextlib import redirect_stdout
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release_inventory
from release_inventory import inventory, load_workflow, report

WF = ".github/workflows/nightly.yml"
SOURCE = """
name: release
on: workflow_dispatch
jobs:
  sign:
    runs-on: macos
    steps:
      - &check
        name: Check inputs
        run: check inputs
      - *check
      - id: sign
        run: sign product
  delegated:
    uses: ./.github/workflows/other.yml
"""


class InventoryTests(unittest.TestCase):
    def setUp(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "workflow.yml"
            path.write_text(SOURCE)
            self.definition = load_workflow(path)

    def test_aliases_duplicates_and_reusable_workflow(self):
        rows = inventory(WF, self.definition)
        self.assertEqual(len(rows), 4)
        self.assertEqual(len({r["key"] for r in rows}), 4)
        self.assertEqual(rows[0]["fingerprint"], rows[1]["fingerprint"])
        self.assertEqual(rows[3]["kind"], "job")
        self.assertEqual(len(inventory(WF, self.definition, {"sign"})), 3)
        self.assertIn("on", self.definition)

    def test_review_and_stale_definition(self):
        row = inventory(WF, self.definition)[2]
        ledger = {row["key"]: {"fingerprint": row["fingerprint"],
                               "classification": "irreducible", "reason": "actual signing"}}
        result = report(inventory(WF, self.definition), ledger)
        self.assertEqual(result["summary"], {"irreducible": 1, "unreviewed": 3})
        changed = deepcopy(self.definition)
        changed["jobs"]["sign"]["steps"][2]["run"] = "sign another product"
        self.assertEqual(report(inventory(WF, changed), ledger)["operations"][2]["status"], "stale")
        changed = deepcopy(self.definition)
        changed["jobs"]["sign"]["runs-on"] = "linux"
        self.assertEqual(report(inventory(WF, changed), ledger)["operations"][2]["status"], "stale")
        changed = deepcopy(self.definition)
        changed["env"] = {"CHANNEL": "rc"}
        self.assertEqual(report(inventory(WF, changed), ledger)["operations"][2]["status"], "stale")

    def test_missing_and_orphan_reviews(self):
        result = report(inventory(WF, self.definition), {"old": {"fingerprint": "0" * 64,
                        "classification": "reusable", "reason": "cached"}})
        self.assertEqual(result["unmatched_reviews"], ["old"])
        self.assertEqual(result["summary"], {"unreviewed": 4})

    def test_strict_cli_and_advisory_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "nightly.yml"
            path.write_text(SOURCE)
            with patch.object(release_inventory, "ROOT", Path(tmp)), redirect_stdout(io.StringIO()):
                with patch("sys.argv", ["release_inventory.py", "--workflow", path.name]):
                    self.assertEqual(release_inventory.main(), 0)
                with patch("sys.argv", ["release_inventory.py", "--workflow", path.name, "--strict"]):
                    self.assertEqual(release_inventory.main(), 1)

    def test_invalid_ledger_and_duplicate_keys(self):
        with self.assertRaises(ValueError):
            report(inventory(WF, self.definition), {"old": {"classification": "unknown"}})
        rows = inventory(WF, self.definition)
        with self.assertRaises(ValueError):
            report(rows + rows, {})


if __name__ == "__main__":
    unittest.main()
