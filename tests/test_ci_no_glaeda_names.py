#!/usr/bin/env python3
"""No runner label, pool name or route name may carry a `glaeda-` prefix or a `-glaeda` suffix, and the count only shrinks.

Leo, 2026-12-16: "BRO WHY DO WE STILL HAVE THE GLAEDA PREPEND LABELS GET RID OF THEM THE POINT OF GLAEDA IS NOT TO [mess up]
NAMING". Glaeda is the system that runs runners; it must not show up in their names. cmuxterm-hq RFD 0185 names the
replacements (mac-std, mac-light, mac-gui, mac-ios-sim, mac-nightly, mac-gateway, then the cmux-* words).

tests/test_ci_glaeda_label_ratchet.py holds workflow runs-on. This test holds everything else that routes: the pool
map (.github/runners.json), the single-host table and every workflow line. A file may only name fewer glaeda-* labels than .github/glaeda-name-baseline.json says; a file not in the
baseline names none. Removing a name means lowering its file's count in the same PR; the goal is an empty baseline.
Tool names (glaeda-gh, glaeda-route, glaeda-cmux-runner ...) are not labels and are not counted.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / ".github" / "glaeda-name-baseline.json"
GUARD = "[deterministic guard]"

# A runner label, pool or route name: glaeda-<class word>..., or <host>-glaeda[-N] (a runner name).
LABEL = re.compile(
    r"glaeda-(?:root|side|std|light|small|class|gui|session|nightly|gateway|ios-sim|display|xl|sim|promote|signing|"
    r"trusted|fast|dev|aws|runner|ram|cores|macos|mini|dedicated|hq)\b[\w.-]*"
    r"|(?<![\w])[a-z0-9][a-z0-9.]*-glaeda(?:-\d+)?(?![\w-])"
)
# cmux-owned files only. scripts/ci is cmux-infra's (cmux jobs lay ci-stable's copy over it at run time), so a count
# of it here moves whenever cmux-infra lands, not when this tree changes: cmux#85353's first run went red on
# scripts/ci/owned_pool_rescue.py (baseline 0, laid copy 6). cmux-infra holds that half of the ratchet.
SCAN = (".github/workflows", ".github/runners.json", ".github/single-host-fallbacks.json")


def counts(root: Path = ROOT) -> dict[str, int]:
    found: dict[str, int] = {}
    for entry in SCAN:
        base = root / entry
        files = [base] if base.is_file() else sorted(p for p in base.rglob("*") if p.is_file())
        for path in files:
            if path.suffix not in {".py", ".yml", ".yaml", ".json", ".sh", ".js", ".mjs", ".cjs", ".rb"}:
                continue
            rel = path.relative_to(root).as_posix()
            if "/fixtures/" in rel or "/test_" in rel:
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError):
                continue
            n = len(LABEL.findall(text))
            if n:
                found[rel] = n
    return found


class NoGlaedaNames(unittest.TestCase):
    def setUp(self):
        self.baseline = json.loads(BASELINE.read_text(encoding="utf-8"))
        self.now = counts()

    def test_no_file_gains_a_glaeda_name(self):
        grew = {f: (self.baseline.get(f, 0), n) for f, n in self.now.items() if n > self.baseline.get(f, 0)}
        self.assertEqual(grew, {}, f"{GUARD} a glaeda-* prefix or -glaeda suffix in a label, pool or route name "
                                   "(file: baseline, now). Name the plain mac-*/cmux-* label instead (RFD 0185).")

    def test_baseline_only_shrinks(self):
        stale = {f: (b, self.now.get(f, 0)) for f, b in self.baseline.items() if self.now.get(f, 0) < b}
        self.assertEqual(stale, {}, f"{GUARD} fewer glaeda names than the baseline allows: lower these entries in "
                                    ".github/glaeda-name-baseline.json (file: baseline, now)")


if __name__ == "__main__":
    unittest.main()
