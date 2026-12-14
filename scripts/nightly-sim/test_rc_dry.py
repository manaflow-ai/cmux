#!/usr/bin/env python3
"""rc_dry.py's rules on small workflows: each one fails the break it names and passes the fix."""
from __future__ import annotations

import sys
import tempfile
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

CHECK_NO_REF = '''set -euo pipefail
read_token="${APP_TOKEN:-$JOB_TOKEN}"
sha="$(git ls-remote "https://github.com/$GITHUB_REPOSITORY.git" "refs/heads/$BRANCH" | awk 'NR==1{print $1}')"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::not a commit: $sha"; exit 1; }
if [[ -n "$SHA_INPUT" && "$SHA_INPUT" != "$sha" ]]; then
  echo "::error title=RC dry run refused::$SHA_INPUT is not the $BRANCH tip ($sha); a dispatch builds the tip."
  exit 1
fi
knows() {
  local body
  if ! body="$(GH_TOKEN="$read_token" gh api "repos/$GITHUB_REPOSITORY/contents/$2?ref=$1" -q .content)"; then
    echo "::error title=RC dry run could not read $2::GitHub did not serve $2 at $1"
    exit 1
  fi
  printf '%s' "$body" | base64 -d | grep -F "$3" >/dev/null
}
overlay="${CI_INFRA_PIN:-ci-infra/stable}"
if ! knows "$overlay" scripts/ci/nightly-steps/decide.cjs "process.env.RC_DRY"; then
  echo "::error title=RC dry run refused::decide.cjs at $overlay does not read RC_DRY, so the tip would not build as the RC. Nothing dispatched."
  exit 1
fi
if ! knows "$sha" .github/workflows/nightly.yml "inputs.rc_dry == 'intel'" \
    || ! knows "$sha" .github/workflows/cmux-tui-artifacts.yml "inputs.rc_dry == 'intel'"; then
  echo "::error title=RC dry run refused::nightly.yml or cmux-tui-artifacts.yml at $sha takes no rc_dry input. Nothing dispatched."
  exit 1
fi
echo "sha=$sha" >> "$GITHUB_OUTPUT"
'''


def workflow(workflows_write: bool) -> dict:
    mint = {"id": "move-token", "uses": "actions/create-github-app-token@v3",
            "with": {"permission-contents": "write", **({"permission-workflows": "write"} if workflows_write else {})}}
    return {"name": "rc", True: {"workflow_dispatch": {}}, "jobs": {"dispatch": {
        "permissions": {"contents": "write", "actions": "write"}, "env": {"BRANCH": rc_dry.BRANCH},
        "steps": [mint, {"id": "move", "run": MOVE, "env": {
            "JOB_TOKEN": "${{ github.token }}", "APP_TOKEN": "${{ steps.move-token.outputs.token }}",
            "SHA": rc_dry.TIP}}]}}}


def no_ref_workflow(*, contents_write: bool = False, guard_title: bool = True) -> dict:
    mint = {"id": "cmux-bot-token", "uses": "actions/create-github-app-token@v3",
            "with": {"permission-actions": "write",
                     "permission-contents": "write" if contents_write else "read"}}
    title_guard = (
        "&& (startsWith(github.event.workflow_run.head_branch, 'rc-dry/') "
        "|| github.event.workflow_run.head_branch == 'feat-cmux-next' "
        "&& contains(github.event.workflow_run.display_title, 'RC Intel dry run'))"
        if guard_title else ""
    )
    verdict_guard = (
        "&& (startsWith(github.event.workflow_run.head_branch, 'rc-dry/') "
        "|| contains(github.event.workflow_run.display_title, 'RC Intel dry run'))"
        if guard_title else ""
    )
    return {
        "name": "RC Intel dry run",
        True: {
            "schedule": [{"cron": "23 4 * * *"}],
            "workflow_dispatch": {"inputs": {"sha": {"default": ""}}},
            "workflow_run": {
                "workflows": ["cmux-tui artifacts", "Nightly macOS build"],
                "branches": ["rc-dry/**", "feat-cmux-next"],
                "types": ["completed"],
            },
        },
        "jobs": {
            "dispatch": {
                "if": "github.repository == 'manaflow-ai/cmux' && github.event_name != 'workflow_run'",
                "permissions": {"actions": "write", "contents": "write" if contents_write else "read"},
                "env": {"BRANCH": "feat-cmux-next"},
                "steps": [
                    mint,
                    {"id": "move", "run": CHECK_NO_REF, "env": {
                        "JOB_TOKEN": "${{ github.token }}",
                        "APP_TOKEN": "${{ steps.cmux-bot-token.outputs.token }}",
                        "SHA_INPUT": "${{ inputs.sha }}",
                        "CI_INFRA_PIN": "",
                    }},
                    {"run": 'gh workflow run cmux-tui-artifacts.yml -R "$GITHUB_REPOSITORY" --ref "$BRANCH" -f daemon_tests=false -f rc_dry=intel',
                     "env": {"GH_TOKEN": "${{ steps.cmux-bot-token.outputs.token }}"}},
                ],
            },
            "build": {
                "if": (
                    "github.repository == 'manaflow-ai/cmux' && github.event_name == 'workflow_run' "
                    "&& github.event.workflow_run.path == '.github/workflows/cmux-tui-artifacts.yml' "
                    "&& github.event.workflow_run.conclusion == 'success' "
                    "&& github.event.workflow_run.event == 'workflow_dispatch' "
                    + title_guard
                ),
                "permissions": {"actions": "write", "contents": "read"},
                "steps": [
                    mint,
                    {"run": 'gh workflow run nightly.yml -R "$GITHUB_REPOSITORY" --ref "$BRANCH" -f rc_dry=intel',
                     "env": {"GH_TOKEN": "${{ steps.cmux-bot-token.outputs.token }}"}},
                ],
            },
            "verdict": {
                "if": "github.repository == 'manaflow-ai/cmux' && github.event_name == 'workflow_run' " + verdict_guard,
                "permissions": {"actions": "read", "contents": "read"},
                "steps": [],
            },
        },
    }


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

    def test_workflow_run_name_is_the_run_name_not_the_workflow_name(self) -> None:
        # Live, run 49110159784 arrived with workflow_run.name == its display_title, the run-name: a job `if:` that
        # compared workflow_run.name to 'cmux-tui artifacts' was skipped (run 49114865697) while this sim passed it.
        wf = {True: {"workflow_run": {"workflows": ["cmux-tui artifacts"], "branches": ["feat-cmux-next"]}},
              "jobs": {"by_name": {"if": "github.event.workflow_run.name == 'cmux-tui artifacts'"},
                       "by_path": {"if": "github.event.workflow_run.path == '.github/workflows/cmux-tui-artifacts.yml'"}}}
        titled = rc_dry.workflow_run_event("cmux-tui artifacts", "cmux-tui-artifacts.yml", "success",
                                           branch="feat-cmux-next", title="cmux-tui artifacts (RC Intel dry run)")
        run = titled["event"]["workflow_run"]
        self.assertEqual(run["name"], "cmux-tui artifacts (RC Intel dry run)")
        self.assertEqual(run["name"], run["display_title"])
        self.assertEqual(run["path"], ".github/workflows/cmux-tui-artifacts.yml")
        # The on.workflow_run.workflows filter still matches the workflow's `name:`, as GitHub's does.
        self.assertEqual(rc_dry.jobs_for(wf, titled), {"by_path"})
        # With no run-name, GitHub's name falls back to the workflow's `name:`: both start.
        plain = rc_dry.workflow_run_event("cmux-tui artifacts", "cmux-tui-artifacts.yml", "success",
                                          branch="feat-cmux-next")
        self.assertEqual(rc_dry.jobs_for(wf, plain), {"by_name", "by_path"})
        # A workflow not in the filter starts nothing, whatever its run-name says.
        other = rc_dry.workflow_run_event("CI", "ci.yml", "success", branch="feat-cmux-next",
                                          title="cmux-tui artifacts")
        self.assertEqual(rc_dry.jobs_for(wf, other), set())

    def test_name_compare_build_fails_the_routes_and_the_chain_path_compare_passes(self) -> None:
        names = {"cmux-tui-artifacts.yml": "cmux-tui artifacts", "nightly.yml": "Nightly macOS build"}
        self.assertEqual(rc_dry.check_routes(no_ref_workflow(), names), [])
        by_name = no_ref_workflow()
        by_name["jobs"]["build"]["if"] = by_name["jobs"]["build"]["if"].replace(
            "github.event.workflow_run.path == '.github/workflows/cmux-tui-artifacts.yml'",
            "github.event.workflow_run.name == 'cmux-tui artifacts'")
        self.assertNotEqual(by_name["jobs"]["build"]["if"], no_ref_workflow()["jobs"]["build"]["if"])
        found = rc_dry.check_routes(by_name, names)
        self.assertTrue(any("RC Intel dry run" in f["message"] and "build" in f["message"] for f in found), found)

    def test_moves_no_ref_detects_dispatch_input_workflow(self) -> None:
        self.assertFalse(rc_dry.moves_no_ref(workflow(True)))
        self.assertTrue(rc_dry.moves_no_ref(no_ref_workflow()))

    def test_no_ref_workflow_forbids_contents_write(self) -> None:
        self.assertEqual(rc_dry.check_tokens(no_ref_workflow(contents_write=False)), [])
        found = rc_dry.check_tokens(no_ref_workflow(contents_write=True))
        self.assertTrue(any(f["rule"] == "no-ref-contents-write" for f in found), found)

    def test_no_ref_routes_require_dry_run_title_on_feat_cmux_next(self) -> None:
        names = {"cmux-tui-artifacts.yml": "cmux-tui artifacts", "nightly.yml": "Nightly macOS build"}
        self.assertEqual(rc_dry.check_routes(no_ref_workflow(guard_title=True), names), [])
        found = rc_dry.check_routes(no_ref_workflow(guard_title=False), names)
        self.assertTrue(found, "unguarded feat-cmux-next workflow_run must fail route check")
        # Dropping feat-cmux-next from build's if: must also fail (proves the dry-run title route is checked).
        broken = no_ref_workflow(guard_title=True)
        broken["jobs"]["build"]["if"] = (
            "github.repository == 'manaflow-ai/cmux' && github.event_name == 'workflow_run' "
            "&& github.event.workflow_run.name == 'cmux-tui artifacts' "
            "&& github.event.workflow_run.conclusion == 'success' "
            "&& github.event.workflow_run.event == 'workflow_dispatch' "
            "&& startsWith(github.event.workflow_run.head_branch, 'rc-dry/')"
        )
        self.assertTrue(rc_dry.check_routes(broken, names), "dropping feat-cmux-next dry-run route must fail")

    def test_render_display_title_uses_run_name_with_inputs(self) -> None:
        wf = {"name": "cmux-tui artifacts",
              "run-name": "${{ inputs.rc_dry == 'intel' && 'cmux-tui artifacts (RC Intel dry run)' || '' }}"}
        self.assertEqual(
            rc_dry.render_display_title(wf, "refs/heads/feat-cmux-next", {"rc_dry": "intel"}),
            "cmux-tui artifacts (RC Intel dry run)",
        )
        self.assertEqual(
            rc_dry.render_display_title(wf, "refs/heads/feat-cmux-next", {"rc_dry": ""}),
            "cmux-tui artifacts",
        )

    def test_overlay_root_and_no_ref_scenarios(self) -> None:
        wf = no_ref_workflow()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "tree"
            overlay = Path(tmp) / "overlay"
            (root / ".github/workflows").mkdir(parents=True)
            (root / "scripts/ci/nightly-steps").mkdir(parents=True)
            (overlay / "scripts/ci/nightly-steps").mkdir(parents=True)
            (root / ".github/workflows/nightly.yml").write_text("inputs.rc_dry == 'intel'\n")
            (root / ".github/workflows/cmux-tui-artifacts.yml").write_text("inputs.rc_dry == 'intel'\n")
            # Tree copy lacks process.env.RC_DRY; overlay copy carries it (ci-infra/stable).
            (root / "scripts/ci/nightly-steps/decide.cjs").write_text("// old tree copy\n")
            (overlay / "scripts/ci/nightly-steps/decide.cjs").write_text("const x = process.env.RC_DRY;\n")

            # Without overlay_root, tree copy fails precondition; with overlay_root, it passes.
            self.assertTrue(rc_dry.check_preconditions(wf, root))
            self.assertEqual(rc_dry.check_preconditions(wf, root, overlay_root=overlay), [])

            moves = rc_dry.move_scenarios(root, wf, overlay_root=overlay)
            self.assertTrue(moves)
            bad = [m for m in moves if m["errors"]]
            self.assertEqual(bad, [], bad)


if __name__ == "__main__":
    unittest.main()
