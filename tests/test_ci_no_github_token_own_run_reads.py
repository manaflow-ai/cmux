#!/usr/bin/env python3
"""No new workflow step or CI script reads its own run's jobs or artifacts over REST with the job's GITHUB_TOKEN.

Why: every workflow's github.token draws on one REST bucket for the repository's installation (the Actions
endpoints, a run's jobs and artifacts among them, share one counter). When it is spent GitHub answers HTTP 403,
"API rate limit exceeded for installation", even with `actions: read`. A job that learns its own run's verdicts from
that bucket loses them exactly when CI is busiest:
- cmux-next-base-linux.yml's `record` job read the legs' verdicts from /actions/runs/RUN/attempts/N/jobs. It got
  403 on all 4 tries in runs 46206931100 and 46224109531 (11-29) and in 2 of 3 runs on 11-28, so no green tip was
  recorded and every base run routed wide. cmux#66476 moved it to per-leg `base-green-JOB` artifacts.
- scripts/ci/ios_macos_leg.py (ios-kit reading the `ios macos` job) logged "ios macos leg: unread (HTTP 403)".

Inside one run a job's own state needs no REST read: pass it with `needs.<job>.outputs`, or upload a small artifact
in the producing job and `actions/download-artifact` it (no `run-id`) in the consumer. Both ride the runner's own
token, not the REST bucket. A read that truly needs the REST API (a sibling job still running) goes out on a CI pool
App token first (scripts/ci/ci_pool_tokens.py), never on PR code's env, and logs GitHub's body and X-RateLimit-*
headers when refused.

Handbook: cmuxterm-hq docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md (this test is its detector).

BASELINE lists the readers present when this guard started (2026-11-29). It may only shrink: a reader that is gone
must leave it too, so the list stays the true set. Adding to it needs a reason in the PR that adds it.
"""

from __future__ import annotations

import ast
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import github_token_budget_lint as lint  # noqa: E402
from github_token_polling import Scripts  # noqa: E402

# This run's id, as a workflow step, a github-script or a Python heredoc names it.
RUN_ID = (r"(?:\$\{?GITHUB_RUN_ID\}?|\$\{\{\s*github\.run_id\s*\}\}|\{os\.environ\[['\"]GITHUB_RUN_ID['\"]\]\}"
          r"|\$\{context\.runId\}|\{run_id\})")
# A REST path under repos/OWNER/REPO (a run's web URL, $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/..., is
# not one), or gh's run commands, which call the same endpoints.
# A cancel or force-cancel of this run is a write only REST can make, not a state read: it is not one either.
# An expression in the path is skipped whole: a quoted literal (`''` escapes a quote) may hold `}}`.
EXPR_IN_PATH = r"\$\{\{(?:[^'}]|'(?:[^']|'')*')*\}\}"
STEP_READ = re.compile(r"repos/(?:" + EXPR_IN_PATH + r"|[^\s\"'])*/actions/runs/" + RUN_ID + r"(?!\}?/(?:force-)?cancel\b)"
                       + r"|gh\s+run\s+(?:view|download|watch)\s+[\"']?" + RUN_ID)
# A script that takes the run id from its env and builds the jobs path from it.
SCRIPT_RUN_ID = re.compile(r"[\"']GITHUB_RUN_ID[\"']")
SCRIPT_READ = re.compile(r"repos/\{[^}]*\}/actions/runs/\{[^}]*\}/(?:attempts/\{[^}]*\}/)?jobs")
SCRIPT_TOKEN = re.compile(r"GH_TOKEN|GITHUB_TOKEN")
_GH_RUN_HINT = re.compile(r"gh\s+run\s+(?:view|download|watch)")

BASELINE: set[str] = {
    "auto-resume-nightly-notarization.yml: Download exact outer recovery artifact",
    # qcow2-grant and qcow2 run side by side (#80524): qcow2 publishes a one-time public key, qcow2-grant waits for it
    # and answers with encrypted presigned URLs, while both jobs still run, so neither needs nor an artifact download
    # (which sees only finished jobs) can carry it; both waits are bounded (120 tries).
    "cloud-vm-image-qcow2.yml: Encrypt the URLs to the qcow2 job's one-time public key",
    "cloud-vm-image-qcow2.yml: Receive the presigned URLs from qcow2-grant",
    "auto-resume-nightly-notarization.yml: Download exact stapled-app recovery artifact",
    "auto-resume-nightly-notarization.yml: Download outer polling metadata",
    "auto-resume-nightly-notarization.yml: Download stapled-app polling metadata",
    "ci-macos.yml: Wait for routed Linux preflight",
    "nightly.yml: Reuse a successful primary preparation",
    "screen-stream-eval.yml: a fail naming the last step reached",
    "screen-stream-eval.yml: the eval job's artifact",
    "scripts/ci/app_ffi_rescue.py",
    "scripts/ci/base_red_skip.py",
    "scripts/ci/ci_timing_readout.py",
    "scripts/ci/cmux_next_tree_notify.py",
    "scripts/ci/docs_only_paths.py",
    "scripts/ci/ffi_build_supersede.py",
    "scripts/ci/head_fail_fast.py",
    # ios-kit (ci/steps.toml) asks for the `ios macos` job while both still run, so neither needs nor an
    # artifact can carry it yet; it fails open (an unread verdict runs the simulator leg).
    "scripts/ci/ios_macos_leg.py",
    "scripts/ci/manual_dispatch_guard.py",
    "scripts/ci/nightly_next_hedge_verdict.py",
    # nightly-next-one asks whether the prebuild job (a sibling, still running) has started or uploaded yet, so
    # neither needs nor an artifact download can carry it; every wait fails over to compiling here (cmux#66768).
    "scripts/ci/nightly_prebuild.py",
    "scripts/ci/post_merge_batch.py",
    "scripts/ci/pr_router.py",
    "scripts/ci/stable_next_slack.py",
    # Added 2026-12-02: these landed while this step stopped at tests/test_ci_no_github_token_polling.py's red, so
    # this check never ran on them.
    # The ios-fast status post names the red fast gate (#69558): one jobs read, only when fast-gates failed and the
    # pipeline was skipped, after fast-gates ended (a needs), failing open to "unnamed". Its name is the failed job of
    # a reusable workflow, which no output carries yet; a candidate for an output of cmux-next-fast-gates.yml.
    "pr-router.yml: Post the verdict",
    # The same post, kept identical to pr-router.yml's (tests/test_ci_ios_fast_dispatch.py); FAST_GATES is '' here,
    # so the read never runs.
    "ios-fast-verdict-dispatch.yml: Post the verdict",
    # Added 2026-12-03: the macOS VM matrix job and nightly-next-one each wait for the other while both run (the DMG
    # artifact, the matrix job's verdict), so neither needs nor a download can carry it. One read a minute; a spent
    # bucket is waited out to the wait's deadline (read_failure), and the publish wait fails closed.
    "scripts/ci/macos_matrix_gate.py",
    # Added 2026-12-04: place-nightly-next-hedge waits for nightly-next-one's runner while that job runs, so no needs
    # output carries it. About 2 reads a run (one per 15 s, 10 min at most); a failed read is no hedge, never red.
    "scripts/ci/nightly_next_hedge_place.py",
    # Added 2026-12-08: nightly_golden.py watch-primary (cmux#74202) is the hedge asking whether nightly-next-one, a
    # sibling still running, failed on a compile error; no needs output or artifact exists until that job ends. One
    # read every 20 s while the hedge compiles; a refused read is "not failed" and names GitHub's reason
    # (github_refusal).
    "scripts/ci/nightly_golden.py",
}


# The second half of the class: a reader that fails open on a refusal and logs only "HTTP 403" (or nothing) hides
# which refusal it was, so 2 of 3 base-linux runs on 11-28 recorded nothing and nobody saw why. A script reader names
# GitHub's message and X-RateLimit-* headers through scripts/ci/github_refusal.py. SWALLOWS lists the readers that
# did not when this check started (2026-11-29); like BASELINE it may only shrink.
NAMES_REFUSAL = re.compile(r"\bgithub_refusal\b")
SWALLOWS: set[str] = set()


def step_reads_own_run(step: dict, job: dict, workflow: dict, scripts: Scripts) -> bool:
    if not isinstance(step, dict):
        return False
    text = str(step.get("run") or (step.get("with") or {}).get("script") or "")
    return bool(STEP_READ.search(text)) and lint.step_spends(step, job, workflow, scripts)


def script_reads_own_run(text: str, python: bool = True) -> bool:
    """The text match, and for a Python script the id the jobs path is built from can be this run's own.

    The text match alone flagged a script that names GITHUB_RUN_ID only to skip or link its own run while it reads
    other runs' jobs (nightly_next_supersede_queued.py, ios_internal_builder.py, ci_receipt.py). A script that does
    not parse is judged on the text match alone."""
    if "GITHUB_RUN_ID" not in text or "actions/runs/" not in text:
        return False
    if not (SCRIPT_RUN_ID.search(text) and SCRIPT_READ.search(text) and SCRIPT_TOKEN.search(text)):
        return False
    if not python:
        return True
    try:
        return bool(own_run_jobs_lines(text))
    except SyntaxError:
        return True


_FUNCS = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)


def own_run_jobs_lines(text: str) -> list[int]:
    """Lines of the jobs paths (repos/.../actions/runs/{X}/jobs, or /attempts/{N}/jobs) whose run id X can carry this
    run's GITHUB_RUN_ID. A value is this run's when it names GITHUB_RUN_ID or comes from one that does, through an
    assignment, a loop, a with, a call taking it (the call's result, and the parameter it lands in when the callee is
    defined here, also under another name it is kept as: reader = reader or run_jobs), a function returning it, or an
    argparse option defaulting to it. Names are merged per function and seen by nested ones, so a name that is this
    run's on any path is this run's everywhere in its scope: it may over-flag, never under-flag what it follows. A
    run id from a listing (run['id'] of a runs page that is not built from this run's id) is another run's."""
    tree = ast.parse(text)
    body: dict[ast.AST, list[ast.AST]] = {}
    parent: dict[ast.AST, ast.AST] = {}

    def walk(owner: ast.AST, node: ast.AST) -> None:
        for child in ast.iter_child_nodes(node):
            if isinstance(child, _FUNCS):
                parent[child] = owner
                walk(child, child)
            else:
                body.setdefault(owner, []).append(child)
                walk(owner, child)

    walk(tree, tree)
    scopes = [tree, *parent]
    defs: dict[str, list[ast.AST]] = {}
    for scope in parent:
        if not isinstance(scope, ast.Lambda):
            defs.setdefault(scope.name, []).append(scope)
    names: dict[ast.AST, set[str]] = {scope: set() for scope in scopes}
    attrs: set[str] = set()
    returns_own: set[str] = set()
    alias: dict[str, set[str]] = {}
    for node in ast.walk(tree):
        pairs: list = []
        if isinstance(node, ast.Assign):
            pairs = [(t, node.value) for t in node.targets]
        elif isinstance(node, (ast.AnnAssign, ast.NamedExpr)) and node.value is not None:
            pairs = [(node.target, node.value)]
        elif isinstance(node, _FUNCS):
            positional = node.args.posonlyargs + node.args.args
            pairs = list(zip(positional[len(positional) - len(node.args.defaults):], node.args.defaults))
            pairs += [(a, d) for a, d in zip(node.args.kwonlyargs, node.args.kw_defaults) if d is not None]
        elif isinstance(node, ast.keyword) and node.arg:
            pairs = [(ast.Name(id=node.arg), node.value)]
        for target, value in pairs:
            key = (target.arg if isinstance(target, ast.arg) else target.id if isinstance(target, ast.Name)
                   else target.attr if isinstance(target, ast.Attribute) else None)
            for n in ast.walk(value):
                ref = n.id if isinstance(n, ast.Name) else n.attr if isinstance(n, ast.Attribute) else None
                if key and ref in defs and ref != key:
                    alias.setdefault(key, set()).add(ref)

    def visible(scope: ast.AST | None) -> set[str]:
        seen: set[str] = set()
        while scope is not None:
            seen |= names[scope]
            scope = parent.get(scope)
        return seen

    def callee(call: ast.Call) -> tuple[str | None, bool]:
        f = call.func
        if isinstance(f, ast.Name):
            return f.id, True
        if isinstance(f, ast.Attribute):
            return f.attr, isinstance(f.value, ast.Name) and f.value.id in ("self", "cls")
        return None, False

    def own(expr: ast.AST, scope: ast.AST) -> bool:
        local = visible(scope)
        for n in ast.walk(expr):
            if isinstance(n, ast.Constant) and n.value == "GITHUB_RUN_ID":
                return True
            if isinstance(n, ast.Name) and n.id in local:
                return True
            if isinstance(n, ast.Attribute) and n.attr in attrs:
                return True
            if isinstance(n, ast.Call):
                name, direct = callee(n)
                if (direct and name in returns_own) or alias.get(name, set()) & returns_own:
                    return True
        return False

    def bind(target: ast.AST, scope: ast.AST) -> bool:
        changed = False
        for n in ast.walk(target):
            if isinstance(n, ast.Name) and n.id not in names[scope]:
                names[scope].add(n.id)
                changed = True
            elif isinstance(n, ast.Attribute) and n.attr not in attrs:
                attrs.add(n.attr)
                changed = True
        return changed

    def into_callee(node: ast.Call, scope: ast.AST) -> bool:
        changed = False
        name, _ = callee(node)
        for d in [d for target in {name} | alias.get(name, set()) for d in defs.get(target, [])]:
            positional = [a.arg for a in d.args.posonlyargs + d.args.args]
            if positional[:1] in (["self"], ["cls"]) and isinstance(node.func, ast.Attribute):
                positional = positional[1:]
            rest = [d.args.vararg.arg] if d.args.vararg else []
            for i, a in enumerate(node.args):
                if isinstance(a, ast.Starred):
                    if own(a, scope):
                        for p in positional[i:] + rest:
                            changed |= bind(ast.Name(id=p), d)
                    break
                if own(a, scope):
                    for p in (positional[i:i + 1] or rest):
                        changed |= bind(ast.Name(id=p), d)
            for k in node.keywords:
                if own(k.value, scope):
                    for p in ([k.arg] if k.arg else positional + [a.arg for a in d.args.kwonlyargs]):
                        changed |= bind(ast.Name(id=p), d)
        return changed

    def argparse_default(node: ast.Call, scope: ast.AST) -> bool:
        default = next((k.value for k in node.keywords if k.arg == "default"), None)
        if default is None or not own(default, scope):
            return False
        dest = next((k.value.value for k in node.keywords if k.arg == "dest" and isinstance(k.value, ast.Constant)),
                    None)
        flags = [a.value for a in node.args if isinstance(a, ast.Constant) and isinstance(a.value, str)]
        dest = dest or next((f.lstrip("-").replace("-", "_") for f in flags if f.startswith("--")),
                            flags[0].lstrip("-").replace("-", "_") if flags else None)
        if not dest or dest in attrs:
            return False
        attrs.add(dest)
        return True

    changed = True
    while changed:
        changed = False
        for scope in scopes:
            for node in body.get(scope, []):
                if isinstance(node, ast.Assign):
                    for t in node.targets:
                        if (isinstance(t, (ast.Tuple, ast.List)) and isinstance(node.value, (ast.Tuple, ast.List))
                                and len(t.elts) == len(node.value.elts)):
                            for te, ve in zip(t.elts, node.value.elts):
                                if own(ve, scope):
                                    changed |= bind(te, scope)
                        elif own(node.value, scope):
                            changed |= bind(t, scope)
                elif isinstance(node, (ast.AnnAssign, ast.AugAssign, ast.NamedExpr)):
                    if node.value is not None and own(node.value, scope):
                        changed |= bind(node.target, scope)
                elif isinstance(node, (ast.For, ast.AsyncFor, ast.comprehension)):
                    if own(node.iter, scope):
                        changed |= bind(node.target, scope)
                elif isinstance(node, (ast.With, ast.AsyncWith)):
                    for item in node.items:
                        if item.optional_vars is not None and own(item.context_expr, scope):
                            changed |= bind(item.optional_vars, scope)
                elif isinstance(node, ast.Return):
                    if (node.value is not None and scope in parent and not isinstance(scope, ast.Lambda)
                            and scope.name not in returns_own and own(node.value, scope)):
                        returns_own.add(scope.name)
                        changed = True
                elif isinstance(node, ast.Call):
                    if callee(node)[0] == "add_argument":
                        changed |= argparse_default(node, scope)
                    changed |= into_callee(node, scope)
    lines: set[int] = set()
    for scope in scopes:
        for node in body.get(scope, []):
            if not isinstance(node, ast.JoinedStr):
                continue
            parts = node.values
            for i, part in enumerate(parts):
                if i == 0 or not isinstance(part, ast.FormattedValue):
                    continue
                before = parts[i - 1]
                if not (isinstance(before, ast.Constant) and str(before.value).endswith("/actions/runs/")):
                    continue
                prefix = "".join(str(p.value) for p in parts[:i] if isinstance(p, ast.Constant))
                rest = "".join(str(p.value) if isinstance(p, ast.Constant) else "{}" for p in parts[i + 1:])
                if "repos/" in prefix and rest.startswith(("/jobs", "/attempts/{}/jobs")) and own(part.value, scope):
                    lines.add(node.lineno)
    return sorted(lines)


def readers(root: Path = ROOT) -> set[str]:
    found: set[str] = set()
    scripts = Scripts(root)
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        raw = path.read_text(encoding="utf-8")
        if "actions/runs/" not in raw and "\\" not in raw and not _GH_RUN_HINT.search(raw):
            continue
        workflow = yaml.load(raw, Loader=_YAML_LOADER) or {}
        if not isinstance(workflow, dict):
            continue
        for job in (workflow.get("jobs") or {}).values():
            if not isinstance(job, dict):
                continue
            for index, step in enumerate(job.get("steps") or []):
                if step_reads_own_run(step, job, workflow, scripts):
                    found.add(f"{path.name}: {step.get('name') or f'step {index + 1}'}")
    for path in sorted((root / "scripts").rglob("*")):
        if path.suffix in (".py", ".sh") and path.is_file():
            raw_bytes = path.read_bytes()
            if b"GITHUB_RUN_ID" not in raw_bytes or b"actions/runs/" not in raw_bytes:
                continue
            if script_reads_own_run(raw_bytes.decode("utf-8", errors="replace"), path.suffix == ".py"):
                found.add(str(path.relative_to(root)))
    return found


_ROOT_READERS: set[str] | None = None


def _cached_root_readers() -> set[str]:
    global _ROOT_READERS
    if _ROOT_READERS is None:
        _ROOT_READERS = readers(ROOT)
    return set(_ROOT_READERS)


class Detection(unittest.TestCase):
    OWN = "${{ github.token }}"

    def spots(self, run: str, token: str | None = None) -> bool:
        step = {"run": run, "env": {"GH_TOKEN": token or self.OWN}}
        return step_reads_own_run(step, {}, {}, Scripts(None))

    def test_own_run_jobs_and_artifacts_reads(self):
        self.assertTrue(self.spots('gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs"'))
        self.assertTrue(self.spots("gh api repos/${{ github.repository }}/actions/runs/${{ github.run_id }}/artifacts"))
        self.assertTrue(self.spots('gh run download "$GITHUB_RUN_ID" -n x'))

    def test_a_link_another_run_or_another_token_is_not_one(self):
        self.assertFalse(self.spots('echo "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"'))
        self.assertFalse(self.spots('gh api "repos/$GITHUB_REPOSITORY/actions/runs/$OTHER_RUN/jobs"'))
        self.assertFalse(self.spots('gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs"',
                                    "${{ steps.app.outputs.token }}"))

    def test_a_cancel_of_this_run_is_a_write_not_a_read(self):
        self.assertFalse(self.spots('curl -X POST "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/cancel"'))
        self.assertFalse(self.spots('gh api -X POST "repos/${{ github.repository }}/actions/runs/${{ github.run_id }}/force-cancel"'))
        self.assertFalse(self.spots('gh api -X POST "repos/$GITHUB_REPOSITORY/actions/runs/${GITHUB_RUN_ID}/cancel"'))
        self.assertTrue(self.spots('gh api "repos/$GITHUB_REPOSITORY/actions/runs/${GITHUB_RUN_ID}/cancelled_jobs"'))

    def test_a_script_building_its_own_jobs_path(self):
        self.assertTrue(script_reads_own_run(
            'run = env.get("GITHUB_RUN_ID")\ntoken = env.get("GH_TOKEN")\n'
            'read(f"/repos/{repo}/actions/runs/{run}/attempts/{attempt}/jobs")\n'))
        self.assertFalse(script_reads_own_run('run = env.get("GITHUB_RUN_ID")\nprint(f"{server}/actions/runs/{run}")\n'))

    TOKEN = 'token = env.get("GH_TOKEN")\n'

    def test_a_script_naming_its_own_id_only_to_skip_it_reads_other_runs(self):
        self.assertFalse(script_reads_own_run(
            self.TOKEN + 'me = os.environ["GITHUB_RUN_ID"]\n'
            'for run in listing():\n'
            '    if str(run["id"]) == me:\n        continue\n'
            '    read(f"repos/{repo}/actions/runs/{run[\'id\']}/jobs")\n'))

    def test_its_own_id_through_a_parameter_an_option_or_another_name(self):
        self.assertTrue(script_reads_own_run(
            self.TOKEN + 'def jobs(run_id):\n    return read(f"repos/{repo}/actions/runs/{run_id}/jobs")\n'
            'jobs(os.environ["GITHUB_RUN_ID"])\n'))
        self.assertTrue(script_reads_own_run(
            self.TOKEN + 'p.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID"))\n'
            'args = p.parse_args()\nread(f"repos/{repo}/actions/runs/{args.run_id}/jobs")\n'))
        self.assertTrue(script_reads_own_run(
            self.TOKEN + 'def own():\n    return os.environ["GITHUB_RUN_ID"]\n'
            'def jobs(run_id, reader=None):\n    reader = reader or fetch\n    return reader(run_id)\n'
            'def fetch(run):\n    return read(f"repos/{repo}/actions/runs/{run}/attempts/{n}/jobs")\n'
            'jobs(own())\n'))


class Ratchet(unittest.TestCase):
    def test_no_new_reader_and_no_stale_baseline_line(self):
        found = _cached_root_readers()
        new = sorted(found - BASELINE)
        gone = sorted(BASELINE - found)
        self.assertEqual(new, [], "these read their own run over REST on github.token; pass the state with "
                                  "needs outputs or an artifact instead (see this file's docstring): " + ", ".join(new))
        self.assertEqual(gone, [], "these no longer read their own run over REST: drop them from BASELINE: "
                                   + ", ".join(gone))


class RefusalNamed(unittest.TestCase):
    def test_every_script_reader_names_why_it_was_refused(self):
        scripts = {name for name in _cached_root_readers() if name.startswith("scripts/")}
        silent = {name for name in scripts if not NAMES_REFUSAL.search((ROOT / name).read_text(encoding="utf-8"))}
        new = sorted(silent - SWALLOWS)
        gone = sorted(SWALLOWS - silent)
        self.assertEqual(new, [], "these read their own run over REST and drop GitHub's reason when refused: name it "
                                  "with scripts/ci/github_refusal.py (refusal or describe): " + ", ".join(new))
        self.assertEqual(gone, [], "these now name the refusal (or no longer read): drop them from SWALLOWS: "
                                   + ", ".join(gone))

    def test_refusal_names_the_rate_limit_bucket(self):
        import urllib.error
        from email.message import Message

        from github_refusal import describe, refusal

        headers = Message()
        headers["X-RateLimit-Remaining"] = "0"
        headers["X-RateLimit-Resource"] = "core"
        body = b'{"message": "API rate limit exceeded for installation ID 1."}'
        line = refusal(body, headers)
        self.assertIn("API rate limit exceeded for installation", line)
        self.assertIn("X-RateLimit-Remaining=0", line)
        import io
        error = urllib.error.HTTPError("u", 403, "Forbidden", headers, io.BytesIO(body))
        self.assertTrue(describe(error).startswith("HTTP 403 (message="))
        self.assertEqual(describe(RuntimeError("boom")), "boom")


if __name__ == "__main__":
    unittest.main()
