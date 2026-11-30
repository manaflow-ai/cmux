"""scripts/ci/merged_before_compile.py: a feat-cmux-next merge that did not wait for its compile gate is named.

The fixture is cmux#69330 (2026-11-30): merged at 05:50:14Z while `compile (changed cmux-tui crates)` (started
05:49:34Z) was running; it failed at 06:10:01Z and the base stopped compiling for about 3.5 h.
"""

import importlib.util
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-merged-before-compile.yml"
spec = importlib.util.spec_from_file_location("merged_before_compile", ROOT / "scripts/ci/merged_before_compile.py")
mbc = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules["merged_before_compile"] = mbc
spec.loader.exec_module(mbc)

MERGED = "2026-11-30T05:50:14Z"
RUST = "compile (changed cmux-tui crates)"
SWIFT = "compile (Swift app, build fleet)"


def run(name, status, conclusion, started, completed, id_=1, url=""):
    return {"name": name, "status": status, "conclusion": conclusion, "started_at": started,
            "completed_at": completed, "id": id_, "html_url": url}


class LateCompiles(unittest.TestCase):
    def test_cmux_69330_running_at_merge(self):
        runs = [run(RUST, "in_progress", None, "2026-11-30T05:49:34Z", None, 141659536478),
                run(SWIFT, "completed", "success", "2026-11-30T05:48:40Z", "2026-11-30T05:49:50Z", 2),
                run("cmux-tui superseded push gate", "completed", "failure", "2026-11-30T05:48:18Z",
                    "2026-11-30T05:48:33Z", 3)]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {RUST: "running"})

    def test_completed_after_merge_counts_as_running_at_merge(self):
        runs = [run(RUST, "completed", "failure", "2026-11-30T05:49:34Z", "2026-11-30T06:10:01Z", 1, "u")]
        late = mbc.late_compiles(runs, MERGED)
        self.assertEqual(late, {RUST: "running"})
        self.assertEqual(mbc.ended_red(runs, late), {RUST: "u"})
        self.assertEqual(mbc.still_running(runs, late), [])

    def test_red_before_merge(self):
        runs = [run(RUST, "completed", "failure", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z")]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {RUST: "red"})

    def test_green_or_skipped_before_merge_is_fine(self):
        runs = [run(RUST, "completed", "success", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z"),
                run(SWIFT, "completed", "skipped", "2026-11-30T05:30:00Z", "2026-11-30T05:30:00Z")]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {})

    def test_newest_rerun_decides(self):
        runs = [run(RUST, "completed", "failure", "2026-11-30T05:00:00Z", "2026-11-30T05:10:00Z", 1),
                run(RUST, "completed", "success", "2026-11-30T05:20:00Z", "2026-11-30T05:40:00Z", 2)]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {})

    def test_comment_names_job_author_and_merger(self):
        body = mbc.comment_body(69330, MERGED, "austinywang", "austinywang", {RUST: "running"}, {RUST: "https://j"})
        self.assertIn(mbc.MARKER, body)
        self.assertEqual(body.count("@austinywang"), 1)
        self.assertIn(f"`{RUST}` (still running at the merge): https://j", body)
        self.assertIn("revert", body)


class Workflow(unittest.TestCase):
    def test_runs_on_feat_cmux_next_merges_with_comment_permission(self):
        text = WORKFLOW.read_text()
        self.assertIn("types: [closed]", text)
        self.assertIn("branches: [feat-cmux-next]", text)
        self.assertIn("github.event.pull_request.merged == true", text)
        self.assertIn("pull-requests: write", text)
        self.assertIn("scripts/ci/merged_before_compile.py", text)


if __name__ == "__main__":
    unittest.main()
