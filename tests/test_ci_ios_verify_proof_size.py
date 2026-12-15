#!/usr/bin/env python3
"""Large native iPad flow selections must fit in one iOS proof comment."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402
import proof_record  # noqa: E402


class IOSProofSizeTests(unittest.TestCase):
    def test_shard_labels_do_not_duplicate_the_selected_suites(self):
        # Four batches, each within the controller's 2048-byte argument limit.
        kit = [f"CmuxMobileWorkspacesTests/WorkspaceLayoutTest{i:03}" for i in range(140)]
        ui = [f"WorkspaceNavigationUITests{i:03}" for i in range(80)]
        steps = []
        for i in range(4):
            args = ["test", "only=" + ",".join(kit[i::4]), "ui=" + ",".join(ui[i::4])]
            self.assertTrue(all(len(a.encode()) <= 2048 for a in args))
            steps.append({"name": f"sim {i + 1}/4: {' '.join(args)}", "mode": "test",
                          "args": args + ["video"], "result": "pass", "seconds": 125})
        record = {
            "kind": proof_record.KIND, "version": proof_record.VERSION, "suite": "ios-flows",
            "repo": "manaflow-ai/cmux", "pr": 1, "head_sha": "a" * 40,
            "base_ref": "feat-cmux-next", "base_sha": "b" * 40, "verdict": "pass",
            "selection": {"kit": kit, "ui": ui, "flows": ["adaptive-workspaces"]},
            "runs": ios_verify.public_runs(steps), "captures": [], "timing": {}, "tool": "ios_verify.py",
        }
        posted = proof_record.parse(proof_record.render(record, ios_verify.summary_md(record)))
        self.assertEqual(posted["selection"], record["selection"])
        self.assertEqual([r["args"] for r in posted["runs"]], [s["args"] for s in steps])
        self.assertEqual(len({r["name"] for r in posted["runs"]}), 4)
        self.assertIn(kit[0], steps[0]["name"])  # Local logs keep the full commands.

        # A superseded run can have no artifacts at all. Its failure must fit too.
        record["verdict"] = "fail"
        record["unread"] = []
        for i, step in enumerate(steps):
            record["runs"][i]["result"] = "fail"
            record["unread"].append({
                "what": f"step {i:024} ({ios_verify.public_run_name(step)})",
                "why": "step was cancelled before it produced an artifact",
                "rerun": "python3 scripts/ci/ios_verify.py --pr 1 --no-merge-base",
            })
        failed = proof_record.parse(proof_record.render(record, ios_verify.summary_md(record)))
        self.assertEqual(failed["unread"], record["unread"])
        self.assertEqual(failed["verdict"], "fail")
        self.assertEqual(failed["runs"], record["runs"])


if __name__ == "__main__":
    unittest.main()
