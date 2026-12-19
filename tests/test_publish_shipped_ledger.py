#!/usr/bin/env python3
import importlib.util
import json
from pathlib import Path
import unittest


SCRIPT = Path(__file__).parents[1] / ".github/scripts/publish-shipped-ledger.py"
SPEC = importlib.util.spec_from_file_location("publish_shipped_ledger", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(MODULE)


def entry(commit: str, build: str, shipped_at: str, source: str = "nightly.yml"):
    return {"commit": commit, "build": build, "shipped_at": shipped_at, "source": source}


class PublishShippedLedgerTests(unittest.TestCase):
    def test_merge_is_newest_first_and_capped(self):
        old = [entry(f"{index:040x}", str(index), f"2026-12-{index:02d}T00:00:00Z") for index in range(1, 11)]
        merged = MODULE.merge_entries(old, entry("a" * 40, "11", "2026-12-16T00:00:00Z"))
        self.assertEqual(len(merged), 10)
        self.assertEqual(merged[0]["build"], "11")
        self.assertEqual(merged[-1]["build"], "2")

    def test_same_commit_and_build_keeps_newer_record(self):
        identity = "b" * 40
        merged = MODULE.merge_entries(
            [entry(identity, "7", "2026-12-01T00:00:00Z", "old.yml")],
            entry(identity, "7", "2026-12-02T00:00:00Z", "new.yml"),
        )
        self.assertEqual(merged, [entry(identity, "7", "2026-12-02T00:00:00Z", "new.yml")])

    def test_parse_rejects_wrong_shape_and_bad_commit(self):
        with self.assertRaises(MODULE.LedgerError):
            MODULE.parse_ledger(json.dumps({}))
        with self.assertRaises(MODULE.LedgerError):
            MODULE.parse_ledger(json.dumps([entry("not-a-commit", "1", "2026-12-01T00:00:00Z")]))

    def test_render_has_stable_public_schema(self):
        value = entry("c" * 40, "42", "2026-12-16T00:00:00Z", "ios-testflight.yml")
        self.assertEqual(
            MODULE.render([value]),
            (json.dumps([value], indent=2) + "\n").encode(),
        )


if __name__ == "__main__":
    unittest.main()
