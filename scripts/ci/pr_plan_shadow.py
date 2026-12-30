#!/usr/bin/env python3
"""Shadow of one plan job per push: which pull request workflows still start themselves, outside the plan.

cmuxterm-hq RFD 0217 part 3 (selection by impact) and RFD 0013 slice 4 (one shared plan job per push instead of one
route job per workflow). pr-router.yml's `route` job is that plan job for the workflows pr_router.json lists
(its callees): it reads the change once and starts only the ones the change can reach. Every other workflow with its
own `pull_request:` trigger into feat-cmux-next is started by GitHub on each matching head, and most begin with a
routing job of their own. This reads, for one head, which of those GitHub starts, and writes it beside the plan's
decision; it changes nothing (shadow). Moving a workflow into the plan is adding it to pr_router.json.

    pr_plan_shadow.py plan [--files FILE] [--action ACTION] [--workflows-dir DIR] [--summary FILE]
    pr_plan_shadow.py replay [--count N] [--ref REF]
    pr_plan_shadow.py compare [--count N] [--ref REF] [--repo OWNER/NAME]
    pr_plan_shadow.py outside                     the workflows outside the plan, one a line

`plan` reads the changed paths (FILE, one a line; default: the merge commit's HEAD^1..HEAD, as the route job does).
`replay` reads git only: each of the last N first-parent commits of REF as one pull request head (a squash merge is
its pull request's change) and prints how many workflows outside the plan GitHub would have started per head.
`compare` holds the plan against what ran: for each of the last N squash merges of REF it takes the pull request's
last head (and, when it carries a label, a `labeled` event), lists the workflows GitHub started there on `pull_request` (one Actions read per head), and counts the heads
where the plan named exactly those workflows outside it, with every miss (ran, not planned) and extra (planned, did
not run). A miss is the dangerous side: a workflow the plan would not have started.

The workflows outside the plan are held in pr_plan_outside.json, a list that only shrinks
(tests/test_ci_pr_plan_shadow.py): a new pull request workflow into feat-cmux-next is a router callee.

Tests: tests/test_ci_pr_plan_shadow.py.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))

import docs_only_paths  # noqa: E402,F401  (pr_router's import; named so a sparse checkout that lacks it fails here)
import workflow_paths_cover_inputs as filters  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
MANIFEST = HERE / "pr_router.json"
OUTSIDE = HERE / "pr_plan_outside.json"
BASE = "feat-cmux-next"
PLAN = "pr-router.yml"
DEFAULT_TYPES = ("opened", "synchronize", "reopened")
# The events a landed pull request's last head always saw: its push and its merge (`closed`). `compare` adds
# `labeled` for a pull request that carries a label (the landing labels are put on the last head).
LANDED_HEAD_ACTIONS = ("synchronize", "closed")


def load_triggers(path: Path) -> dict:
    """The workflow's `on:` block only: the text before its `jobs:` key, so the route job reads 300+ workflows in well
    under a second (the whole files are about 100,000 lines)."""
    try:
        import yaml  # noqa: PLC0415
    except ImportError:  # a runner with no PyYAML: the repository's vendored copy
        sys.path.insert(0, str(HERE / "_vendor"))
        import yaml  # noqa: PLC0415
    loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    text = path.read_text(encoding="utf-8")
    head = []
    for line in text.splitlines():
        if line.startswith("jobs:"):
            break
        head.append(line)
    events = filters.triggers(yaml.load("\n".join(head), Loader=loader) or {})
    # A workflow that writes `on:` after `jobs:` is read whole.
    return events or filters.triggers(yaml.load(text, Loader=loader) or {})


def callees(manifest: Path = MANIFEST) -> set[str]:
    return set(json.loads(manifest.read_text(encoding="utf-8"))["callees"])


def branch_admits(patterns: list[str] | None, branch: str = BASE) -> bool:
    """Whether a pull_request `branches:` filter admits BRANCH (none: every branch)."""
    if patterns is None:
        return True
    return filters.admits("paths", [str(p) for p in patterns], branch)


def own_starts(workflows: Path = WORKFLOWS, plan_callees: set[str] | None = None) -> dict[str, dict]:
    """{workflow file: its pull_request trigger config} for every workflow GitHub starts itself on a pull request into
    feat-cmux-next: neither the plan job nor one of its callees."""
    plan_callees = callees() if plan_callees is None else plan_callees
    out = {}
    for path in sorted(workflows.glob("*.y*ml")):
        if path.name == PLAN or path.name in plan_callees:
            continue
        try:
            events = load_triggers(path)
        except Exception:  # noqa: BLE001 - an unreadable workflow is counted as starting (it may)
            out[path.name] = {}
            continue
        if "pull_request" not in events:
            continue
        config = events["pull_request"] if isinstance(events["pull_request"], dict) else {}
        branches = config.get("branches")
        if branches is not None and not branch_admits(branches):
            continue
        ignored = config.get("branches-ignore")
        if ignored is not None and branch_admits(ignored):
            continue  # its checks run elsewhere for this base (a step of ci/steps.d)
        out[path.name] = config
    return out


def starts(config: dict, files: list[str] | None, action: str) -> bool:
    """Whether GitHub starts a workflow with this pull_request CONFIG for ACTION over FILES (None: unknown, starts)."""
    types = config.get("types") or DEFAULT_TYPES
    if action not in types:
        return False
    if files is None:
        return True
    if config.get("paths") is not None:
        return any(filters.admits("paths", [str(p) for p in config["paths"]], f) for f in files)
    if config.get("paths-ignore") is not None:
        return any(filters.admits("paths-ignore", [str(p) for p in config["paths-ignore"]], f) for f in files)
    return True


def plan(files: list[str] | None, action: str, workflows: Path = WORKFLOWS,
         plan_callees: set[str] | None = None) -> dict:
    """The shadow reading for one head: the workflows outside the plan GitHub starts, and those that start on any
    change (no path filter)."""
    outside = own_starts(workflows, plan_callees)
    started = sorted(name for name, config in outside.items() if starts(config, files, action))
    unfiltered = sorted(name for name, config in outside.items()
                        if config.get("paths") is None and config.get("paths-ignore") is None)
    return {"outside": len(outside), "started": started, "unfiltered": unfiltered,
            "files": None if files is None else len(files), "action": action}


def changed_files(rev: str = "HEAD") -> list[str] | None:
    done = subprocess.run(["git", "diff", "--no-renames", "--name-only", f"{rev}^1", rev],
                          capture_output=True, text=True, check=False, cwd=ROOT)
    return None if done.returncode else [p for p in done.stdout.splitlines() if p]


def summary_lines(reading: dict) -> list[str]:
    started = reading["started"]
    return [
        "### One plan per push (shadow, RFD 0217 part 3)",
        "",
        f"{len(started)} of {reading['outside']} pull request workflows outside the plan (pr_router.json) start "
        f"themselves on this head; {len(reading['unfiltered'])} of them start on every change (no path filter). "
        "Nothing here changes what runs.",
        "",
        *(f"- `{name}`" for name in started),
    ]


def replay(count: int, ref: str, workflows: Path = WORKFLOWS) -> dict:
    """Each of the last COUNT first-parent commits of REF as a pull request head (its squash diff, synchronize)."""
    commits = subprocess.run(["git", "rev-list", "--first-parent", f"-{count}", ref], capture_output=True,
                             text=True, check=True, cwd=ROOT).stdout.split()
    outside = own_starts(workflows)
    per_head, by_workflow, read = [], Counter(), 0
    for commit in commits:
        files = changed_files(commit)
        if files is None:
            continue
        read += 1
        started = [name for name, config in outside.items() if starts(config, files, "synchronize")]
        per_head.append(len(started))
        by_workflow.update(started)
    per_head.sort()
    return {
        "heads": read, "outside": len(outside),
        "starts_per_head_mean": round(sum(per_head) / read, 1) if read else None,
        "starts_per_head_p50": per_head[len(per_head) // 2] if per_head else None,
        "starts_per_head_p90": per_head[int(len(per_head) * 0.9)] if per_head else None,
        "most_started": by_workflow.most_common(15),
    }


def agreement(planned: set[str], ran: set[str]) -> dict:
    """One head: the workflows that ran but were not planned (misses) and planned but did not run (extras)."""
    return {"agree": planned == ran, "missed": sorted(ran - planned), "extra": sorted(planned - ran)}


def gh_json(path: str) -> object:
    done = run_bounded(["gh", "api", path], capture_output=True, text=True, check=False, timeout=60)
    if done.returncode:
        raise OSError(done.stderr.strip()[:200])
    return json.loads(done.stdout)


def started_at_head(repo: str, sha: str, outside: set[str], read=gh_json) -> set[str] | None:
    """The workflows outside the plan GitHub started on `pull_request` at SHA (None: unread)."""
    try:
        runs = read(f"repos/{repo}/actions/runs?head_sha={sha}&event=pull_request&per_page=100")["workflow_runs"]
    except (OSError, KeyError, TypeError, ValueError):
        return None
    return {Path(r.get("path", "").split("@")[0]).name for r in runs} & outside


def compare(count: int, ref: str, repo: str, workflows: Path = WORKFLOWS, read=gh_json) -> dict:
    """The plan against what ran, over the last COUNT squash merges of REF (see the module doc)."""
    log = subprocess.run(["git", "log", "--first-parent", f"-{count}", "--format=%H %s", ref], capture_output=True,
                         text=True, check=True, cwd=ROOT).stdout.splitlines()
    outside = own_starts(workflows)
    outside_names = set(outside)
    entries: list[tuple[int, list[str]]] = []
    for line in log:
        commit, _, subject = line.partition(" ")
        number = re.search(r"\(#(\d+)\)$", subject)
        files = changed_files(commit)
        if not number or files is None:
            continue
        entries.append((int(number.group(1)), files))

    def _check_entry(entry: tuple[int, list[str]]) -> tuple[int, dict] | None:
        pr_num, files = entry
        try:
            pr = read(f"repos/{repo}/pulls/{pr_num}")
            head, labeled = pr["head"]["sha"], bool(pr.get("labels"))
        except (OSError, KeyError, TypeError, ValueError):
            return None
        ran = started_at_head(repo, head, outside_names, read)
        if ran is None:
            return None
        actions = LANDED_HEAD_ACTIONS + (("labeled",) if labeled else ())
        planned = {name for name, config in outside.items() if any(starts(config, files, a) for a in actions)}
        return pr_num, agreement(planned, ran)

    if len(entries) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(entries))) as pool:
            checked = list(pool.map(_check_entry, entries))
    else:
        checked = [_check_entry(entry) for entry in entries]

    heads, agree, missed, extra, rows = 0, 0, Counter(), Counter(), []
    for item in checked:
        if item is None:
            continue
        pr_num, result = item
        heads += 1
        agree += result["agree"]
        missed.update(result["missed"])
        extra.update(result["extra"])
        if not result["agree"]:
            rows.append({"pr": pr_num, **{k: result[k] for k in ("missed", "extra")}})
    return {"heads": heads, "agree": agree, "missed_heads": sum(1 for r in rows if r["missed"]),
            "extra_heads": sum(1 for r in rows if r["extra"]), "missed": missed.most_common(),
            "extra": extra.most_common(), "disagreements": rows}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--files", type=Path)
    p.add_argument("--action", default="synchronize")
    p.add_argument("--workflows-dir", type=Path, default=WORKFLOWS)
    p.add_argument("--summary", type=Path)
    r = sub.add_parser("replay")
    r.add_argument("--count", type=int, default=200)
    r.add_argument("--ref", default=f"origin/{BASE}")
    c = sub.add_parser("compare")
    c.add_argument("--count", type=int, default=100)
    c.add_argument("--ref", default=f"origin/{BASE}")
    c.add_argument("--repo", default="manaflow-ai/cmux")
    sub.add_parser("outside")
    args = parser.parse_args(argv)
    if args.command == "outside":
        print("\n".join(sorted(own_starts())))
        return 0
    if args.command == "compare":
        print(json.dumps(compare(args.count, args.ref, args.repo), indent=1))
        return 0
    if args.command == "replay":
        print(json.dumps(replay(args.count, args.ref), indent=1))
        return 0
    files = ([p for p in args.files.read_text(encoding="utf-8").splitlines() if p] if args.files
             else changed_files())
    reading = plan(files, args.action, args.workflows_dir)
    print(json.dumps(reading))
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as out:
            out.write("\n".join(summary_lines(reading)) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
