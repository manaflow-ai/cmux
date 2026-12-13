#!/usr/bin/env python3
"""Every JSON allowlist in tests/ has each key once in each object (tests/allowlist_json.py says why).

The loop covers every tests/*.json: those whose reader stays on plain json (tests/allowlist_json.py names the seven
and says why) and any added later.
"""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import allowlist_json  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
# Each by name, so the change router runs this test when one of them changes (it maps a test to the paths it names).
ALLOWLISTS = (
    "tests/ci_label_providers.json",
    "tests/classic-cloud-route-allowlist.json",
    "tests/dev_nightly_parity_allowlist.json",
    "tests/egress_seeded.json",
    "tests/egress_ungated.json",
    "tests/fleet-rule-allowlist.json",
    "tests/pr-lane-exemptions.json",
    "tests/send-path-cap-allowlist.json",
    "tests/short-timeout-allowlist.json",
    "tests/upload_artifact_retention_allowlist.json",
)


class AllowlistJson(unittest.TestCase):
    def test_every_allowlist_is_named_here(self) -> None:
        on_disk = sorted(str(p.relative_to(ROOT)) for p in (ROOT / "tests").glob("*.json"))
        self.assertEqual(on_disk, sorted(ALLOWLISTS),
                         "every top-level tests/*.json is checked as an allowlist (each key once per object): name a new "
                         "one in ALLOWLISTS (or drop a removed one) so this test runs when it changes; put a test fixture "
                         "in a folder under tests/ instead")

    def test_every_allowlist_lists_each_key_once(self) -> None:
        for rel in ALLOWLISTS:
            with self.subTest(path=rel):
                allowlist_json.load(ROOT / rel)

    def test_a_key_given_twice_is_refused_at_any_depth(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for text in ('{"files": {"a": {"count": 1}, "a": {"count": 2}}}',
                         '{"files": {"a": {"count": 1, "count": 2}}}',
                         '{"about": "x", "about": "y"}'):
                path = Path(tmp) / "allow.json"
                path.write_text(text)
                with self.assertRaisesRegex(allowlist_json.DuplicateKey, r"allow\.json: the key '\w+' is listed twice"):
                    allowlist_json.load(path)

    def test_distinct_keys_load_as_json_does(self) -> None:
        text = '{"files": {"a": {"count": 1}, "b": {"count": 2}}, "list": [{"a": 1}, {"a": 2}]}'
        self.assertEqual(allowlist_json.loads(text),
                         {"files": {"a": {"count": 1}, "b": {"count": 2}}, "list": [{"a": 1}, {"a": 2}]})


if __name__ == "__main__":
    unittest.main()
