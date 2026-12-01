#!/usr/bin/env python3
"""The shape of a pull request's CI on its head: how many check contexts, how many ran, and when it could land.

Leo, 2026-11-30: "we need to be able to speed those up obviously..." Each feat-cmux-next head carried 67 to 766 check
contexts that evening; this counts them and finds the few that decide when the head can land.

    pr_ci_shape.py PR [PR ...] [--repo OWNER/NAME] [--json] [--slowest N]

Per head: contexts (check runs plus commit statuses), skipped (a routed-off job still posts one), repeats (the same
workflow and job again on the same head: a label or edit event that started the workflow again), advisory (a name
or workflow that says "advisory", the `warn` and `risk evidence` jobs), ran, base merge (the head has two parents
and one is the base branch's), and the minutes from the head's first check suite to:

  landable  every non-advisory check that ran (started before the merge, when merged) has a green run: the latest
            first green among them (a later rerun of a green check on the same head does not move it);
  merged    the merge.

and the slowest checks on that path with their queue and run minutes. Reads GitHub's GraphQL API only, batched: one
query for the pull requests, then one page of 50 check suites (100 runs each) per head per query. No REST call.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from datetime import datetime

PR_QUERY = """fragment P on PullRequest { number title state mergedAt baseRefName headRefOid
  commits(last: 1) { nodes { commit { parents(first: 2) { totalCount } } } } }
query { repository(owner: "%s", name: "%s") { %s } }"""
SUITES_QUERY = """query($o: String!, $r: String!, $oid: GitObjectID!, $after: String) {
  repository(owner: $o, name: $r) { object(oid: $oid) { ... on Commit {
    status { contexts { context state createdAt } }
    checkSuites(first: 50, after: $after) { pageInfo { hasNextPage endCursor } nodes { createdAt
      workflowRun { event workflow { name } }
      checkRuns(first: 100) { nodes { name status conclusion startedAt completedAt } } } } } } } }"""
ADVISORY_JOBS = {"warn", "risk evidence"}
# Jobs a merge starts on the head (the `closed` event): never part of landing it.
AFTER_MERGE = {"cmux-next merged before compile", "cmux-next merge closes issues"}


def gh_graphql(query: str, **variables) -> dict:
    args = ["gh", "api", "graphql", "-f", f"query={query}"]
    for name, value in variables.items():
        if value is not None:
            args += ["-f", f"{name}={value}"]
    return json.loads(subprocess.run(args, check=True, capture_output=True, text=True).stdout)["data"]


def when(text: str | None) -> datetime | None:
    return datetime.fromisoformat(text.replace("Z", "+00:00")) if text else None


def minutes(a: datetime | None, b: datetime | None) -> float | None:
    return round((b - a).total_seconds() / 60, 1) if a and b else None


def advisory(workflow: str, name: str) -> bool:
    return "advisory" in workflow.lower() or "advisory" in name.lower() or name in ADVISORY_JOBS


def shape(pr: dict, suites: list[dict], statuses: list[dict], slowest: int = 5) -> dict:
    """The counts and the landing path of one head (pure: the tests feed it fixtures)."""
    merged = when(pr.get("mergedAt"))
    first = min((when(s["createdAt"]) for s in suites), default=None)
    seen: dict[tuple[str, str], int] = {}
    runs = skipped = advisories = 0
    path = []
    for suite in suites:
        workflow = ((suite.get("workflowRun") or {}).get("workflow") or {}).get("name") or "(app)"
        for run in suite["checkRuns"]["nodes"]:
            runs += 1
            seen[(workflow, run["name"])] = seen.get((workflow, run["name"]), 0) + 1
            if run.get("conclusion") == "SKIPPED":
                skipped += 1
                continue
            if advisory(workflow, run["name"]):
                advisories += 1
                continue
            started, done = when(run.get("startedAt")), when(run.get("completedAt"))
            if workflow in AFTER_MERGE or not started or (merged and started > merged):
                continue
            path.append({"check": f"{workflow} / {run['name']}" if workflow != run["name"] else workflow,
                         "conclusion": run.get("conclusion") or run.get("status"),
                         "queued": minutes(when(suite["createdAt"]), started), "ran": minutes(started, done),
                         "done": minutes(first, done)})
    # Landable: every check that ran has a green run. Its first green counts, so a label or edit event that runs a
    # check again on the same head later does not move it; a check with no green run is red (or still running).
    first_green: dict[str, float | None] = {}
    for p in path:
        good = p["conclusion"] in ("SUCCESS", "NEUTRAL") and p["done"] is not None
        have = first_green.get(p["check"])
        if good:
            first_green[p["check"]] = p["done"] if have is None else min(have, p["done"])
        else:
            first_green.setdefault(p["check"], None)
    red = sorted(check for check, done in first_green.items() if done is None)
    for p in path:  # the slowest list shows each check's first green (or its red), as landable reads it
        p["first_green"] = first_green.get(p["check"])
    path = sorted({p["check"]: p for p in sorted(path, key=lambda p: p["done"] or 0, reverse=True)}.values(),
                  key=lambda p: -1 if p["first_green"] is None else p["first_green"], reverse=True)
    parents = (((pr.get("commits") or {}).get("nodes") or [{}])[0].get("commit") or {}).get("parents") or {}
    return {
        "pr": pr["number"], "head": pr["headRefOid"][:12], "state": pr.get("state"),
        "contexts": runs + len(statuses), "skipped": skipped, "repeats": sum(n - 1 for n in seen.values()),
        "advisory": advisories, "ran": len(path), "base_merge": parents.get("totalCount") == 2,
        "landable": None if red else max(first_green.values(), default=0.0), "red": red,
        "merged": minutes(first, merged),
        "slowest": path[:slowest],
    }


def fetch(repo: str, numbers: list[int]) -> list[tuple[dict, list[dict], list[dict]]]:
    owner, name = repo.split("/", 1)
    aliases = " ".join(f"p{n}: pullRequest(number: {n}) {{ ...P }}" for n in numbers)
    prs = gh_graphql(PR_QUERY % (owner, name, aliases))["repository"]
    out = []
    for number in numbers:
        pr = prs[f"p{number}"]
        suites, after, statuses = [], None, []
        while True:
            commit = gh_graphql(SUITES_QUERY, o=owner, r=name, oid=pr["headRefOid"], after=after)["repository"]["object"]
            statuses = ((commit.get("status") or {}).get("contexts")) or []
            page = commit["checkSuites"]
            suites += page["nodes"]
            if not page["pageInfo"]["hasNextPage"]:
                break
            after = page["pageInfo"]["endCursor"]
        out.append((pr, suites, statuses))
    return out


def table(rows: list[dict]) -> str:
    head = "| PR | contexts | skipped | repeats | advisory | ran | base merge | push to landable | push to merged |"
    lines = [head, "|" + "---|" * 9]
    for r in rows:
        land = f"red/pending ({len(r['red'])})" if r["landable"] is None else f"{r['landable']:.0f} min"
        merged = "open" if r["merged"] is None else f"{r['merged']:.0f} min"
        lines.append(f"| #{r['pr']} | {r['contexts']} | {r['skipped']} | {r['repeats']} | {r['advisory']} | {r['ran']} | "
                     f"{'yes' if r['base_merge'] else 'no'} | {land} | {merged} |")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("prs", nargs="+", type=int)
    parser.add_argument("--repo", default="manaflow-ai/cmux")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--slowest", type=int, default=3)
    args = parser.parse_args(argv)
    rows = [shape(pr, suites, statuses, args.slowest) for pr, suites, statuses in fetch(args.repo, args.prs)]
    if args.json:
        print(json.dumps(rows, indent=1))
        return 0
    print(table(rows))
    for r in rows:
        for p in r["slowest"]:
            print(f"#{r['pr']}  green +{p['first_green']} min  queued {p['queued']}  ran {p['ran']}  {p['conclusion']}  {p['check']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
