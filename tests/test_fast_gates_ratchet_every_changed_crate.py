"""The landing dispatch judges the panic ratchet on every crate a pull request changes.

cmux-tui-spec.yml's clippy job is the ratchet's only pull request run, and Tier B skips it on a feat-cmux-next pull
request without full-ci. `ratchet_needed` reran the ratchet only for a crate whose deny row the base had lowered, so
no check judged a pull request's own new hits: acpmux and cmux-tui-lib went over their indexing_slicing rows on
2026-12-02 (cmux#73173, cmux#73176) and again on 2026-12-11 (cmux#80378, cmux#80385).
Run: python3 cmux/tests/test_fast_gates_ratchet_every_changed_crate.py -v
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as gates  # noqa: E402

ENV = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
       "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
BASELINE = {"deny_lints": ["indexing_slicing"], "crates": {"acpmux": {"indexing_slicing": 863}}}


def run(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout.strip()


def commit(repo: Path, files: dict[str, str], message: str) -> str:
    for name, text in files.items():
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text(text)
    run(repo, "add", "-A")
    run(repo, "commit", "-q", "-m", message)
    return run(repo, "rev-parse", "HEAD")


class RatchetJudgesEveryChangedCrate(unittest.TestCase):
    def needed(self, pr_files: dict[str, str], event: str = "workflow_dispatch") -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            run(repo, "init", "-q", "-b", "feat-cmux-next")
            commit(repo, {gates.PANIC_BASELINE: json.dumps(BASELINE)}, "baseline")
            run(repo, "checkout", "-q", "-b", "pr")
            head = commit(repo, pr_files, "pr")
            run(repo, "checkout", "-q", "feat-cmux-next")
            base = commit(repo, {"tip.txt": "tip\n"}, "tip")  # no row lowered
            return gates.ratchet_needed(repo, event, base, head)

    def test_a_changed_crate_with_no_lowered_row_is_judged(self):
        self.assertEqual(self.needed({"cmux-tui/crates/acpmux/src/lib.rs": "fn f() {}\n"}), ["acpmux"])

    def test_a_new_crate_is_judged(self):
        self.assertEqual(self.needed({"cmux-tui/crates/cmux-brand-new/src/lib.rs": "fn f() {}\n"}),
                         ["cmux-brand-new"])

    def test_a_workspace_wide_input_judges_every_baseline_crate(self):
        self.assertEqual(self.needed({"cmux-tui/Cargo.lock": "# lock\n"}), ["acpmux"])

    def test_a_non_rust_file_in_a_crate_runs_nothing(self):
        self.assertEqual(self.needed({"cmux-tui/crates/acpmux/README.md": "x\n"}), [])

    def test_a_pull_request_event_runs_nothing(self):
        self.assertEqual(self.needed({"cmux-tui/crates/acpmux/src/lib.rs": "fn f() {}\n"}, "pull_request"), [])


if __name__ == "__main__":
    unittest.main()
