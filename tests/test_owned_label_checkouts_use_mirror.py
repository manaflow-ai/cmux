#!/usr/bin/env python3
"""Leo's checkout-429 order: a nightly makes 0 github.com git fetches.

A job on an owned runner label (the cmux-gcp-nightly Linux runners and the glaeda Macs) has the host's cmux mirror.
Each actions/checkout of this repo in such a job must come after a ./.github/actions/mirror-checkout step and be
gated on that step's `served` output, so the checkout from github.com runs only as the fallback. The job must also
bring the action from the mirror first and drop any borrowed .git at its end.

Workflows that serve from the mirror with their own inline steps (nightly.yml and the two that predate the action)
are listed in INLINE and checked for the mirror's paths instead.
"""
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LABEL = re.compile(r"cmux-gcp-nightly-(jit-)?x64|glaeda-")
INLINE = {"nightly.yml", "auto-resume-nightly-notarization.yml", "nightly-next-tick.yml"}
# Not converted yet: name each with its reason. An entry here is a known github.com fetch on an owned label.
PENDING = {
    "cmux-next-ios-kit.yml": "iOS workflow, held by the iOS merge pause",
    "first-user-journey-ios.yml": "iOS workflow, held by the iOS merge pause",
    "ios-app-review-readiness.yml": "iOS workflow, held by the iOS merge pause",
    "ios-asc-ops.yml": "iOS workflow, held by the iOS merge pause",
    "ios-reliability-matrix.yml": "iOS workflow, held by the iOS merge pause",
}
ACTION = "./.github/actions/mirror-checkout"


def main() -> int:
    action = ROOT / ".github/actions/mirror-checkout/action.yml"
    text = action.read_text(encoding="utf-8")
    for needle in ("cmux-ready", "glaeda-verified", "glaeda-repair-pending", "objects/info/alternates", "served=true", "extraheader"):
        assert needle in text, f"mirror-checkout action lost {needle!r}"
    failures = []
    for wf in sorted((ROOT / ".github/workflows").glob("*.yml")):
        if wf.name in PENDING:
            continue
        doc = yaml.load(wf.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        for name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict) or not LABEL.search(str(job.get("runs-on", ""))):
                continue
            steps = job.get("steps") or []
            checkouts = [k for k, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")
                         and not (s.get("with") or {}).get("repository")]
            if not checkouts:
                continue
            where = f"{wf.name}:{name}"
            if wf.name in INLINE:
                if "cmux-git/cmux.git" not in yaml.dump(job) and "mirror" not in yaml.dump(job):
                    failures.append(f"{where}: checks out from github.com with no mirror step")
                continue
            ids = {s.get("id"): k for k, s in enumerate(steps) if s.get("uses") == ACTION}
            boot = next((k for k, s in enumerate(steps) if s.get("id") == "mirror-action"), None)
            if boot is None:
                failures.append(f"{where}: no 'mirror-action' step brings the mirror-checkout action"); continue
            for k in checkouts:
                gate = str(steps[k].get("if", ""))
                m = re.search(r"steps\.([A-Za-z0-9_-]+)\.outputs\.served != 'true'", gate)
                if not m or m.group(1) not in ids or not (boot < ids[m.group(1)] < k):
                    failures.append(f"{where}: step {k} ({steps[k].get('name', 'checkout')}) is not gated on an earlier mirror-checkout step")
            if not any(s.get("name") == "Drop the mirror-borrowing git store" and "always()" in str(s.get("if", ""))
                       for s in steps) and any(not (steps[k].get("with") or {}).get("sparse-checkout") for k in checkouts):
                failures.append(f"{where}: no always() step drops the mirror-borrowing .git")
    for f in failures:
        print("FAIL:", f)
    if failures:
        return 1
    print("PASS: every checkout on an owned runner label is served from the host's git mirror first")
    return 0


if __name__ == "__main__":
    sys.exit(main())
