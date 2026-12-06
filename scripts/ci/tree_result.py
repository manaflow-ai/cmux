#!/usr/bin/env python3
"""A green result reused for the same input tree: the content-addressed half of affected-only CI.

    tree_result.py mark --dir D --job ID --key K    # write this run's green record (the job's last step)
    tree_result.py said --dir D --job ID --key K    # check a restored record and say whose it is; exit 1 if not ours
    tree_result.py seen --prefix P --ref R [--ref R2] JOB=KEY ...  # are all these records in the cache under R?

scripts/ci/affected_jobs.py gives each routed job a key (`<job>_tree` output): a hash of the object id of every
input of the job at the tested commit, its workflow file and the router's own files (result_key). Two commits with
the same key build and test the same files, so the job's verdict on one is its verdict on the other.

.github/actions/tree-result stores one record per (job, key) in the GitHub cache, only after every tested step of
the job passed, and looks it up as the job's first step. A hit skips the tested steps and the job still reports
green, with the run that earned it named in its summary. Nothing is skipped without a verdict: the verdict is the
earlier run's, for the same input tree.

- A record is saved only by a run whose tested steps all passed (the save step runs on success()).
- The key covers the job's inputs only. What is not an input (the runner image, a service the test reads at run
  time) is the same as for affected_jobs.py routing. A push to a base branch reuses only where the caller opts in
  (`reuse-on-push`, backend.yml's api-workerd shards and `test`, whose keys are checked closed by
  scripts/ci/reuse_inputs_closed.py); every other job on a push still runs.
- GitHub scopes the cache: a pull request reads the records its base branch saved and its own, never another pull
  request's; a push to a branch reads only that branch's records and the default branch's, which only runs of the
  repository's own branches write. A pull request cannot write a record a push reads.
- And `said` refuses, on a run that is not a pull request, any record a pull request wrote, so a change of the
  cache store (one without GitHub's ref scoping) cannot let a pull request's green stand in for a push.

Test: tests/test_ci_tree_result.py.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

RECORD = "record.json"


def mark(directory: Path, job: str, key: str, env: dict[str, str]) -> dict:
    record = {
        "job": job, "key": key, "conclusion": "success",
        "commit": env.get("GITHUB_SHA", ""), "event": env.get("GITHUB_EVENT_NAME", ""),
        "ref": env.get("GITHUB_REF", ""),
        "run": f"{env.get('GITHUB_SERVER_URL', 'https://github.com')}/{env.get('GITHUB_REPOSITORY', '')}"
               f"/actions/runs/{env.get('GITHUB_RUN_ID', '')}/attempts/{env.get('GITHUB_RUN_ATTEMPT', '1')}",
        "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    directory.mkdir(parents=True, exist_ok=True)
    (directory / RECORD).write_text(json.dumps(record, sort_keys=True) + "\n", encoding="utf-8")
    return record


def said(directory: Path, job: str, key: str, event: str = "") -> tuple[bool, str]:
    """(whether the restored record is a green result of JOB for KEY, the line that says so). EVENT is this run's
    event: a run that is not a pull request takes no record a pull request wrote."""
    try:
        record = json.loads((directory / RECORD).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False, "no readable record: the job runs"
    if not isinstance(record, dict) or record.get("job") != job or record.get("key") != key \
            or record.get("conclusion") != "success":
        return False, f"the record is not a green result of {job} for this input tree: the job runs"
    if event and not event.startswith("pull_request") and str(record.get("event", "")).startswith("pull_request"):
        return False, f"the record was written by a pull request run and this is a {event} run: the job runs"
    return True, (f"Same input tree as {record.get('commit', '')[:12] or 'an earlier commit'} "
                  f"({record.get('event') or 'a run'} on {record.get('ref') or '?'}, {record.get('at', '')}), "
                  f"green in {record.get('run', '')}: {job} reuses that result for input tree {key[:16]}.")


def cache_entries(repo: str, token: str, prefix: str, ref: str, api: str = "https://api.github.com") -> list[dict]:
    """The newest 100 GitHub cache entries of REPO saved under REF whose key starts with PREFIX."""
    query = urllib.parse.urlencode({"key": prefix, "ref": ref, "per_page": 100, "sort": "created_at",
                                    "direction": "desc"})
    request = urllib.request.Request(f"{api}/repos/{repo}/actions/caches?{query}", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28"})
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response).get("actions_caches", [])


def seen(wanted: dict[str, str], entries_by_ref: dict[str, list[dict]]) -> dict[str, dict | None]:
    """For each JOB=KEY, the cache entry `tree-result-JOB-KEY` saved under one of the refs read, or None. The refs
    are the caller's: exactly the ones GitHub would let this run restore from, so a hit here is a hit there."""
    out: dict[str, dict | None] = {}
    for job, key in wanted.items():
        name = f"tree-result-{job}-{key}"
        out[job] = next((dict(e, ref=ref) for ref, entries in entries_by_ref.items() for e in entries
                         if e.get("key") == name), None)
    return out


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if argv[:1] == ["seen"]:
        return main_seen(argv[1:])
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("mark", "said"))
    parser.add_argument("--dir", type=Path, required=True)
    parser.add_argument("--job", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args(argv)
    if args.command == "mark":
        mark(args.dir, args.job, args.key, dict(os.environ))
        return 0
    ok, line = said(args.dir, args.job, args.key, os.environ.get("GITHUB_EVENT_NAME", ""))
    print(line)
    if ok:  # on the run's page, not only in the log: which run this job's green is
        print(f"::notice title={args.job} reused from an earlier run::{line}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### Result reused for the same input tree\n\n{line}\n")
    return 0 if ok else 1


def main_seen(argv: list[str]) -> int:
    """Exit 0 and print `all=true` when every JOB=KEY has a green record under one of the --ref refs; any miss, an
    empty key or an API error prints `all=false` (the jobs start and decide one by one)."""
    parser = argparse.ArgumentParser(prog="tree_result.py seen")
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--ref", action="append", required=True)
    parser.add_argument("pairs", nargs="+")
    args = parser.parse_args(argv)
    wanted = dict(p.split("=", 1) for p in args.pairs)
    if not all(wanted.values()):
        print("all=false")
        print("tree_result seen: a job has no key: every job starts", file=sys.stderr)
        return 1
    try:
        entries = {ref: cache_entries(os.environ["GITHUB_REPOSITORY"], os.environ["GH_TOKEN"], args.prefix, ref)
                   for ref in dict.fromkeys(args.ref)}
    except Exception as error:  # noqa: BLE001 - any failure to read means: decide per job
        print("all=false")
        print(f"tree_result seen: could not read the cache list ({error}): every job starts", file=sys.stderr)
        return 1
    found = seen(wanted, entries)
    lines = [f"{job}: input tree {wanted[job][:16]} " + (
        f"green, recorded on {e['ref']} at {e.get('created_at', '?')}" if e else "has no green record: it runs")
        for job, e in found.items()]
    print("\n".join(lines), file=sys.stderr)
    every = all(found.values())
    print(f"all={'true' if every else 'false'}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and every:
        with open(summary, "a", encoding="utf-8") as out:
            out.write("### Every job's input tree already passed: none starts\n\n" + "\n".join(f"- {l}" for l in lines) + "\n")
    return 0 if every else 1


if __name__ == "__main__":
    sys.exit(main())
