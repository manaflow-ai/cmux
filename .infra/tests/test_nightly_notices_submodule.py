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

A signer job with no checkout (RFD 0217) passes instead when it admits its pool
producer's pack (`Admit this run's signing scripts`) before the check, and that
producer, one of its needs, runs `init-submodule.sh ghostty-next` before
`verify-app-bundle-licenses.sh --source-facts`
(docs/ci/nightly-workflow-notes/2026-12-14-signer-license-facts.md).
"""
import re
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # tests/ helpers beside this file (python3 -I adds no script dir)
from nightly_workflow_text import nightly_text, write_out_step_aliases  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
# recover-continue-pending-notarization.sh runs notarize-nightly-dmg.sh for each pending recovery.
CHECKERS = ("verify-app-bundle-licenses.sh", "notarize-nightly-dmg.sh", "resume-nightly-notarization.sh",
            "recover-continue-pending-notarization.sh")
INIT = "init-submodule.sh ghostty-next"
ADMIT = "name: Admit this run's signing scripts by their digest"
FACTS = "verify-app-bundle-licenses.sh --source-facts"
EXEMPT: set[str] = set()

text = write_out_step_aliases(nightly_text())
jobs_text = text[text.index("\njobs:\n"):]
blocks = dict(re.findall(r"^  ([A-Za-z0-9_-]+):\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", jobs_text, re.MULTILINE | re.DOTALL))


def live_lines(body: str) -> list[str]:
    return [line for line in body.splitlines() if not line.lstrip().startswith("#")]


def first(lines: list[str], needle: str) -> int | None:
    return next((i for i, line in enumerate(lines) if needle in line), None)


def facts_producers(body: str) -> list[str]:
    """The needs of this job that fetch ghostty-next and then write the license source facts."""
    match = re.search(r"^    needs: \[(.*)\]", body, re.MULTILINE)
    found = []
    for need in [n.strip() for n in match.group(1).split(",")] if match else []:
        lines = live_lines(blocks.get(need, ""))
        init, facts = first(lines, INIT), first(lines, FACTS)
        if init is not None and facts is not None and init < facts:
            found.append(need)
    return found


failures = []
checked = []
for name, body in blocks.items():
    if name in EXEMPT:
        continue
    lines = live_lines(body)
    uses = [i for i, line in enumerate(lines) if any(c in line for c in CHECKERS)]
    if not uses:
        continue
    checked.append(name)
    inits = [i for i, line in enumerate(lines) if INIT in line]
    admit = first(lines, ADMIT)
    if admit is not None and admit < uses[0] and len(facts_producers(body)) == 1:
        continue
    if not inits or inits[0] > uses[0]:
        failures.append(f"{name} runs the license check without first running `{INIT}`")

for name in ("build-sign-notarize-nightly", "recover-nightly-next-notarization", "sign-live-code-variant"):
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
