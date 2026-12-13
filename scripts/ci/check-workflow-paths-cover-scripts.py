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
           gives push-only filters).
  self-edit a filter naming only the workflow itself: the push is a smoke run of an edit to the workflow, and the
           workflow's real runs are dispatched or scheduled with their own inputs.

    python3 scripts/ci/check-workflow-paths-cover-scripts.py [--root DIR] [--json]   # exit 1 when a gap is found
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402
import workflow_paths_cover_inputs as w  # noqa: E402  (GitHub's paths glob and the step walk, one implementation)


RELEASE = re.compile(r"deploy|release|publish|rollout|graduate|roll|rebake|repin|shelf|signed")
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


def find_gaps(root: Path) -> tuple[list[dict], int, list[dict]]:
    repo = w.Repo.load(root)
    walker = w.Walker(repo)
    gaps: list[dict] = []
    listed: list[dict] = []
    checked = 0
    directory = repo.root / ".github/workflows"
    for workflow in sorted([*directory.glob("*.yml"), *directory.glob("*.yaml")]):
        name = repo.rel(str(workflow)) or workflow.name
        try:
            document = w.load_yaml(workflow)
        except Exception:  # noqa: BLE001 - an unreadable workflow is the YAML lint's to report
            continue
        filtered = w.filtered_events(document)
        if "push" not in filtered:
            continue
        kind, patterns = filtered["push"]
        checked += 1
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
        for path, how in sorted(runs.items()):
            if not w.admits(kind, patterns, path):
                reason = listed_reason(name, patterns)
                (listed if reason else gaps).append({"workflow": name, "path": path, "how": how,
                                                     **({"listed": reason} if reason else {})})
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
