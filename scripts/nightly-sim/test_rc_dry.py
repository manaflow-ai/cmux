#!/usr/bin/env python3
"""rc_dry.py's rules on small workflows: each one fails the break it names and passes the fix."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import rc_dry  # noqa: E402

MOVE = '''set -euo pipefail
work="$RUNNER_TEMP/w"; git init -q "$work"
auth() { printf 'AUTHORIZATION: basic %s' "$(printf 'x-access-token:%s' "$1" | base64 | tr -d '\\n')"; }
for token in "$APP_TOKEN" "$JOB_TOKEN"; do
  [[ -n "$token" ]] || continue
  git -C "$work" -c http.extraheader="$(auth "$token")" push -q --force https://github.com/x/y.git "$SHA:refs/heads/$BRANCH" && exit 0
done
exit 1
'''


def workflow(workflows_write: bool) -> dict:
    mint = {"id": "move-token", "uses": "actions/create-github-app-token@v3",
            "with": {"permission-contents": "write", **({"permission-workflows": "write"} if workflows_write else {})}}
    return {"name": "rc", True: {"workflow_dispatch": {}}, "jobs": {"dispatch": {
        "permissions": {"contents": "write", "actions": "write"}, "env": {"BRANCH": rc_dry.BRANCH},
        "steps": [mint, {"id": "move", "run": MOVE, "env": {
            "JOB_TOKEN": "${{ github.token }}", "APP_TOKEN": "${{ steps.move-token.outputs.token }}",
            "SHA": rc_dry.TIP}}]}}}


class Rules(unittest.TestCase):
    def test_push_without_workflows_write_is_named(self) -> None:
        found = rc_dry.check_tokens(workflow(False))
        self.assertEqual([f["rule"] for f in found], ["push-needs-workflows-write"])
        self.assertEqual(rc_dry.check_tokens(workflow(True)), [])

    def test_push_runs_against_the_recorded_refusal(self) -> None:
        for allowed, want in ((False, 1), (True, 0)):
            wf = workflow(allowed)
            res = rc_dry.run_step(HERE, wf, "dispatch", wf["jobs"]["dispatch"]["steps"][1],
                                  {"tip": rc_dry.TIP, "branch": None}, {})
            self.assertEqual(res["exit"], want, res["out"])
            if not allowed:
                self.assertIn("`workflows` scope may be required", res["out"])
            else:
                self.assertEqual(res["state"]["branch"], rc_dry.TIP)

    def test_routes_follow_the_workflow_run_filter(self) -> None:
        wf = {True: {"workflow_run": {"workflows": ["cmux-tui artifacts"], "branches": ["rc-dry/**"]}},
              "jobs": {"build": {"if": "github.event.workflow_run.conclusion == 'success'"}}}
        green = {"event_name": "workflow_run", "event": {"workflow_run": {
            "name": "cmux-tui artifacts", "conclusion": "success", "event": "workflow_dispatch",
            "head_branch": rc_dry.BRANCH, "head_sha": rc_dry.TIP}}}
        self.assertEqual(rc_dry.jobs_for(wf, green), {"build"})
        green["event"]["workflow_run"]["head_branch"] = "feat-cmux-next"
        self.assertEqual(rc_dry.jobs_for(wf, green), set())


if __name__ == "__main__":
    unittest.main()
