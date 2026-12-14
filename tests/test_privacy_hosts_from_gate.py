#!/usr/bin/env python3
"""scripts/privacy_hosts_from_gate.py keeps each host to one row in docs/privacy.md.

A host moved into cmux-egress/hosts.txt gets its row in the generated "The app connects to" table; an older
hand-kept row for it elsewhere in the doc (an opens row) would list it twice, and tests/test_outbound_hosts.py
fails "listed twice" (#63448 left three: auth.openai.com, auth.x.ai, openrouter.ai). Rendering drops that row.

Kept apart from tests/test_egress_gate.py on purpose: that file is one of the egress guard's RULES, and editing it
makes a pull request's scan read the whole tree.

Run it: python3 tests/test_privacy_hosts_from_gate.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import privacy_hosts_from_gate as gate_doc  # noqa: E402


class PrivacyHostsFromGate(unittest.TestCase):
    def test_rendering_drops_an_opens_row_for_a_connects_host(self):
        hosts = [gate_doc.Host("auth.cmux.dev", "sign-in", "a code", "on sign-in", "sign out")]
        doc = (f"{gate_doc.BEGIN}\n{gate_doc.END}\n\n| `auth.cmux.dev` | opens | sign-in page |\n"
               "| `docs.cmux.dev` | opens | docs |\n")
        out = gate_doc.render(doc, hosts)
        self.assertEqual(out.count("`auth.cmux.dev`"), 1)
        self.assertIn("| `auth.cmux.dev` | connects |", out)
        self.assertIn("| `docs.cmux.dev` | opens | docs |", out)
        self.assertEqual(gate_doc.render(out, hosts), out)

    def test_the_doc_lists_no_generated_host_twice(self):
        doc = gate_doc.DOC.read_text()
        for h in gate_doc.read_hosts(gate_doc.HOSTS.read_text()):
            self.assertEqual(doc.count(f"| `{h.host}` |"), 1, f"{h.host}: one row in {gate_doc.DOC.name}")


if __name__ == "__main__":
    unittest.main()
