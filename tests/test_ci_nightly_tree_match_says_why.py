#!/usr/bin/env python3
"""NIGHTLY_TREE_MATCH says why it found no published own tree.

Runs 48370324090 and 48382413235 (2026-12-09) logged only "no commit within the resolver's bounds has its
own tree published" and then waited 30 min on a tree an hour from publishing: resolve-tree-pending.sh threw
away the search's stderr (pin-cmux-tui.sh resolve-newest-published), which says what it checked and why
nothing matched (cmux#78750). The step now warns with the search's first "error:" line and logs its tail.

This runs the real resolve-tree-pending.sh in a scratch git repo with a stub pin-cmux-tui.sh and tree-key
script: a search that fails must surface its error line and tail; one that matches must not warn.

Run: python3 tests/test_ci_nightly_tree_match_says_why.py (about a second; needs bash and git).
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/resolve-tree-pending.sh"
KEY = "a" * 40
SOURCE = "b" * 40

PIN_STUB = """#!/usr/bin/env bash
case "$1" in
  verify-key) exit 1 ;;
  tree-publisher) echo building ;;
  resolve-newest-published)
    if [[ "${STUB_MATCH:-}" == 1 ]]; then echo "source_commit=%s"; exit 0; fi
    echo "searched 50 commits, 7 distinct trees" >&2
    echo "skip c0ffee: tree not published" >&2
    echo "error: no commit within 50 commits and 24 h has its own tree published (7 trees checked)" >&2
    exit 1 ;;
  *) echo "stub: unexpected $*" >&2; exit 9 ;;
esac
""" % SOURCE

KEY_STUB = "print('%s')\n" % KEY


def run_step(match: bool) -> tuple[int, str, str]:
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp) / "repo"
        (repo / "scripts/ci/nightly-steps").mkdir(parents=True)
        (repo / "scripts/cmux-next").mkdir(parents=True)
        shutil.copy(SCRIPT, repo / "scripts/ci/nightly-steps/resolve-tree-pending.sh")
        (repo / "scripts/cmux-next/pin-cmux-tui.sh").write_text(PIN_STUB)
        (repo / "scripts/ci/cmux_tui_tree_key.py").write_text(KEY_STUB)
        git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(git[:3] + ["init", "-q"], check=True)
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["commit", "-qm", "tip"], check=True)
        tip = subprocess.run(git[:3] + ["rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
        out = Path(tmp) / "output"
        summary = Path(tmp) / "summary"
        env = {k: v for k, v in os.environ.items() if not k.startswith(("NIGHTLY_", "CMUX_TUI_TREE"))}
        env.update(TIP_SHA=tip, GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(summary), GH_TOKEN="",
                   STUB_MATCH="1" if match else "")
        result = subprocess.run(["bash", "scripts/ci/nightly-steps/resolve-tree-pending.sh"], cwd=repo, env=env,
                                capture_output=True, text=True, timeout=120)
        return result.returncode, result.stdout + result.stderr, out.read_text() if out.exists() else ""


def test_a_failed_match_search_says_why() -> None:
    rc, log, output = run_step(match=False)
    assert rc == 0, log
    assert ("::warning title=cmux-tui tree (NIGHTLY_TREE_MATCH)::no published own tree for any commit the resolver "
            "searched: error: no commit within 50 commits and 24 h has its own tree published (7 trees checked)") in log, log
    for line in ("searched 50 commits, 7 distinct trees", "skip c0ffee: tree not published"):
        assert f"  match search: {line}" in log, (line, log)
    assert "tree_pending=true" in output, output


def test_a_matched_search_does_not_warn() -> None:
    rc, log, output = run_step(match=True)
    assert rc == 0, log
    assert "NIGHTLY_TREE_MATCH)::" not in log and "match search:" not in log, log
    assert "tree_pending=false" in output, output
    assert SOURCE[:12] in log, log


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
