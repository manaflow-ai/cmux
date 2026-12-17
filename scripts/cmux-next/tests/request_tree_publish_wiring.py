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

NIGHTLY = ROOT / ".github/workflows/nightly.yml"

text = STEP.read_text(encoding="utf-8")


def prefetch_step(workflow: str) -> str:
    """The text of nightly.yml's "Prefetch the cmux-tui client while the tree publishes" step."""
    start = workflow.index("name: Prefetch the cmux-tui client while the tree publishes")
    return workflow[start:workflow.index("\n      - ", start)]


if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if "request-tree-publish.sh" not in text or "request_own_tree || exit 1" not in text:
        sys.exit("FAIL: the bundle step must request the tree when it has neither tree nor fallback")
    # RC Intel dry run 49240190172 (2026-12-14): an RC build asks for its universal tree beside the compile, not
    # 42 min later in the bundle step, and the step that asks has a token that may dispatch (the job's own is
    # actions: read; its dispatch answered HTTP 403 "Resource not accessible by integration").
    # app-prefetch-pending-cmux-tui.sh (the CI copy) makes the request; cmux-infra's
    # test_ci_nightly_prefetch_requests_universal_tree.py checks it.
    step = prefetch_step(NIGHTLY.read_text(encoding="utf-8"))
    if "GH_TOKEN_SPARES:" not in step or "secrets.CI_POOL_TOKEN_1" not in step:
        sys.exit("FAIL: the prefetch step needs GH_TOKEN_SPARES (pool tokens that may dispatch) for request-tree-publish.sh")
