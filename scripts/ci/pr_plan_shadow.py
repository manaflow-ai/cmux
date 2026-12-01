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
    pr_plan_shadow.py compare-steps [--count N] [--ref REF] [--repo OWNER/NAME]
    pr_plan_shadow.py outside                     the workflows outside the plan, one a line

`plan` reads the changed paths (FILE, one a line; default: the merge commit's HEAD^1..HEAD, as the route job does).
`replay` reads git only: each of the last N first-parent commits of REF as one pull request head (a squash merge is
its pull request's change) and prints how many workflows outside the plan GitHub would have started per head.
`compare` holds the plan against what ran: for each of the last N squash merges of REF it takes the pull request's
last head, lists the workflows GitHub started there on `pull_request` (one Actions read per head), and counts the heads
where the plan named exactly those workflows outside it, with every miss (ran, not planned) and extra (planned, did
not run). A miss is the dangerous side: a workflow the plan would not have started.
A `labeled` or `unlabeled` event counts for the last head only when the pull request's timeline shows one after that
head's first run started (the label state the run actually had), not merely because the pull request carries a label. The change is the pull
request's own files at that head (pr_files), not the squash commit's, which can be empty.
`compare-steps` does the same one level down, for the step table (ci/steps.toml): the plan is the table's route of the
change for the `linux` job (ci_steps.route, tier pr, the job's own --pr-scope setting, the table at the merge), and
what ran is every step the `pr pipeline / linux` jobs of the head's pr-router.yml run logged (a step's log group, or
its skipped/stopped notice: routed, then cut by fail-fast or the budget).

The workflows outside the plan are held in pr_plan_outside.json, a list that only shrinks
(tests/test_ci_pr_plan_shadow.py): a new pull request workflow into feat-cmux-next is a router callee.

Tests: tests/test_ci_pr_plan_shadow.py.
"""
from __future__ import annotations

import argparse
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

WORKFLOWS = ROOT / ".github" / "workflows"
MANIFEST = HERE / "pr_router.json"
OUTSIDE = HERE / "pr_plan_outside.json"
BASE = "feat-cmux-next"
PLAN = "pr-router.yml"
DEFAULT_TYPES = ("opened", "synchronize", "reopened")
# The step table's job the step plan covers, and the jobs that run it on a pull request.
STEP_JOB = "linux"
STEP_JOB_PREFIX = "pr pipeline / linux"
# The events a landed pull request's last head always saw: its push and its merge (`closed`). `compare` adds the
# label events its timeline shows while that head was the head (label_actions_at_head).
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


def step_plan(files: list[str] | None, pr_scope: bool) -> list[str] | None:
    """The step table's plan for the change: the `linux` steps ci_steps.route selects (tier pr, PR_SCOPE as the job
    runs it). None when the table does not load here: the shadow says so and changes nothing."""
    try:
        import ci_steps  # noqa: PLC0415

        return sorted(ci_steps.route(ci_steps.load(), files, pr_scope=pr_scope, tier="pr").get(STEP_JOB, []))
    except Exception:  # noqa: BLE001 - a shadow never fails its job
        return None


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
        *step_summary(reading.get("steps", "absent")),
    ]


def step_summary(steps) -> list[str]:
    if steps == "absent":
        return []
    if steps is None:
        return ["", "The step table did not load here: no step plan for this head."]
    return ["", f"The step table plans {len(steps)} `{STEP_JOB}` step(s) for this change (ci_steps.route; "
                f"`compare-steps` holds this against what the linux jobs ran): "
                + (", ".join(f"`{n}`" for n in steps) or "none")]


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
    try:
        done = subprocess.run(["gh", "api", path], capture_output=True, text=True, check=False, timeout=60)
    except subprocess.TimeoutExpired as why:
        raise OSError(f"gh api {path}: timed out") from why
    if done.returncode:
        raise OSError(done.stderr.strip()[:200])
    return json.loads(done.stdout)


def gh_text(path: str) -> str:
    # A job log holds terminal colour codes; some gh builds refuse to print them without --allow-escape-sequences
    # (and an older gh does not know the flag): try with it, then without.
    for extra in (["--allow-escape-sequences"], []):
        try:
            done = subprocess.run(["gh", "api", *extra, path], capture_output=True, text=True, check=False,
                                  timeout=120, errors="replace")
        except subprocess.TimeoutExpired as why:
            raise OSError(f"gh api {path}: timed out") from why
        if done.returncode == 0:
            return re.sub(r"\x1b\[[0-9;]*m", "", done.stdout)
        if "unknown flag" not in done.stderr:
            break
    raise OSError(done.stderr.strip()[:200])


LABEL_ACTIONS = ("labeled", "unlabeled")


def label_actions_at_head(repo: str, number: str, since: str, read=gh_json) -> tuple[str, ...]:
    """The label events (LABEL_ACTIONS) the pull request's timeline shows at or after SINCE (an ISO time: the last
    head's first run), so only the label state the head's runs actually saw counts. Unread: none."""
    try:
        events = read(f"repos/{repo}/issues/{number}/events?per_page=100")
    except (OSError, TypeError, ValueError):
        return ()
    seen = {e.get("event") for e in events if isinstance(e, dict) and e.get("event") in LABEL_ACTIONS
            and (e.get("created_at") or "") >= since}
    return tuple(a for a in LABEL_ACTIONS if a in seen)


def pr_files(repo: str, pr: dict, squash: list[str] | None, read=gh_json) -> list[str] | None:
    """The pull request's own changed files at its last head, as GitHub's path filters saw them (its files API, up to
    100), else the squash diff. A squash can be empty or smaller (the same change landed first through another pull
    request), and judging the plan by it would call a workflow GitHub rightly started a miss."""
    if int(pr.get("changed_files") or 0) <= 100:
        try:
            return [f["filename"] for f in read(f"repos/{repo}/pulls/{pr['number']}/files?per_page=100")]
        except (OSError, KeyError, TypeError, ValueError):
            pass
    return squash


def head_runs(repo: str, sha: str, read=gh_json, pages: int = 5) -> list[dict] | None:
    """Every pull_request run at SHA, all pages (a landed head can have 180+: each label event starts a set), so the
    earliest one (the push) is really the earliest. None when a page is unread."""
    runs: list[dict] = []
    for page in range(1, pages + 1):
        try:
            got = read(f"repos/{repo}/actions/runs?head_sha={sha}&event=pull_request&per_page=100&page={page}")
            runs += got["workflow_runs"]
            total = int(got.get("total_count") or 0)
        except (OSError, KeyError, TypeError, ValueError):
            return None
        if len(runs) >= total or not got["workflow_runs"]:
            break
    return runs


def started_at_head(repo: str, sha: str, outside: set[str], read=gh_json) -> set[str] | None:
    """The workflows outside the plan GitHub started on `pull_request` at SHA (None: unread)."""
    runs = head_runs(repo, sha, read)
    if runs is None:
        return None
    return {Path(r.get("path", "").split("@")[0]).name for r in runs} & outside


def compare(count: int, ref: str, repo: str, workflows: Path = WORKFLOWS, read=gh_json) -> dict:
    """The plan against what ran, over the last COUNT squash merges of REF (see the module doc)."""
    log = subprocess.run(["git", "log", "--first-parent", f"-{count}", "--format=%H %s", ref], capture_output=True,
                         text=True, check=True, cwd=ROOT).stdout.splitlines()
    outside = own_starts(workflows)
    heads, agree, missed, extra, rows = 0, 0, Counter(), Counter(), []
    for line in log:
        commit, _, subject = line.partition(" ")
        number = re.search(r"\(#(\d+)\)$", subject)
        files = changed_files(commit)
        if not number or files is None:
            continue
        try:
            pr = read(f"repos/{repo}/pulls/{number.group(1)}")
            head = pr["head"]["sha"]
        except (OSError, KeyError, TypeError, ValueError):
            continue
        files = pr_files(repo, pr, files, read)
        runs = head_runs(repo, head, read)
        if not runs:
            continue
        ran = {Path(r.get("path", "").split("@")[0]).name for r in runs} & set(outside)
        first = min(r.get("created_at") or "" for r in runs)
        actions = LANDED_HEAD_ACTIONS + label_actions_at_head(repo, number.group(1), first, read)
        planned = {name for name, config in outside.items() if any(starts(config, files, a) for a in actions)}
        result = agreement(planned, ran)
        heads += 1
        agree += result["agree"]
        missed.update(result["missed"])
        extra.update(result["extra"])
        if not result["agree"]:
            rows.append({"pr": int(number.group(1)), **{k: result[k] for k in ("missed", "extra")}})
    return {"heads": heads, "agree": agree, "missed_heads": sum(1 for r in rows if r["missed"]),
            "extra_heads": sum(1 for r in rows if r["extra"]), "missed": missed.most_common(),
            "extra": extra.most_common(), "disagreements": rows}


def table_at(commit: str):
    """The step table (ci/steps.toml and ci/steps.d) as it was at COMMIT."""
    import ci_steps  # noqa: PLC0415

    def show(path: str) -> str:
        return subprocess.run(["git", "show", f"{commit}:{path}"], capture_output=True, text=True, check=True,
                              cwd=ROOT).stdout

    names = subprocess.run(["git", "ls-tree", "--name-only", commit, "ci/steps.d/"], capture_output=True, text=True,
                           check=True, cwd=ROOT).stdout.split()
    entries = {Path(n).stem: show(n) for n in names if n.endswith(".toml")}
    return ci_steps.parse(ci_steps.merge_entries(ci_steps.tomllib.loads(show("ci/steps.toml")), entries))


def steps_in_log(text: str, names) -> tuple[set[str], bool]:
    """The table steps a `ci/run run` job log shows as routed (a step's log group, or its skipped, stopped or cut
    notice) and whether the job ran with --pr-scope."""
    names = set(names)
    ran = {m for m in re.findall(r"##\[group\](\S+)", text) if m in names}
    ran |= {m for m in re.findall(r"##\[(?:notice|warning)\](?:step )?(\S+) (?:skipped|stopped|was cut)", text)
            if m in names}
    ran |= {m for m in re.findall(r"title=Step table::step (\S+) (?:skipped|stopped|was cut)", text) if m in names}
    scope = bool(re.search(r"CI_PR_PIPELINE_LINUX_PR_SCOPE: 1\b", text))
    return ran, scope


def excused_in_log(text: str, names) -> set[str]:
    """The routed steps the job left out on purpose because the base is red on them (pr-pipeline.yml's base-red
    skip of tooling-tests-N, scripts/ci/base_red_skip.py): excused by the lander, not left out by the plan."""
    if not re.search(r"base-red skip: tooling-tests: .*red=True", text):
        return set()
    return {n for n in names if re.fullmatch(r"tooling-tests-\d+", n)}


def compare_steps(count: int, ref: str, repo: str, read=gh_json, read_text=gh_text) -> dict:
    """The step table's plan against the steps the head's linux jobs ran, over the last COUNT squash merges of REF."""
    import ci_steps  # noqa: PLC0415

    log = subprocess.run(["git", "log", "--first-parent", f"-{count}", "--format=%H %s", ref], capture_output=True,
                         text=True, check=True, cwd=ROOT).stdout.splitlines()
    heads, agree, missed, extra, rows, no_job, unread_heads, excused_heads = 0, 0, Counter(), Counter(), [], 0, 0, 0
    for line in log:
        commit, _, subject = line.partition(" ")
        number = re.search(r"\(#(\d+)\)$", subject)
        files = changed_files(commit)
        if not number or files is None:
            continue
        try:
            pr = read(f"repos/{repo}/pulls/{number.group(1)}")
            head = pr["head"]["sha"]
            table = table_at(commit)
        except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError, ci_steps.TableError):
            continue
        runs = [r for r in head_runs(repo, head, read) or [] if r.get("path", "").endswith("/pr-router.yml")]
        if not runs:
            unread_heads += 1
            continue
        run = max(runs, key=lambda r: (r.get("created_at") or "", r.get("run_attempt") or 0))
        try:
            jobs = read(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100&filter=latest")["jobs"]
        except (OSError, KeyError, TypeError, ValueError):
            unread_heads += 1
            continue
        linux = [j for j in jobs if str(j.get("name", "")).startswith(STEP_JOB_PREFIX)
                 and j.get("conclusion") not in ("skipped", "cancelled", None)]
        if not linux:
            no_job += 1
            continue
        ran, scope, unread, excused = set(), False, False, set()
        for job in linux:
            try:
                text = read_text(f"repos/{repo}/actions/jobs/{job['id']}/logs")
            except OSError:
                unread = True
                break
            got, job_scope = steps_in_log(text, table.steps)
            ran |= got
            scope |= job_scope
            excused |= excused_in_log(text, table.steps)
        if unread:
            unread_heads += 1
            continue
        files = pr_files(repo, pr, files, read)
        planned = set(ci_steps.route(table, files, pr_scope=scope, tier="pr").get(STEP_JOB, []))
        excused_heads += bool(planned & excused - ran)
        result = agreement(planned - (excused - ran), ran)
        heads += 1
        agree += result["agree"]
        missed.update(result["missed"])
        extra.update(result["extra"])
        if not result["agree"]:
            rows.append({"pr": int(number.group(1)), "scope": scope, **{k: result[k] for k in ("missed", "extra")}})
    return {"heads": heads, "agree": agree, "no_linux_job": no_job, "unread": unread_heads,
            "base_red_excused_heads": excused_heads,
            "missed_heads": sum(1 for r in rows if r["missed"]), "extra_heads": sum(1 for r in rows if r["extra"]),
            "missed": missed.most_common(), "extra": extra.most_common(), "disagreements": rows}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--files", type=Path)
    p.add_argument("--action", default="synchronize")
    p.add_argument("--workflows-dir", type=Path, default=WORKFLOWS)
    p.add_argument("--summary", type=Path)
    p.add_argument("--pr-scope", action="store_true", help="plan the steps as the linux job's --pr-scope runs them")
    r = sub.add_parser("replay")
    r.add_argument("--count", type=int, default=200)
    r.add_argument("--ref", default=f"origin/{BASE}")
    c = sub.add_parser("compare")
    c.add_argument("--count", type=int, default=100)
    c.add_argument("--ref", default=f"origin/{BASE}")
    c.add_argument("--repo", default="manaflow-ai/cmux")
    cs = sub.add_parser("compare-steps")
    cs.add_argument("--count", type=int, default=50)
    cs.add_argument("--ref", default=f"origin/{BASE}")
    cs.add_argument("--repo", default="manaflow-ai/cmux")
    sub.add_parser("outside")
    args = parser.parse_args(argv)
    if args.command == "outside":
        print("\n".join(sorted(own_starts())))
        return 0
    if args.command == "compare":
        print(json.dumps(compare(args.count, args.ref, args.repo), indent=1))
        return 0
    if args.command == "compare-steps":
        print(json.dumps(compare_steps(args.count, args.ref, args.repo), indent=1))
        return 0
    if args.command == "replay":
        print(json.dumps(replay(args.count, args.ref), indent=1))
        return 0
    files = ([p for p in args.files.read_text(encoding="utf-8").splitlines() if p] if args.files
             else changed_files())
    reading = plan(files, args.action, args.workflows_dir)
    reading["steps"] = step_plan(files, args.pr_scope)
    print(json.dumps(reading))
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as out:
            out.write("\n".join(summary_lines(reading)) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
