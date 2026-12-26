#!/usr/bin/env python3
"""A push-filtered workflow starts when a script it runs changes.

A workflow whose `push` trigger has a `paths:` (or `paths-ignore:`) filter runs on the base branch only for the files
the filter admits. When a step runs a tracked script outside the filter, a fix to that script lands and never re-runs
the workflow, so a red on the base stays up until something else touches a listed path (2026-11-29: #67615 fixed
scripts/ci/r2-ephemeral-token.py, which a publish workflow runs, and feat-cmux-next stayed red for hours).

workflow_paths_cover_inputs.py follows the inputs of the *tests* a filtered event runs, and it leaves push-only
filters out. This checks the other half: every tracked file a `push` event's step runs directly (a command's first
word, an interpreter's script, a `for` list, resolved as that checker resolves them) and every local action a step
uses (`uses: ./.github/actions/X`, its directory) must be admitted by that workflow's push filter. It does not follow
what those scripts import or source (the tests checker does that for tests). A path it cannot resolve without guessing
(one holding `$VAR` or `${{ }}`) is skipped.

Two kinds of push filter are listed, not failed:
  release  a workflow that deploys, releases, publishes or rolls out (its name says so): its push filter picks what
           ships, and a shared CI script edit must not ship a deploy (the same reading workflow_paths_cover_inputs.py
           gives push-only filters). LEFT_OUT names a release workflow whose name does not, script by script.
  self-edit a filter naming only the workflow itself: the push is a smoke run of an edit to the workflow, and the
           workflow's real runs are dispatched or scheduled with their own inputs.

    python3 scripts/ci/check-workflow-paths-cover-scripts.py [--root DIR] [--json]   # exit 1 when a gap is found
"""
from __future__ import annotations

import argparse
import contextlib
import json
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402
import workflow_paths_cover_inputs as w  # noqa: E402  (GitHub's paths glob and the step walk, one implementation)


RELEASE = re.compile(r"deploy|release|publish|rollout|graduate|roll|rebake|repin|shelf|signed")
# Release workflows whose name does not say so, with the scripts their push filter leaves out on purpose. Any other
# script they run must still be admitted.
LEFT_OUT = {
    # Every push deploys production; the Cloud journey's scripts only test what it serves (cmux run 51865075355).
    ".github/workflows/cmux-vm.yml": {
        "scripts/cmux-next/cloud-journey-ci.sh",
        "scripts/cmux-next/cloud-journey-proof-record.sh",
        "scripts/cmux-next/cloud-journey.ts",
    },
    # Every push deploys the hub; the script only checks the order of its production deploys.
    ".github/workflows/device-hub.yml": {"scripts/cmux-next/release/worker-release.ts"},
}
# A workflow whose own fix is in flight in another PR; drop the entry when that PR merges.
PENDING: dict[str, str] = {}


def listed_reason(name: str, patterns: list[str]) -> str | None:
    if name in PENDING:
        return f"pending {PENDING[name]}"
    if RELEASE.search(Path(name).name):
        return "release"
    if not [p for p in patterns if p != name]:
        return "self-edit"
    return None


def local_actions(document) -> list[str]:
    """The `./` actions any step of the workflow uses (repo directories)."""
    out = []
    for job in w.mapping(w.mapping(document).get("jobs")).values():
        steps = job.get("steps") if isinstance(job, dict) else None
        for step in steps if isinstance(steps, list) else []:
            uses = str(step.get("uses") or "") if isinstance(step, dict) else ""
            if uses.startswith("./") and not uses.startswith("./.github/workflows/"):
                out.append(os.path.normpath(uses[2:]))
    return out


# A `case` clause's pattern list (`a|b)`) names words to match, not commands. The lexer the walk shares splits it at
# `|` and `)` into one-word commands, so a path in a pattern read as a script the step runs (cas-replay.yml's
# `...|cmux-tui/Cargo.lock)`, #70636). A clause opens the case body or follows `;;`, `;&` or `;;&`.
CASE = re.compile(r"\bcase\s.*?\sin\b(?P<body>.*?)\besac\b", re.S)
CASE_PATTERNS = re.compile(r"(?P<lead>^|;;&?|;&)[ \t]*\(?[^\s;&|()]+(?:[ \t]*\|[ \t]*[^\s;&|()]+)*[ \t]*\)", re.M)


def without_case_patterns(run: str) -> str:
    """The run text with each `case` clause's patterns taken out; the clause's commands stay."""
    def strip(match: re.Match) -> str:
        start, end = match.span("body")
        body = CASE_PATTERNS.sub(lambda clause: clause.group("lead") + " ", match.string[start:end])
        return match.string[match.start():start] + body + match.string[end:match.end()]
    return CASE.sub(strip, re.sub(r"\\\n", " ", run))


def run_scripts(walker: "w.Walker", repo: "w.Repo", run: str, cwd: str, env: dict[str, str]) -> list[str]:
    """The tracked files a step's run text runs directly."""
    run = without_case_patterns(run)
    env = {"GITHUB_WORKSPACE": str(repo.root), **env}
    found: list[str] = []
    for words in w.shell_words(run, None, env, []):
        if words[0] == "cd" and len(words) == 2 and "$" not in words[1] and not words[1].startswith("-"):
            target = os.path.normpath(os.path.join(cwd, words[1]))
            if repo.is_dir(repo.rel(target)):
                cwd = target
            continue
        for word in w.run_targets(words):
            found.extend(walker.word_paths(word, cwd))
    return list(dict.fromkeys(found))


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all slices finished


_WF_REPO: "w.Repo | None" = None
_WF_LIST: list[Path] = []


def _scan_workflow_one(repo: "w.Repo", walker: "w.Walker", workflow: Path) -> tuple[int, list[dict], list[dict]]:
    try:
        raw_b = workflow.read_bytes()
    except OSError:
        return 0, [], []
    if rb"\x" not in raw_b and rb"\u" not in raw_b and (b"push" not in raw_b or b"paths" not in raw_b):
        return 0, [], []
    name = repo.rel(str(workflow)) or workflow.name
    try:
        document = w.load_yaml(workflow)
    except Exception:  # noqa: BLE001 - an unreadable workflow is the YAML lint's to report
        return 0, [], []
    filtered = w.filtered_events(document)
    if "push" not in filtered:
        return 0, [], []
    kind, patterns = filtered["push"]
    runs: dict[str, str] = {}
    for run, workdir, env in w.steps_for(repo, document, "push", unknown=walker.note_unknown):
        if "$" in workdir:
            continue
        cwd = repo.abs(os.path.normpath(workdir)) if workdir and workdir != "." else str(repo.root)
        try:
            run = gh_expressions.EXPRESSION.sub("$__EXPR", run)
        except gh_expressions.Unterminated:
            continue
        for script in run_scripts(walker, repo, run, cwd, env):
            runs.setdefault(script, "run")
    for action in local_actions(document):
        for leaf in ("action.yml", "action.yaml"):
            if repo.is_file(f"{action}/{leaf}"):
                runs.setdefault(f"{action}/{leaf}", "uses")
    wf_gaps: list[dict] = []
    wf_listed: list[dict] = []
    for path, how in sorted(runs.items()):
        if not w.admits(kind, patterns, path):
            reason = "release" if path in LEFT_OUT.get(name, ()) else listed_reason(name, patterns)
            (wf_listed if reason else wf_gaps).append({"workflow": name, "path": path, "how": how,
                                                       **({"listed": reason} if reason else {})})
    return 1, wf_gaps, wf_listed


def _scan_workflow_slice(bounds: tuple[int, int]) -> tuple[int, list[dict], list[dict]]:
    start, end = bounds
    repo = _WF_REPO
    assert repo is not None
    walker = w.Walker(repo)
    workflows = _WF_LIST
    checked = 0
    gaps: list[dict] = []
    listed: list[dict] = []
    for i in range(start, end):
        c, g, l_items = _scan_workflow_one(repo, walker, workflows[i])
        checked += c
        if g:
            gaps.extend(g)
        if l_items:
            listed.extend(l_items)
    return checked, gaps, listed


def find_gaps(root: Path) -> tuple[list[dict], int, list[dict]]:
    repo = w.Repo.load(root)
    directory = repo.root / ".github/workflows"
    workflows = sorted([*directory.glob("*.yml"), *directory.glob("*.yaml")])
    if not workflows:
        return [], 0, []
    gaps: list[dict] = []
    listed: list[dict] = []
    checked = 0
    global _WF_REPO, _WF_LIST
    prev_repo = _WF_REPO
    prev_list = _WF_LIST
    _WF_REPO = repo
    _WF_LIST = workflows
    try:
        n_items = len(workflows)
        workers = min(os.cpu_count() or 1, 8)
        if (
            n_items >= 16
            and workers >= 2
            and sys.platform != "win32"
            and threading.active_count() == 1
            and not multiprocessing.current_process().daemon
            and getattr(sys.modules.get(__name__), "_scan_workflow_slice", None) is _scan_workflow_slice
        ):
            chunk_size = max(4, (n_items + workers * 2 - 1) // (workers * 2))
            slices = [(i, min(i + chunk_size, n_items)) for i in range(0, n_items, chunk_size)]
            try:
                with _managed_fork_pool(workers) as pool:
                    for c, g, l_items in pool.map(_scan_workflow_slice, slices):
                        checked += c
                        if g:
                            gaps.extend(g)
                        if l_items:
                            listed.extend(l_items)
                return gaps, checked, listed
            except (OSError, ValueError):
                pass
        checked, gaps, listed = _scan_workflow_slice((0, n_items))
    finally:
        _WF_REPO = prev_repo
        _WF_LIST = prev_list
    return gaps, checked, listed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    gaps, checked, listed = find_gaps(Path(args.root))
    if args.json:
        print(json.dumps({"gaps": gaps, "checked": checked, "listed": listed}, indent=2))
    else:
        for gap in gaps:
            print(f"{gap['workflow']}: its push filter does not admit {gap['path']}, which a step {gap['how']}s; "
                  "a fix to it never re-runs this workflow on the base")
        counts: dict[str, int] = {}
        for item in listed:
            counts[item["listed"]] = counts.get(item["listed"], 0) + 1
        extra = ", ".join(f"{n} {k}" for k, n in sorted(counts.items()))
        print(f"{len(gaps)} gap(s) in {checked} push-filtered workflow(s)" + (f"; listed, not failed: {extra}" if extra else ""))
    return 1 if gaps else 0


if __name__ == "__main__":
    sys.exit(main())
