"""A pull request's GitHub reads never ride github.token alone, so a spent hour never turns its check red.

Every workflow's job token in the repository draws on one GITHUB_TOKEN hour. When something else spends it, a step
whose `gh` read goes out on github.token alone fails, and the PR's check turns red with nothing judged: cmux#65985's
`request cmux ios verify` (run 46206389886, 2026-11-29) read "rate limit spent; it resets in 3560s". Leo quoted
that line back to have the whole class fixed. The CI pool Apps (quota-goblin-N, scripts/ci/ci_pool_tokens.py) each
have their own installation hour, and scripts/ci/gh_budget_wait.sh moves a rate-limited call to the next pool at once.

This holds, for every step a `pull_request` or `merge_group` event can run without continue-on-error:

- a step whose `gh` calls use github.token alone (no GH_TOKEN_SPARES, no pooled GH_TOKEN) is either one of the
  reviewed steps below, each with the reason it cannot turn a PR red, or it fails here;
- a step that reads on the pool sits after a continue-on-error `Mint the CI pool's tokens` step, guarded to a
  same-repo head when the job is not, with github.token as its last spare;
- that mint and the gh_budget_wait.sh it pairs with run from the base branch's copy (a base-ref checkout with
  persist-credentials: false, or pr-autofix's base restore), never the PR head's code.

Dispatches (`gh workflow run`) are tests/test_ci_pr_dispatch_pool.py's. pull_request_target workflows run main's copy
and are left to main.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402

PR_EVENTS = {"pull_request", "merge_group"}
GH_CALL = re.compile(r"(^|[\s;|&($])gh (api|pr|run|issue|label|release)\b", re.M)
DISPATCH = re.compile(r"gh workflow run|/dispatches\b")
LONE = re.compile(r"^\$\{\{\s*(github\.token|secrets\.GITHUB_TOKEN)\s*\}\}$")
_ALWAYS_STYLE_RE = re.compile(r"\b(always|cancelled|failure)\(\)")
SAME_REPO = "github.event.pull_request.head.repo.full_name == github.repository"
POOL_FILES = ("scripts/ci/ci_pool_tokens.py", "scripts/ci/gh_http.py", "scripts/ci/gh_budget_wait.sh")

# Reviewed: steps on github.token alone that cannot turn a pull request's check red. Each says why. A new step on
# github.token alone fails until it reads on the pool or is reviewed here.
REVIEWED = {
    ("backend.yml", "deploy-dashboard-staging", "Dashboard inputs changed since its last deploy"):
        "push only (exits at once on any other event), and a refused read deploys",
    ("backend.yml", "vitest-affected-shadow", "Select, then compare with the full run"):
        "shadow mode (#73341): the job is continue-on-error and its reads of this run's own jobs and logs only "
        "feed a comparison report, so a refused read is never a red",
    ("backend-migrations.yml", "plan", "Changed files and head migrations"):
        "pull_request_target runs main's copy (left to main, above); its merge_group trigger has started no run (0, 2026-11-29)",
    ("backend-migrations.yml", "apply-staging", "Consume the apply label"):
        "a label delete that ends `|| true`, never a red",
    ("cmux-browser-host-release.yml", "publish", "Release"):
        "tag pushes only (the job's if: github.ref_type == 'tag')",
    ("cmux-next-degenerate-lab.yml", "plan", "Look for tonight's run in this workflow's runs"):
        "push only (the step's if); a failed runs list plans the lab and exits 0",
    ("cmux-next-degenerate-lab.yml", "plan", "Look for tonight's run"):
        "push only (the step's if); a failed runs list plans the lab and exits 0",
    ("cmux-next-degenerate-lab.yml", "plan", "Carry tonight's result"):
        "runs only after a push-only lookup hit (steps.done / steps.done-api are push-only), never on a pull request",
    ("pr-router.yml", "ios-fast-status", "Post the verdict"):
        "the red-fast-gate name read (#69558) ends `2>/dev/null || true`: a refusal names the gate 'unnamed', never a red",
    ("classic-api-guard.yml", "classic-api", "Check the changed paths against classic's auto-deploys"):
        "reads the merge ref with git first; the files API is a fallback, and into feat-cmux-next it only warns",
    ("cloud-journey-pr.yml", "journey", "Does this pull request time a folder chat's repo seed?"):
        "the read is a condition (2>/dev/null in an if): a refusal is 'no', never a red",
    ("cmux-next-ios-verify-auto.yml", "verify-fleet", "Check the pull request"):
        "workflow_dispatch on feat-cmux-next only (the job's if); its read already walks the CI pool tokens (TOKENS)",
    ("cmux-next-media.yml", "route", "Decide whether this pull request gets a tour"):
        "the changed paths come from git first; a refused files-API fallback warns and only the label tours",
    ("cmux-next-media.yml", "publish", "Find the pull request"):
        "workflow_dispatch only (the job's if: inputs.publish_run)",
    ("cmux-next-pr-autofix.yml", "push", "Apply and commit"):
        "workflow_call only (the job's if refuses pull_request)",
    ("cmux-next-split-table.yml", "report", "The table, worst row first"):
        "every call ends in a warning, never a red",
    ("cmux-vm.yml", "check", "Image roll commit with a passed check on the same code (short check)"):
        "push to feat-cmux-next only (the step's if)",
    ("cmux-vm.yml", "image-roll-settle", "Record the production smoke and any rollback"):
        "feat-cmux-next push or dispatch only (the job's if)",
    ("ios-review-gate.yml", "plan", "plan"):
        "branches resolve with git ls-remote; the API reads only a tag or a short sha a dispatch names",
    ("nightly-next-launch-smoke.yml", "crashed", "File the crash"):
        "event_name != 'pull_request' (the job's if)",
    ("signing-keychain-macos.yml", "real-import-plan", "Compare the changed files with the keychain tool's inputs"):
        "a refused compare runs the import plan instead (set -uo, if/else), never a red",
}


def triggers(doc: dict) -> set[str]:
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on}
    if isinstance(on, list):
        return set(on)
    return set(on or {})


def step_name(step: dict, i: int) -> str:
    return str(step.get("name") or step.get("id") or i)


def _pr_workflow_docs() -> list[tuple[str, dict]]:
    docs: list[tuple[str, dict]] = []
    for wf in sorted(WORKFLOWS.glob("*.yml")):
        text = wf.read_text(encoding="utf-8")
        if "pull_request" not in text and "merge_group" not in text and "\\" not in text:
            continue
        doc = workflow_jobs.document(wf)  # each job a Job carrying the workflow env it inherits
        if not (triggers(doc) & PR_EVENTS):
            continue
        docs.append((wf.name, doc))
    return docs


def pr_steps(docs: list[tuple[str, dict]] | None = None):
    """(file, job id, job, index, step) for every step of a workflow a PR event starts."""
    for name, doc in (docs if docs is not None else _pr_workflow_docs()):
        for jid, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            for i, step in enumerate(job.get("steps") or []):
                yield name, jid, job, i, step


def _split_top(cond: str, op: str) -> list[str]:
    """COND split on OP outside parentheses and quotes."""
    parts, depth, quoted, start, i = [], 0, False, 0, 0
    while i < len(cond):
        char = cond[i]
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
        elif not quoted and depth == 0 and cond.startswith(op, i):
            parts.append(cond[start:i].strip())
            start = i = i + len(op)
            continue
        i += 1
    return parts + [cond[start:].strip()]


def _dispatch_only(cond: str) -> bool:
    """COND is a conjunction one of whose terms is `github.event_name == 'workflow_dispatch'` (at any paren depth)."""
    if len(_split_top(cond, "||")) > 1:
        return False
    for term in _split_top(cond, "&&"):
        if term == "github.event_name == 'workflow_dispatch'":
            return True
        if term.startswith("(") and term.endswith(")") and len(_split_top(term[1:-1], "&&")) > 1 \
                and _dispatch_only(term[1:-1]):
            return True
    return False


def pr_jobs(doc: dict) -> set[str]:
    """The job ids a PR event can start: not dispatch-only by their if, nor needing one without an always-style if."""
    jobs = doc.get("jobs") or {}
    out: set[str] = set()
    for jid, job in jobs.items():
        cond = " ".join(str((job or {}).get("if") or "").split())
        cond = cond[3:-2].strip() if cond.startswith("${{") and cond.endswith("}}") else cond
        if not _dispatch_only(cond):
            out.add(jid)
    changed = True
    while changed:
        changed = False
        for jid in list(out):
            job = jobs[jid] or {}
            needs = job.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            cond = str(job.get("if") or "")
            if any(n not in out for n in needs) and not _ALWAYS_STYLE_RE.search(cond):
                out.discard(jid)
                changed = True
    return out


def env_of(job: dict, step: dict) -> dict:
    """The env a step sees: the workflow's, the job's, then the step's."""
    return workflow_jobs.effective_env(None, job, step)


class PrReadsPool(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.pr_docs = _pr_workflow_docs()
        cls.steps_list = list(pr_steps(cls.pr_docs))
        cls.runnable = {name: pr_jobs(doc) for name, doc in cls.pr_docs}

    def test_no_new_step_reads_on_github_token_alone(self) -> None:
        lone = []
        for f, jid, job, i, step in self.steps_list:
            run = step.get("run") or ""
            if step.get("continue-on-error") is True or not GH_CALL.search(run) or DISPATCH.search(run):
                continue
            env = env_of(job, step)
            tok = str(env.get("GH_TOKEN", env.get("GITHUB_TOKEN", ""))).strip()
            if not LONE.match(tok) or "GH_TOKEN_SPARES" in env or "GH_TOKEN_SPARE" in env:
                continue
            key = (f, jid, step_name(step, i))
            if key not in REVIEWED:
                lone.append(key)
        self.assertEqual(lone, [], "steps whose gh reads ride github.token alone: mint the CI pool before them "
                         "(see cmux-next-pr-autofix.yml generated-drift), or review them in REVIEWED with why")

    def test_reviewed_steps_still_exist(self) -> None:
        live = {(f, jid, step_name(step, i)) for f, jid, _job, i, step in self.steps_list}
        # cmux#76071 cuts backend-migrations.yml's dead merge_group trigger (RFD 0217 R27); after it no PR event
        # starts that workflow, so its two entries may be gone. Drop them from REVIEWED once cmux#76071 has landed.
        cut = {("backend-migrations.yml", "plan", "Changed files and head migrations"),
               ("backend-migrations.yml", "apply-staging", "Consume the apply label")}
        if not cut & live:
            live |= cut
        self.assertEqual(sorted(set(REVIEWED) - live), [], "a reviewed step is gone or renamed: drop or rename it")

    def test_a_pooled_read_follows_a_base_branch_mint(self) -> None:
        pooled = 0
        runnable = self.runnable
        for f, jid, job, i, step in self.steps_list:
            env = env_of(job, step)
            if "env.CI_POOL_GH_TOKEN" not in " ".join(str(v) for v in env.values()) or jid not in runnable[f]:
                continue
            pooled += 1
            where = f"{f}:{jid}:{step_name(step, i)}"
            self.assertRegex(str(env.get("GH_TOKEN_SPARES", "")), r"\$\{\{ github\.token \}\}\s*$",
                             f"{where}: github.token must be the last spare")
            steps = job["steps"][:i]
            mints = [s for s in steps if s.get("name") == "Mint the CI pool's tokens"]
            self.assertTrue(mints, f"{where}: no CI pool mint before it")
            mint = mints[-1]
            self.assertIs(mint.get("continue-on-error"), True, f"{where}: a failed mint must keep github.token")
            guarded = SAME_REPO in str(mint.get("if", "")) or SAME_REPO in str(job.get("if", ""))
            self.assertTrue(guarded, f"{where}: the mint must not run for a fork's head")
            self.assertTrue(any("gh_budget_wait.sh" in str(s.get("run", "")) and "--install" in str(s.get("run", ""))
                                for s in steps), f"{where}: no gh_budget_wait.sh --install, so no pool rotation")
            self.assert_from_base(where, mint, steps)
        self.assertGreaterEqual(pooled, 5, "the pooled PR reads this test was written for are gone")

    def assert_from_base(self, where: str, mint: dict, steps: list[dict]) -> None:
        run = str(mint.get("run", ""))
        if "$RUNNER_TEMP/autofix/" in run:
            restore = [s for s in steps if s.get("name") == "Autofix scripts from the base"]
            self.assertTrue(restore, f"{where}: mint reads the autofix restore, which this job lacks")
            text = str(restore[-1].get("run", ""))
            self.assertIn("--source=\"$BASE_SHA\"", text)
            for helper in POOL_FILES:
                self.assertTrue(helper in text or "scripts/cmux-next scripts/ci" in text,
                                f"{where}: the base restore does not carry {helper}")
            return
        self.assertIn("$GITHUB_WORKSPACE/scripts/ci/ci_pool_tokens.py", run, f"{where}: mint path")
        checkouts = [s for s in steps if "actions/checkout" in str(s.get("uses", ""))]
        self.assertTrue(checkouts, f"{where}: no checkout carries the pool helpers")
        co = checkouts[0].get("with") or {}
        ref = str(co.get("ref", ""))
        self.assertTrue("base.ref" in ref or "base.sha" in ref, f"{where}: helpers must come from the base, not {ref!r}")
        self.assertIs(co.get("persist-credentials"), False, f"{where}: the checkout must not keep its token")
        sparse = str(co.get("sparse-checkout", ""))
        # Cone mode (the checkout's default) takes whole folders: a `scripts` cone carries scripts/ci/<helper>.
        cones = sparse.split() if co.get("sparse-checkout-cone-mode", True) is not False else []
        for helper in POOL_FILES:
            carried = helper in sparse or any(helper.startswith(cone.strip("/") + "/") for cone in cones)
            self.assertTrue(carried, f"{where}: the base checkout does not carry {helper}")

    def test_a_dispatch_only_job_is_no_pull_request_job(self) -> None:
        doc = {"jobs": {
            "plan": {"if": "${{ github.event_name == 'pull_request' }}"},
            "target": {"if": "${{ (github.event_name == 'workflow_dispatch' && inputs.x == '') && !(a || b) }}"},
            "web": {"needs": "target", "if": "${{ needs.target.outputs.ok == 'true' }}"},
            "report": {"needs": ["target"], "if": "${{ !cancelled() }}"},
            "either": {"if": "${{ github.event_name == 'workflow_dispatch' || github.event_name == 'pull_request' }}"},
        }}
        self.assertEqual(pr_jobs(doc), {"plan", "report", "either"})

    def test_the_autofix_context_hands_the_pool_helpers_to_repair(self) -> None:
        text = (WORKFLOWS / "cmux-next-pr-autofix.yml").read_text()
        pack = text[text.index("- name: Pack PR autofix context"):]
        pack = pack[:pack.index("- name: Upload PR autofix context")]
        for helper in POOL_FILES:
            self.assertIn(helper, pack, f"repair's artifact check would miss {helper} and drop the artifact")


if __name__ == "__main__":
    unittest.main()
