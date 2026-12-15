#!/usr/bin/env python3
"""Every nightly.yml job that runs the app license check initializes ghostty-next.

scripts/verify-app-bundle-licenses.sh runs toolchain_notices.py check-repo, and
that reads ghostty-next/build.zig.zon (the Zig minimum). The job checkouts use
submodules: false. build-sign-notarize-nightly initializes ghostty-next, but
recover-nightly-next-notarization did not. So every build that Apple accepted
after its run stopped waiting failed the check with "ghostty-next/build.zig.zon:
missing" and was skipped as "Apple did not accept" (runs 38625732642 through
38659284357 on 2026-10-14). The nightly-next feed did not move although Apple
had accepted, stapled and launch-tested each build.
"""
import re
import sys
from pathlib import Path
from nightly_workflow_text import nightly_text, write_out_step_aliases

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
CHECKERS = ("verify-app-bundle-licenses.sh", "notarize-nightly-dmg.sh", "resume-nightly-notarization.sh")
INIT = "init-submodule.sh ghostty-next"
EXEMPT: set[str] = set()

text = write_out_step_aliases(nightly_text())
jobs_text = text[text.index("\njobs:\n"):]
blocks = dict(re.findall(r"^  ([A-Za-z0-9_-]+):\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", jobs_text, re.MULTILINE | re.DOTALL))

failures = []
checked = []
for name, body in blocks.items():
    if name in EXEMPT:
        continue
    lines = [line for line in body.splitlines() if not line.lstrip().startswith("#")]
    uses = [i for i, line in enumerate(lines) if any(c in line for c in CHECKERS)]
    if not uses:
        continue
    checked.append(name)
    inits = [i for i, line in enumerate(lines) if INIT in line]
    # A signer with no checkout downloads the signer kit instead: its pool job ran
    # the init and packed the source facts (docs/ci/nightly-workflow-notes/2026-12-14-signer-license-facts.md).
    for i, line in enumerate(lines):
        kit = re.search(r"name: Download the signer's scripts \(([A-Za-z0-9_-]+) packed them\)", line)
        if not kit:
            continue
        producer = blocks.get(kit.group(1), "")
        if INIT in producer and "verify-app-bundle-licenses.sh --source-facts" in producer:
            inits.append(i)
        else:
            failures.append(f"{name} downloads the signer kit from {kit.group(1)}, which does not run `{INIT}` and pack the license source facts")
    inits.sort()
    if not inits or inits[0] > uses[0]:
        failures.append(f"{name} runs the license check without first running `{INIT}` or downloading the signer kit")

for name in ("build-sign-notarize-nightly", "recover-nightly-next-notarization"):
    if name not in checked:
        failures.append(f"{name} no longer runs the license check; update this test")

# cmux NEXT RCs (rc/**) run the same license check: the init step must not be gated to nightly-next alone
# (rc/v2.0.0 run 48045073524 failed "ghostty-next/build.zig.zon: missing" after Apple accepted the build).
for match in re.finditer(r"name: Initialize cmux-next notices submodule\n\s+(?:#.*\n\s+)*if: (.*)\n", text):
    if "rc/" not in match.group(1):
        failures.append(f"the ghostty-next init step is gated to `{match.group(1)}`; rc/** RC builds need it too")

if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if failures:
        print("FAIL: nightly notices submodule\n  " + "\n  ".join(failures))
        sys.exit(1)
    print(f"PASS: nightly notices submodule ({', '.join(checked)})")
