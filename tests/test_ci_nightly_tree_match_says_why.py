#!/usr/bin/env python3
"""A NEXT nightly builds the tip, never an older commit (the in-run tree, RFD 0021).

Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest". NIGHTLY 48498047494 built
928c09221117, the newest commit whose cmux-tui tree was published (NIGHTLY_TREE_MATCH), not the tip ba2183c843d9.
resolve-tree-pending.sh now leaves the tip pending whenever its tree is not published or cannot be read: the
bundle step installs the tip's tree if it publishes in time, else the client set the run built from the tip.

This runs the real resolve-tree-pending.sh in a scratch git repo with a stub pin-cmux-tui.sh and tree-key script.
An older published tree, a publisher that ended or is stuck, and a read failure all keep the tip pending with
source_commit= the tip and no fallback; the older-commit search (resolve-newest-published) is never called.
A published tip's tree is not pending (the resolver step takes the tip).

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
OLDER = "b" * 40

PIN_STUB = """#!/usr/bin/env bash
case "$1" in
  verify-key) exit "${STUB_VERIFY:-1}" ;;
  tree-publisher) echo "${STUB_PUBLISHER:-building}" ;;
  resolve-newest-published) echo "CALLED resolve-newest-published" >&2; echo "source_commit=%s"; exit 0 ;;
  *) echo "stub: unexpected $*" >&2; exit 9 ;;
esac
""" % OLDER

KEY_STUB = "print('%s')\n" % KEY


def run_step(**stub: str) -> tuple[int, str, str, str]:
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
        subprocess.run(git + ["commit", "-qm", "base"], check=True)
        subprocess.run(git + ["commit", "-qm", "tip", "--allow-empty"], check=True)
        tip = subprocess.run(git[:3] + ["rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
        out = Path(tmp) / "output"
        summary = Path(tmp) / "summary"
        env = {k: v for k, v in os.environ.items() if not k.startswith(("NIGHTLY_", "CMUX_TUI_TREE", "STUB_"))}
        event = Path(tmp) / "event.json"
        event.write_text('{"inputs": {"rc_dry": "%s"}}' % stub.pop("RC_DRY", ""))
        env.update(TIP_SHA=tip, GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(summary), GH_TOKEN="",
                   GITHUB_EVENT_PATH=str(event), GITHUB_REF=stub.pop("GITHUB_REF", "refs/heads/feat-cmux-next"), **stub)
        result = subprocess.run(["bash", "scripts/ci/nightly-steps/resolve-tree-pending.sh"], cwd=repo, env=env,
                                capture_output=True, text=True, timeout=120)
        return result.returncode, result.stdout + result.stderr, out.read_text() if out.exists() else "", tip


def assert_tip_pending(**stub: str) -> None:
    rc, log, output, tip = run_step(**stub)
    assert rc == 0, log
    lines = output.splitlines()
    assert "tree_pending=true" in lines, (stub, output)
    assert f"source_commit={tip}" in lines, (stub, output)
    assert f"key={KEY}" in lines, (stub, output)
    assert "fallback=" in lines, (stub, output)
    assert OLDER not in output and "CALLED resolve-newest-published" not in log, (stub, log, output)


def test_an_unpublished_tip_builds_even_when_an_older_tree_is_published() -> None:
    assert_tip_pending()
    assert_tip_pending(NIGHTLY_TREE_MATCH="on")


def test_a_tip_whose_publisher_ended_or_is_stuck_still_builds() -> None:
    assert_tip_pending(STUB_PUBLISHER="ended")
    assert_tip_pending(STUB_PUBLISHER="stuck build failed")


def test_an_unreadable_tree_still_builds_the_tip() -> None:
    assert_tip_pending(STUB_VERIFY="3")


def test_rc_dry_run_tip_without_universal_tree_goes_to_the_resolver_run_49204665898() -> None:
    """2026-12-14, run 49204665898: rc-intel-dry-run.yml dispatched nightly rc_dry=intel on feat-cmux-next after the
    dry run's cmux-tui build published e7da60418894's universal tree; the tip was d02f643bb7b1 by then, its tree
    arm64-only. It pended, the in-run tree (arm64 only) could not help, the bundle step took e7da6041's tree after
    3855 s, and all six prepare jobs refused it. A dry run's unpublished tip now goes to the resolver, which builds
    the newest commit with a universal tree, with that tree."""
    for stub in ({"RC_DRY": "intel", "TRACK": "rc"}, {"RC_DRY": "intel", "TRACK": "rc", "STUB_VERIFY": "3"},
                 {"GITHUB_REF": "refs/heads/rc-dry/x", "TRACK": "rc"}):
        rc, log, output, _ = run_step(**stub)
        assert rc == 0, log
        assert output.splitlines() == ["tree_pending=false"], (stub, output)
    # A real RC (rc/**) waits for its push run's universal tree of the tip, and a lane nightly stays pending.
    assert_tip_pending(TRACK="rc", GITHUB_REF="refs/heads/rc/1.2")
    assert_tip_pending(RC_DRY="intel")


def test_a_published_tip_goes_to_the_resolver() -> None:
    rc, log, output, _ = run_step(STUB_VERIFY="0")
    assert rc == 0, log
    assert output.splitlines() == ["tree_pending=false"], output


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
