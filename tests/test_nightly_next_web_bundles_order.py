#!/usr/bin/env python3
"""build-nightly-app installs the cmux-next web bundles before the Release build.

The bundles are build output since cx-vn5, and the Release build's first phase
refuses an app without them, so the bundle steps and their Bun and Node setup
must come before "Build nightly app (Release)".

They may come after the Rust helper builds. optchat-chief compiles the memory
inspector page in, and nightly-next run 37654121454 failed (exit 101) building
the Chief before the bundles on a commit without that page. The page is build
output (RFD 0048): the Chief build generates its own copy (build-optchat-chief.sh,
handed to cargo as OPTCHAT_INSPECTOR_PAGE), so it reads nothing the bundle
steps write. This test keeps both halves of that true.
"""

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import write_out_step_aliases  # noqa: E402
INSPECTOR = "Native/OptChat/optchat-chief/inspector/index.html"

BUNDLE_STEPS = (
    "Set up Bun (cmux-next web bundles)",
    "Setup Node (cmux-next web bundles)",
    "Build the web bundles (cmux-next)",
)
RELEASE_BUILD = "Build nightly app (Release)"


def job_steps(text, job):
    match = re.search(rf"^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text, re.MULTILINE | re.DOTALL)
    assert match, f"nightly.yml has no {job} job"
    steps = []
    for chunk in re.split(r"^      - ", match.group(1), flags=re.MULTILINE)[1:]:
        name = re.match(r"name: (.+)", chunk)
        steps.append((name.group(1).strip() if name else "", chunk))
    return steps


failures = []
names = [name for name, _ in job_steps(write_out_step_aliases(WORKFLOW.read_text()), "build-nightly-app")]
for step in (*BUNDLE_STEPS, RELEASE_BUILD):
    if step not in names:
        failures.append(f"build-nightly-app has no step {step!r}")
if not failures:
    last_bundle = max(names.index(step) for step in BUNDLE_STEPS)
    if last_bundle > names.index(RELEASE_BUILD):
        failures.append(f"the web bundle steps must come before {RELEASE_BUILD!r}")

tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--error-unmatch", INSPECTOR],
                         capture_output=True, text=True)
if tracked.returncode == 0:
    failures.append(f"{INSPECTOR} is committed; it is build output (RFD 0048)")
chief = (ROOT / "scripts" / "cmux-next" / "build-optchat-chief.sh").read_text()
if 'OPTCHAT_INSPECTOR_PAGE="$inspector_page"' not in chief \
        or '"$repo_root/scripts/cmux-next/build-optchat-inspector-web.sh" --out "$inspector_dir"' not in chief:
    failures.append("build-optchat-chief.sh must generate its own inspector page and hand cargo its path")

if failures:
    print("FAIL: nightly web bundles order\n  " + "\n  ".join(failures))
    sys.exit(1)
print("PASS: nightly web bundles order")
