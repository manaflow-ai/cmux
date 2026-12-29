#!/usr/bin/env python3
"""Fail on a workflow finding this change adds: the actionlint findings at HEAD that its base does not have.

    workflow_start_lint.py --actionlint PATH [--base REV]

A workflow file GitHub cannot parse starts no job: the run ends `failure` with 0 jobs, no check run and no log, named
by its file path ("workflow did not start (0 jobs)"). When that file is a callee of pr-router.yml, every pull request
whose head carries it gets a pr-router run with 0 jobs, so no routed check runs (cmux#55346 put `continue-on-error`
twice in one step of cmux-next-size-budget.yml at 08:45Z on 2026-11-25; every head branched before #56090's fix at
10:26Z then failed pr-router, 300 runs in two hours, and helpers merged past it). Nothing linted feat-cmux-next pull
requests: ci-guards.yml's "Lint every workflow" runs in the CI guard group, which those skip unless labeled full-ci.

This runs actionlint (shellcheck and pyflakes off; the findings are the ones that stop a run starting or misread an
expression) over the workflows the change can reach, at HEAD and at BASE (a copy of BASE's .github/), and fails on
each finding HEAD has more of than BASE, matched by file, kind and message with line and column numbers dropped, so a
finding already on the base, or one that moved, never fails the change. `runner-label` findings are not compared: the
pool labels (cmux-linux) live in expressions and repository variables actionlint cannot read.

The workflows the change can reach (`scope`): each workflow file it adds, changes or deletes, and each workflow that
calls one of those (`uses: ./.github/workflows/NAME`, whose inputs and secrets actionlint checks against the callee).
A change to .github/actionlint.yaml or a local action under .github/actions/ reaches every workflow, and so does
--all. Over all 348 workflows (9 MB) each tree took 45-65 s, 95 s for the pair on a 4-vCPU runner and past the
pr-router step's 2 minutes on a 2-vCPU one (cmux#78407's ready-to-land router run, 2026-12-09 16:32Z): the route job
failed there, so nothing posted cmux/land-tier and the land queue waited on it. A change to three workflows lints four.

Exit 0: no new finding. 1: a new finding (each printed as a GitHub error annotation). 2: actionlint could not run.
"""
from __future__ import annotations

import argparse
import collections
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
IGNORED_KINDS = frozenset({"runner-label"})
POSITION = re.compile(r"\bline:?\s*\d+(,\s*col:?\s*\d+)?|\bcol(umn)?:?\s*\d+", re.IGNORECASE)


WORKFLOWS = ".github/workflows/"
# A change to one of these reaches every workflow: the lint's own configuration and the local actions steps call.
EVERY_WORKFLOW = (".github/actionlint.yaml", ".github/actionlint.yml", ".github/actions/")


def is_workflow(path: str) -> bool:
    return path.startswith(WORKFLOWS) and "/" not in path[len(WORKFLOWS):] and path.endswith((".yml", ".yaml"))


def scope(changed: list[str], trees: list[Path]) -> list[str] | None:
    """The workflow paths CHANGED can reach in TREES (sorted), or None for every workflow.

    A changed workflow, and every workflow in any of TREES that calls one (`./.github/workflows/NAME`)."""
    if any(path.startswith(EVERY_WORKFLOW) for path in changed):
        return None
    reached = {path for path in changed if is_workflow(path)}
    if not reached:
        return []
    callees = tuple(f"./{path}" for path in reached)
    for tree in trees:
        folder = tree / WORKFLOWS
        if not folder.is_dir():
            continue
        for file in folder.iterdir():
            rel = f"{WORKFLOWS}{file.name}"
            if rel in reached or not is_workflow(rel):
                continue
            try:
                text = file.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if any(callee in text for callee in callees):
                reached.add(rel)
    return sorted(reached)


def changed_paths(base: str) -> list[str]:
    """The paths under .github/ that differ between BASE and the checkout's HEAD."""
    out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--", ".github"],
                         cwd=ROOT, capture_output=True, check=True).stdout
    return [path for path in os.fsdecode(out).split("\0") if path]


def head_scope_complete() -> bool:
    """A complete, unchanged workflow checkout can supply both trees' caller scope.

    A caller whose text differs or exists on only one side is itself in changed_paths.
    Every unchanged caller has identical text on both sides. Fall back to scanning
    both trees for local edits or a sparse checkout missing any HEAD workflow.
    """
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_list = pool.submit(
            subprocess.run,
            ["git", "ls-tree", "-r", "--name-only", "-z", "HEAD", "--", WORKFLOWS],
            cwd=ROOT, capture_output=True, check=True,
        )
        f_diff = pool.submit(
            subprocess.run,
            ["git", "diff", "--quiet", "--no-ext-diff", "HEAD", "--", WORKFLOWS],
            cwd=ROOT, capture_output=True, check=False,
        )
        listed = f_list.result().stdout
        diff_rc = f_diff.result().returncode
    if any(not (ROOT / p).is_file() for p in os.fsdecode(listed).split("\0") if is_workflow(p)):
        return False
    return diff_rc == 0


def findings(actionlint: str, tree: Path, files: list[str] | None = None) -> list[dict]:
    """actionlint's findings for FILES under TREE (default: every workflow under TREE/.github/workflows); an empty
    list when it found none. A file of FILES that TREE lacks (added or deleted by the change) is left out."""
    if not (tree / ".github" / "workflows").is_dir():
        return []
    args = []
    if files is not None:
        args = [path for path in files if (tree / path).is_file()]
        if not args:
            return []
    proc = run_bounded([actionlint, "-shellcheck=", "-pyflakes=", "-format", "{{json .}}", *args], cwd=tree,
                          capture_output=True, text=True, timeout=300, check=False)
    # 0: none; 1: findings; anything else is actionlint failing to run.
    if proc.returncode not in (0, 1):
        raise RuntimeError(f"actionlint exited {proc.returncode} in {tree}: {proc.stderr.strip()[:2000]}")
    out = proc.stdout.strip()
    return [f for f in (json.loads(out) if out else []) if f.get("kind") not in IGNORED_KINDS]


def key(finding: dict) -> tuple[str, str, str]:
    """A finding with its positions dropped, so one that only moved matches its base twin."""
    return finding.get("filepath", ""), finding.get("kind", ""), POSITION.sub("", finding.get("message", ""))


def new_findings(head: list[dict], base: list[dict]) -> list[dict]:
    """HEAD's findings beyond BASE's count of the same key, in HEAD's order."""
    left = collections.Counter(key(f) for f in base)
    added = []
    for finding in head:
        k = key(finding)
        if left[k]:
            left[k] -= 1
        else:
            added.append(finding)
    return added


ACTIONLINT_PATHS = (".github/workflows", ".github/actions", ".github/actionlint.yaml", ".github/actionlint.yml")


def _base_archive_paths(rev: str, listed: set[str], files: list[str] | None) -> list[str]:
    """Paths under .github/ actionlint needs from REV, skipping unrelated trees (e.g. nightly-step-coverage.d)."""
    paths: list[str] = [p for p in (".github/actionlint.yaml", ".github/actionlint.yml") if p in listed]
    if any(p.startswith(".github/actions/") for p in listed):
        paths.append(".github/actions")
    if not any(p.startswith(WORKFLOWS) for p in listed):
        return paths
    if files is None:
        paths.append(".github/workflows")
        return paths
    # If any targeted workflow references a local reusable workflow (./.github/workflows/) at HEAD or in the diff
    # from REV, archive .github/workflows so actionlint can resolve every callee; otherwise archive only the target
    # workflow files themselves so a blobless partial clone fetches no untouched blobs.
    needs_all_workflows = False
    for rel in files:
        head_file = ROOT / rel
        if head_file.is_file():
            try:
                if "./.github/workflows/" in head_file.read_text(encoding="utf-8", errors="replace"):
                    needs_all_workflows = True
                    break
            except OSError:
                needs_all_workflows = True
                break
    if not needs_all_workflows and files:
        diff = subprocess.run(["git", "diff", "--no-ext-diff", rev, "HEAD", "--", *files], cwd=ROOT,
                              capture_output=True, text=True, check=False)
        if diff.returncode != 0 or "./.github/workflows/" in diff.stdout:
            needs_all_workflows = True
    if needs_all_workflows:
        paths.append(".github/workflows")
    else:
        paths.extend(p for p in files if p in listed)
    return paths


def base_tree(rev: str, into: Path, files: list[str] | None = None) -> bool:
    """Write REV's actionlint-relevant .github/ paths under INTO (a git repository, so actionlint finds its project);
    False when REV has none."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_init = pool.submit(subprocess.run, ["git", "init", "-q", str(into)], check=True)
        f_list = pool.submit(
            subprocess.run,
            ["git", "ls-tree", "-r", "--name-only", rev, "--", *ACTIONLINT_PATHS],
            cwd=ROOT, capture_output=True, text=True, check=True,
        )
        f_init.result()
        listed = set(f_list.result().stdout.split())
    if not listed:
        return False
    archive_paths = _base_archive_paths(rev, listed, files)
    if not archive_paths:
        return False
    archive_cmd = ["git", "archive", "--format=tar", rev, "--", *archive_paths]
    tar_cmd = ["tar", "-x", "-C", str(into)]
    archive_proc = subprocess.Popen(archive_cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        tar_proc = subprocess.Popen(tar_cmd, stdin=archive_proc.stdout, stderr=subprocess.PIPE)
        assert archive_proc.stdout is not None
        archive_proc.stdout.close()
        _, tar_err = tar_proc.communicate()
        archive_err = archive_proc.stderr.read() if archive_proc.stderr is not None else b""
        archive_rc = archive_proc.wait()
        tar_rc = tar_proc.returncode
    finally:
        if archive_proc.stderr is not None:
            archive_proc.stderr.close()
    if archive_rc != 0:
        raise subprocess.CalledProcessError(archive_rc, archive_cmd, stderr=archive_err)
    if tar_rc != 0:
        raise subprocess.CalledProcessError(tar_rc, tar_cmd, stderr=tar_err)
    return True


def annotate(finding: dict) -> str:
    message = finding.get("message", "").replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    return (f"::error file={finding.get('filepath')},line={finding.get('line')},col={finding.get('column')},"
            f"title=workflow finding this change adds ({finding.get('kind')})::{message}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--actionlint", required=True, help="the actionlint binary")
    parser.add_argument("--base", default="HEAD^1", help="the revision to compare with (default HEAD^1)")
    parser.add_argument("--all", action="store_true", help="lint every workflow, not only those the change reaches")
    args = parser.parse_args(argv)
    try:
        changed = None if args.all else changed_paths(args.base)
        if changed is not None and scope(changed, []) == []:
            print(f"workflow_start_lint: no workflow, local action or lint config changed since {args.base}")
            return 0
        with tempfile.TemporaryDirectory(prefix="workflow-start-lint-") as tmp:
            base_root = Path(tmp)
            has_base = None
            files = None if changed is None else scope(changed, [ROOT])
            if files is not None and not head_scope_complete():
                has_base = base_tree(args.base, base_root)
                files = scope(changed, [ROOT, base_root])
            head = findings(args.actionlint, ROOT, files)
            # New findings are a multiset difference. An empty head cannot add
            # findings, so it needs neither the base archive nor base actionlint.
            # This avoids a promisor fetch for BASE's .github in a partial clone.
            if head and has_base is None:
                has_base = base_tree(args.base, base_root, files)
            base = findings(args.actionlint, base_root, files) if head and has_base else []
    except (RuntimeError, subprocess.SubprocessError, OSError, json.JSONDecodeError) as err:
        print(f"workflow_start_lint: could not lint: {err}", file=sys.stderr)
        return 2
    added = new_findings(head, base)
    linted = "every workflow" if files is None else f"{len(files)} workflow(s) the change reaches"
    base_report = f"{len(base)} at {args.base}" if head else "base lint unnecessary (clean HEAD)"
    print(f"workflow_start_lint: {linted}; {len(head)} finding(s) at HEAD, {base_report}, {len(added)} new")
    for finding in added:
        print(annotate(finding))
        print(f"{finding.get('filepath')}:{finding.get('line')}:{finding.get('column')}: {finding.get('message')} "
              f"[{finding.get('kind')}]")
    if added:
        print("A workflow GitHub cannot parse starts 0 jobs, and when pr-router.yml calls it every pull request's router "
              "run fails with it. Fix the finding; never merge past a 0-job router run.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    sys.exit(main())
