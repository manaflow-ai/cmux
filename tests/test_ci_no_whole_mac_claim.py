#!/usr/bin/env python3
"""No CI job holds a whole Mac (detector: WHOLE_MAC_CLAIM).

Leo, 2026-12-09: "No CI job holds a whole Mac, GUI or VM included". RFD 0106 (step 9) packs every job by cores and
RAM: a display job takes one GUI user session, a VM job one of 2 VM slots plus its cores and RAM, a signing job the
signing slot (glaeda SIGNING_SLOT, manaflow-ai/cmux-ci scripts/glaeda-cmux-runner-hook). A class or script runs
alone only with a measurement in the RFD that shows it must.

`--class exclusive` is how a workflow asks the build controller for a measurement. What it holds is the
controller's decision (cmuxterm-hq build-fleet/cmd/controller/measure_cores_reservation.go):
- a relative-timing script (the timing audit's group b, build-fleet/data/measure-kinds.json) becomes a cores/RAM
  reservation on a shared Mac (class isolated, CMUX_CI_MEASURE_RESERVED=CORES:GIB), unless the step is pinned with
  --pin-strict to one worker;
- an absolute-timing script (group c) keeps an empty host: that is the RFD's evidence carve-out;
- a read-back that gives no number (group a) asks light; it never needs `--class exclusive`.

This test fails when:
1. a workflow step's name says it claims or holds a whole Mac (or mini);
2. a `--class exclusive` claim runs a script that is in neither RESERVED nor ABSOLUTE_TIMING (a read-back, or a new
   script nobody classified);
3. a workflow's whole-host claims (ABSOLUTE_TIMING scripts, and RESERVED ones it pins with --pin-strict) grow past
   WHOLE_HOST_CLAIMS. Counts only go down.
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
SCRIPT = re.compile(r"--script[ =]\"?(scripts/measure/[A-Za-z0-9_./-]+\.sh)")

# Group b, which the controller turns into a cores/RAM reservation (relativeTimingScripts).
RESERVED = {
    "scripts/measure/acpmux-overhead.sh",
    "scripts/measure/split-spring.sh",
    "scripts/measure/tab-switch.sh",
}
# Group c, absolute timing on an empty host: RFD 0106's evidence carve-out (the timing audit, hq#41307).
ABSOLUTE_TIMING = {
    "scripts/measure/interaction-latency-linux.sh",  # a Linux worker, not a Mac
    "scripts/measure/perf-bench.sh",
    "scripts/measure/rivals.sh",
    "scripts/measure/screen-share-vs-pair.sh",  # a pinned two-Mac pair measures the presented frame
    "scripts/measure/screen-stream-eval.sh",
}

# Whole-host claims left, 2026-12-10. Frozen: a new one fails; lower a count when a site moves.
WHOLE_HOST_CLAIMS = {
    "cmux-next-perf-bench.yml": 1,
    "cmux-next-web-perf.yml": 1,  # the head side pins --pin-strict to the base side's worker
    "nightly-interaction-latency.yml": 1,
    "rivals-nightly.yml": 1,
    "screen-share-ultra-presented.yml": 1,
    "screen-stream-eval.yml": 1,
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


def exclusive_claims(text: str) -> list[tuple[int, str, bool]]:
    """(line, script, pinned) for each `--class exclusive` call; the call runs to the first line without a `\\`."""
    lines = text.splitlines()
    out = []
    for i, line in enumerate(lines):
        if not EXCLUSIVE.search(line):
            continue
        call = [line]
        j = i
        while lines[j].rstrip().endswith("\\") and j + 1 < len(lines):
            j += 1
            call.append(lines[j])
        joined = "\n".join(call)
        m = SCRIPT.search(joined)
        script = m.group(1) if m else "(script in a variable)"
        # A pin set before the call reaches it through the target array: look back a few lines too.
        context = "\n".join(lines[max(0, i - 6):j + 1])
        out.append((i + 1, script, "--pin-strict" in context))
    return out


def whole_host_counts() -> tuple[dict[str, int], list[str]]:
    counts: dict[str, int] = {}
    unclassified = []
    for path in workflow_files():
        for n, script, pinned in exclusive_claims(path.read_text(encoding="utf-8")):
            if script in ABSOLUTE_TIMING or (script in RESERVED and pinned):
                counts[path.name] = counts.get(path.name, 0) + 1
            elif script not in RESERVED:
                unclassified.append(f"{path.relative_to(ROOT)}:{n}: {script}")
    return counts, unclassified


class NoWholeMacClaim(unittest.TestCase):
    def test_no_step_claims_a_whole_mac(self) -> None:
        bad = []
        for path in workflow_files():
            for n, name in whole_mac_step_names(path.read_text(encoding="utf-8")):
                bad.append(f"{path.relative_to(ROOT)}:{n}: {name}")
        self.assertEqual(bad, [], "WHOLE_MAC_CLAIM: a step claims a whole Mac. Leo: \"No CI job holds a whole Mac, "
                         "GUI or VM included\" (RFD 0106). A signing job takes the signing slot (glaeda SIGNING_SLOT); "
                         "name the step for that:\n" + "\n".join(bad))

    def test_every_exclusive_claim_is_a_reservation_or_a_carve_out(self) -> None:
        _, unclassified = whole_host_counts()
        self.assertEqual(unclassified, [], "WHOLE_MAC_CLAIM: `--class exclusive` with a script the controller does "
                         "not reserve by cores/RAM and RFD 0106 does not carve out. A read-back that gives no number "
                         "asks `--class light`; a timing script joins relativeTimingScripts (hq measure_cores_"
                         "reservation.go) and RESERVED here:\n" + "\n".join(unclassified))

    def test_whole_host_claims_only_go_down(self) -> None:
        counts, _ = whole_host_counts()
        grown = {name: n for name, n in counts.items() if n > WHOLE_HOST_CLAIMS.get(name, 0)}
        self.assertEqual(grown, {}, "WHOLE_MAC_CLAIM: a new whole-host claim (RFD 0106: pack by cores/RAM; a "
                         "carve-out needs its interference measurement in the RFD): " + repr(grown))

    def test_detector_sees_each_shape(self) -> None:
        sample = "      - name: Claim the whole Mac for signing\n        run: true\n"
        self.assertEqual(len(whole_mac_step_names(sample)), 1)
        self.assertEqual(whole_mac_step_names("      - name: Claim the signing slot\n"), [])
        readback = '"$client" run --class exclusive --display \\\n  --script "$script" --ref "$REF"\n'
        self.assertEqual(exclusive_claims(readback), [(1, "(script in a variable)", False)])
        pinned = ('target=(--target-worker "$w" --pin-strict)\n"$client" run --class exclusive --measurement \\\n'
                  '  --script scripts/measure/split-spring.sh ${target[@]}\n')
        self.assertEqual(exclusive_claims(pinned), [(2, "scripts/measure/split-spring.sh", True)])
        self.assertEqual(exclusive_claims('"$c" run --class light --script scripts/measure/x.sh\n'), [])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
