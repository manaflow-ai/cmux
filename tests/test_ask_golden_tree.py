#!/usr/bin/env python3
"""scripts/cmux-next/ask-golden-tree.sh: each tick asks for the golden commit's cmux-tui tree until it is promoted.

2026-12-06: nightly-next stayed at 5e1a0f8d from 10:03Z while 168 commits waited. The tick needs one commit with both a
published tree and a green golden compile, and the tree build and the golden compile settled on different commits.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/ask-golden-tree.sh"
REPO = "o/r"
GOLDEN = "a" * 40
PROMOTED = "b" * 40

# A fake gh: answers from FAKE_GH_DIR/<name> files and logs every call to FAKE_GH_DIR/calls.
FAKE_GH = r"""#!/usr/bin/env bash
d="$FAKE_GH_DIR"
printf '%s\n' "$*" >> "$d/calls"
answer() { [[ -f "$d/$1" ]] || exit 1; cat "$d/$1"; exit 0; }
case "$*" in
  "api repos/o/r/git/ref/golden/compile"*) answer golden ;;
  "api repos/o/r/compare/"*) answer compare ;;
  "api repos/o/r/actions/workflows/cmux-tui-tree-request.yml/runs"*)
    [[ -f "$d/runs.json" ]] || exit 1
    jq_filter="${@: -1}"
    exec jq -r "$jq_filter" "$d/runs.json" ;;
  "workflow run"*) [[ -f "$d/dispatch_fails" ]] && exit 1; exit 0 ;;
esac
exit 1
"""


def iso(minutes_ago: int) -> str:
    return (datetime.now(timezone.utc) - timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


class AskGoldenTreeTest(unittest.TestCase):
    def run_ask(self, *, golden: str | None = GOLDEN, compare: str | None = "ahead", runs: list[dict] | None = None,
                promoted: str = PROMOTED) -> tuple[str, list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            bin_dir = d / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH)
            gh.chmod(0o755)
            if golden is not None:
                (d / "golden").write_text(golden + "\n")
            if compare is not None:
                (d / "compare").write_text(compare + "\n")
            if runs is not None:
                (d / "runs.json").write_text(json.dumps({"workflow_runs": runs}))
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_GH_DIR=str(d))
            out = subprocess.run(["bash", str(SCRIPT), "--repo", REPO, "--promoted", promoted], env=env,
                                 capture_output=True, text=True, timeout=30, check=True).stdout
            calls = (d / "calls").read_text().splitlines() if (d / "calls").exists() else []
        return out, [c for c in calls if c.startswith("workflow run")]

    def test_a_golden_commit_waiting_for_promotion_gets_its_tree_asked_for(self):
        out, dispatches = self.run_ask(runs=[])
        self.assertEqual(dispatches, [f"workflow run cmux-tui-tree-request.yml --repo {REPO} --ref feat-cmux-next -f commit={GOLDEN}"])
        self.assertIn("asked cmux-tui-tree-request.yml", out)

    def test_a_golden_commit_already_on_nightly_next_is_not_asked_for(self):
        for status in ("identical", "behind"):
            _, dispatches = self.run_ask(compare=status, runs=[])
            self.assertEqual(dispatches, [], status)

    def test_an_active_or_recent_request_for_the_same_commit_is_not_repeated(self):
        title = f"cmux-tui tree request {GOLDEN}"
        _, dispatches = self.run_ask(runs=[{"display_title": title, "status": "queued", "created_at": iso(40)}])
        self.assertEqual(dispatches, [])
        _, dispatches = self.run_ask(runs=[{"display_title": title, "status": "completed", "created_at": iso(5)}])
        self.assertEqual(dispatches, [])
        _, dispatches = self.run_ask(runs=[{"display_title": title, "status": "completed", "created_at": iso(20)}])
        self.assertEqual(len(dispatches), 1)

    def test_a_request_for_another_commit_does_not_hold_this_one(self):
        other = f"cmux-tui tree request {'c' * 40}"
        _, dispatches = self.run_ask(runs=[{"display_title": other, "status": "in_progress", "created_at": iso(1)}])
        self.assertEqual(len(dispatches), 1)

    def test_a_read_failure_asks_nothing_and_never_fails(self):
        for kwargs in ({"golden": None, "runs": []}, {"compare": None, "runs": []}, {"runs": None}):
            out, dispatches = self.run_ask(**kwargs)
            self.assertEqual(dispatches, [], kwargs)
            self.assertIn("not asking", out)

    def test_the_tip_request_runs_it_and_the_tree_request_titles_name_the_commit(self):
        request = (ROOT / "scripts/cmux-next/request-nightly-next.sh").read_text()
        self.assertIn('bash "$script_dir/ask-golden-tree.sh" --repo "$repo" --promoted "$promoted" || true', request)
        self.assertIn('"$origin_tip" == "$sha"', request)
        tree_request = (ROOT / ".github/workflows/cmux-tui-tree-request.yml").read_text()
        self.assertIn("run-name: cmux-tui tree request ${{ inputs.commit ||", tree_request)


if __name__ == "__main__":
    unittest.main()
