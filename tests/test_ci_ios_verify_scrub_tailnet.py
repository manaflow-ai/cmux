#!/usr/bin/env python3
"""ios_verify: a tailnet address quoted from a cmux-ci error never reaches the public proof (cmux#66329 at 1266a338)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402


class ScrubTailnetTest(unittest.TestCase):
    def test_controller_url_is_scrubbed(self) -> None:
        body = "check a job with `cmux-ci status ID` and the queue at http://100.89.225.106:18765/status before"
        out = ios_verify.scrub_hosts(body, [])
        self.assertNotIn("100.89", out)
        self.assertIn("the queue at a fleet host before", out)

    def test_bare_address_is_scrubbed(self) -> None:
        self.assertEqual(ios_verify.scrub_hosts("on 100.64.0.1 now", []), "on a fleet host now")

    def test_other_numbers_stay(self) -> None:
        for s in ("v100.89.225", "1100.89.1.2", "100.200.1.2", "10.0.0.1", "passed 100.0%"):
            self.assertEqual(ios_verify.scrub_hosts(s, []), s)


if __name__ == "__main__":
    unittest.main()
