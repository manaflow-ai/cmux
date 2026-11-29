#!/usr/bin/env python3
"""Every scripts/ci/cargo-groups.sh caller passes its longest group (cmux-tui) first.

cargo-groups.sh assumes group 1 is the critical path: under the giant reserve (GIANT_RESERVE_TO_GROUP_1) group 1
gets every spare token and each other group one. #59033 (RFD 0131) put the 4 s cmux-launch-preread group first in
the darwin legs, so on the 8-core nightly VM the darwin leg logged "CARGO_BUILD_JOBS=5 for group 1, 1 each for the
others": preread took the 5 tokens and cmux-tui built at one job, 4,820 s (run 46213756130, 11-29 02:00Z) and
4,417 s (run 46218316524) against 1,544 s on 16 cores at 01:00Z. That left nightly-next without a tree for its
capabilities change (32256f06c) for about 3 h. This detector reads each caller's first group label.

Run: python3 tests/test_cargo_groups_lead_is_critical_path.py
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CALLERS = {
    "scripts/ci/macos-cross.sh": None,
    "scripts/ci/cmux-tui-mac-cargo-builds.sh": None,
    ".github/workflows/cmux-tui-build-package.yml": None,
}
CALL = re.compile(r'cargo-groups\.sh"? "[^"]+" "\$t" \\\n\s*("[^"]*"|\S+)')


def lead_labels(text: str) -> list[str]:
    return [m.group(1) for m in CALL.finditer(text)]


def main() -> int:
    bad = []
    for rel in CALLERS:
        text = (ROOT / rel).read_text()
        labels = lead_labels(text)
        if not labels:
            bad.append(f"{rel}: no cargo-groups.sh call found (update this detector)")
        for label in labels:
            # The musl caller names its lead group through $lead_bins, which starts with cmux-tui.
            if label == '"$lead_bins"':
                if 'lead_bins="cmux-tui ' not in text:
                    bad.append(f"{rel}: lead_bins does not start with cmux-tui")
                continue
            if not label.startswith('"cmux-tui '):
                bad.append(f"{rel}: group 1 is {label}, not the cmux-tui group (the critical path)")
    for line in bad:
        print("FAIL:", line, file=sys.stderr)
    if not bad:
        print(f"ok: {len(CALLERS)} cargo-groups.sh callers lead with cmux-tui")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
