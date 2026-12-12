#!/usr/bin/env python3
"""The nightly's bundle step requests its own cmux-tui tree when it has neither tree nor fallback.

Called by request-tree-publish.test.sh. The step is read as text here: a shell test that names it is taken to
run it (scripts/ci/guard_step_inputs.py), and the step runs strip-release-bundle.sh, whose walk of the app
bundle made the test a whole-tree command (check-pool-whole.txt, after #66285).
"""

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
STEP = ROOT / "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"

text = STEP.read_text(encoding="utf-8")
if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if "request-tree-publish.sh" not in text or "request_own_tree || exit 1" not in text:
        sys.exit("FAIL: the bundle step must request the tree when it has neither tree nor fallback")
