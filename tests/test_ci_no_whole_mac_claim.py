#!/usr/bin/env python3
"""No CI job holds a whole Mac (detector: WHOLE_MAC_CLAIM).

Leo, 2026-12-09: "No CI job holds a whole Mac, GUI or VM included". RFD 0106 packs
jobs by cores and RAM. A signing job takes a signing slot: glaeda's SIGNING_SLOT
(manaflow-ai/cmux-ci scripts/glaeda-cmux-runner-hook) admits it at its measured
cores/RAM plus the per-Mac signer token, and trusted jobs keep running beside it.
The nightly run that prompted this showed a step "Claim the whole Mac for
signing" on nightly-next-one, which held 15/15 units of its Mac.

This test fails when:
1. a workflow step's name says it claims or holds a whole Mac (or mini);
2. a workflow adds a `--class exclusive` claim (glaeda's whole-Mac class)
   beyond the measurement sites listed in EXCLUSIVE_MEASUREMENTS below, which
   are known and tracked to move to packed measurement slots. A count may only
   go down; lower it here when a site moves.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

WHOLE_MAC = re.compile(r"\bwhole[ -](mac|mini)\b", re.IGNORECASE)
STEP_NAME = re.compile(r"^\s*(?:-\s+)?name:\s*(.+?)\s*$")
EXCLUSIVE = re.compile(r"--class[ =]exclusive\b")

# Measurement and GUI steps that still ask glaeda for the whole Mac
# (2026-12-09). Frozen: a new site fails, a removed one should lower its count.
EXCLUSIVE_MEASUREMENTS = {
    "acpmux-harness-parity-nightly.yml": 1,
    "chat-move-nightly-readback.yml": 1,
    "cmux-next-perf-bench.yml": 1,
    "cmux-next-scale-fixture.yml": 1,
    "cmux-next-split-table.yml": 1,
    "cmux-next-tab-switch.yml": 2,
    "cmux-next-web-perf.yml": 1,
    "first-run-setup-check.yml": 1,
    "nightly-interaction-latency.yml": 1,
    "rivals-nightly.yml": 1,
    "screen-stream-eval.yml": 1,
    "stable-next.yml": 1,
}


def workflow_files() -> list[Path]:
    return sorted(p for p in WORKFLOWS.iterdir() if p.suffix in (".yml", ".yaml"))


def whole_mac_step_names(text: str) -> list[tuple[int, str]]:
    found = []
    for n, line in enumerate(text.splitlines(), 1):
        m = STEP_NAME.match(line)
        if m and WHOLE_MAC.search(m.group(1)):
            found.append((n, m.group(1)))
    return found


def exclusive_counts() -> dict[str, int]:
    counts = {}
    for path in workflow_files():
        n = len(EXCLUSIVE.findall(path.read_text(encoding="utf-8")))
        if n:
            counts[path.name] = n
    return counts


class NoWholeMacClaim(unittest.TestCase):
    def test_no_step_claims_a_whole_mac(self) -> None:
        bad = []
        for path in workflow_files():
            for n, name in whole_mac_step_names(path.read_text(encoding="utf-8")):
                bad.append(f"{path.relative_to(ROOT)}:{n}: {name}")
        self.assertEqual(bad, [], "WHOLE_MAC_CLAIM: a step claims a whole Mac. Leo: \"No CI job holds a whole Mac, "
                         "GUI or VM included\" (RFD 0106). A signing job takes the signing slot (glaeda SIGNING_SLOT); "
                         "name the step for that:\n" + "\n".join(bad))

    def test_no_new_exclusive_class_claim(self) -> None:
        grown = {name: n for name, n in exclusive_counts().items() if n > EXCLUSIVE_MEASUREMENTS.get(name, 0)}
        self.assertEqual(grown, {}, "WHOLE_MAC_CLAIM: `--class exclusive` holds a whole Mac (RFD 0106: pack by "
                         "cores/RAM). Ask for the job's own cores/RAM instead; these workflows add one: " + repr(grown))

    def test_detector_sees_the_old_step_name(self) -> None:
        sample = "      - name: Claim the whole Mac for signing\n        run: true\n"
        self.assertEqual(len(whole_mac_step_names(sample)), 1)
        self.assertEqual(whole_mac_step_names("      - name: Claim the signing slot\n"), [])
        self.assertEqual(len(EXCLUSIVE.findall('"$client" run --class exclusive --measurement')), 1)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
