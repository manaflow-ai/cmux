#!/usr/bin/env python3
"""Does this pull request fix a base red, and nothing else? The qualifier behind base-red-fix-approve.yml.

    base_red_fix_qualifier.py judge --pr N [--pr M ...] [--repo R] [--at ISO] [--json]   one JSON line each
    base_red_fix_qualifier.py scan  [--repo R] [--json]     open candidates: claims "base red", or carries LABEL

Leo, 2026-12-04, after merging cmux#74263, #74286 and #74247 by hand: "i merged those 3 / hoenstly those i think
could/should be auto merged too", then "auto approved and stuff". A pull request qualifies only when every rule
below holds; the workflow then has the cmux-bot App approve that exact head commit, and the
usual land queue merges it on green CI. Anything that fails a rule waits for a person, as before.

  1. base: into feat-cmux-next or main, from this repository (no fork), not a draft, open.
  2. claim: the title or body says it fixes a base red ("base red", "base-red", or a `Base-red-job:` line).
  3. evidence: the base is red, the head is not. "Red on the base" is a failed job in the newest decided
     (success or failure, never cancelled or skipped) push, dispatch or scheduled run on the base branch of each workflow the head
     ran, or whose name the head's reusable-workflow prefix spells ("Swift packages on Linux / Swift targets
     on Linux (ratchet)" on a PR is swift-linux-packages.yml on a push), red both now and in the newest
     decided run at a commit the head contains (a
     branch cut before the break proves nothing). The head has finished every check and none is red. A
     base red the head ran is listed as fixed; one the pull request's CI skips (the Mac package suites run
     on the base only, cmux#74286) is listed "not run on the head", and the merge's own base run proves it.
     Every `Base-red-job:` line the body has must name a base red (the head is not red, by the rule above).
  4. scope: every changed file is a test, a CI or measure script, a ratchet/floor/baseline list, or a
     workflow file whose changed lines touch no permission, secret, trigger, action, runner, environment,
     condition or error swallowing (at most MAX_WORKFLOW_LINES of them). No path names a security, CLA,
     secret, signing or ruleset surface, nor this qualifier and its workflow. No test file is deleted and
     no added line skips or disables a test: Leo, 2026-11-27, "we need to be fixing reds as they come
     instead of just waving them off".
  5. size: at most MAX_FILES files and MAX_LINES changed lines.

The judge reads only the GitHub API (never the pull request's code), so it runs from main with a read token.
Exit: judge 0 when one qualifies, 1 when none does, 2 when one could not be read (nothing was decided for it).
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath
from typing import Callable, Iterable

BASES = ("feat-cmux-next", "main")
LABEL = "base-red-auto-approved"
APP_LOGIN = "cmux-bot[bot]"
MAX_FILES = 12
MAX_LINES = 300
MAX_WORKFLOW_LINES = 10
MAX_COMPARES = 6
BASE_EVENTS = ("push", "workflow_dispatch", "schedule")
WORKFLOW_NAME = re.compile(r"^name:\s*(.+?)\s*$", re.M)
RED = ("failure", "timed_out", "action_required", "startup_failure")
SELF_PATHS = (
    "scripts/ci/base_red_fix_qualifier.py",
    "tests/test_base_red_fix_qualifier.py",
    ".github/workflows/base-red-fix-approve.yml",
)

CLAIM = re.compile(r"\bbase[- ]red\b|^\s*Base-red-(?:job|sig):", re.I | re.M)
NAMED_JOB = re.compile(r"^\s*Base-red-job:\s*(.+?)\s*$", re.I | re.M)

# A path naming any of these surfaces is never auto-approved, whatever else it is.
DENY_PATH = re.compile(
    r"secur|supply.?chain|(?:^|[/_.-])cla(?:[/_.-]|$)|signatures?/|secret|credential|codeowners|ruleset|"
    r"notari[sz]|signing|(?:^|/)\.github/actions/|(?:^|/)\.github/(?!workflows/)",
    re.I,
)
# Workflow files whose job is to release, sign, deploy or guard: never, even for a one-line change.
DENY_WORKFLOW = re.compile(r"release|publish|deploy|sign|notar|cla|guard|secur|approve|autofix|promote", re.I)

TEST_DIRS = {"tests", "test", "Tests", "__tests__", "testdata", "fixtures", "UITests"}
TEST_FILES = (
    "*Tests.swift", "*Test.swift", "test_*.py", "*_test.py", "*_test.go", "*.test.ts", "*.test.tsx",
    "*.test.js", "*.test.mjs", "*.spec.ts", "*.spec.tsx", "*_tests.rs", "*.test.sh", "*.test.py",
)
CI_SCRIPT_DIRS = ("scripts/ci/", "scripts/measure/")
RATCHET_FILE = re.compile(r"floor|ratchet|baseline", re.I)
RATCHET_EXT = (".txt", ".json", ".toml", ".yml", ".yaml", ".csv", ".tsv")

# A changed workflow line that touches any of these is a trust change, not a red fix.
SENSITIVE_WORKFLOW_LINE = re.compile(
    r"permissions|secrets\.|\bvars\.|pull_request_target|workflow_run|\bon:|^\s*-?\s*uses:|runs-on|environment|"
    r"GITHUB_TOKEN|id-token|continue-on-error|\|\|\s*(?:true|:)\b|exit\s+0|^\s*-?\s*if:|curl|wget|token",
    re.I,
)
# An added line that skips or disables a test waves a red off instead of fixing it.
SKIP_ADDED = re.compile(
    r"XCTSkip|\.disabled\(|\.enabled\(if:\s*false|@pytest\.mark\.(?:skip|xfail)|pytest\.skip\(|unittest\.skip|"
    r"#\[ignore\]|\b(?:it|test|describe)\.(?:skip|only)\(|\bx(?:it|describe)\(|t\.Skip\(|@Ignore|@Disabled",
)


@dataclass
class Verdict:
    pr: int
    qualifies: bool = False
    head_sha: str = ""
    base: str = ""
    fixed_jobs: list[str] = field(default_factory=list)
    reasons: list[str] = field(default_factory=list)  # why it does not qualify; empty when it does
    # Rules 1, 2, 4 and 5 hold: the pull request is a base-red fix in kind, whatever its CI says now. An earlier
    # approval of a pull request whose newer head fails these is retracted; one only waiting on CI is not.
    in_scope: bool = False
    labeled: bool = False  # carries LABEL: the App approved an earlier head, so a retraction may be due

    def as_dict(self) -> dict:
        return {"pr": self.pr, "qualifies": self.qualifies, "head_sha": self.head_sha, "base": self.base,
                "fixed_jobs": self.fixed_jobs, "reasons": self.reasons, "in_scope": self.in_scope,
                "labeled": self.labeled}


def leaf(name: str) -> str:
    return name.rsplit(" / ", 1)[-1].strip()


def prefix(name: str) -> str | None:
    return name.split(" / ", 1)[0].strip() if " / " in name else None


def is_test_path(path: str) -> bool:
    p = PurePosixPath(path)
    return bool(TEST_DIRS.intersection(p.parts[:-1])) or any(fnmatch.fnmatch(p.name, g) for g in TEST_FILES)


def is_ratchet_path(path: str) -> bool:
    p = PurePosixPath(path)
    return bool(RATCHET_FILE.search(p.name)) and p.suffix in RATCHET_EXT and not path.startswith(".github/")


def changed_lines(patch: str | None) -> list[str]:
    out = []
    for line in (patch or "").splitlines():
        if line.startswith(("+++", "---")):
            continue
        if line[:1] in "+-":
            out.append(line[1:])
    return out


def added_lines(patch: str | None) -> list[str]:
    return [line[1:] for line in (patch or "").splitlines() if line.startswith("+") and not line.startswith("+++")]


def scope_reasons(files: list[dict]) -> list[str]:
    """Rules 4 and 5 over the pull request's files ({filename, status, additions, deletions, patch})."""
    reasons: list[str] = []
    if len(files) > MAX_FILES:
        reasons.append(f"{len(files)} files changed (at most {MAX_FILES})")
    total = sum(int(f.get("additions") or 0) + int(f.get("deletions") or 0) for f in files)
    if total > MAX_LINES:
        reasons.append(f"{total} lines changed (at most {MAX_LINES})")
    for f in files:
        path = f["filename"]
        prev = f.get("previous_filename") or path
        if path in SELF_PATHS or prev in SELF_PATHS:
            reasons.append(f"{path}: the qualifier and its workflow never approve their own change")
            continue
        if DENY_PATH.search(path) or DENY_PATH.search(prev):
            reasons.append(f"{path}: a security, CLA, secret, signing or ruleset surface")
            continue
        if f.get("patch") is None and int(f.get("additions") or 0) + int(f.get("deletions") or 0) > 0:
            reasons.append(f"{path}: no readable diff (binary or too large)")
            continue
        if path.startswith(".github/workflows/"):
            if DENY_WORKFLOW.search(PurePosixPath(path).name):
                reasons.append(f"{path}: a release, signing, deploy, guard or approval workflow")
                continue
            lines = changed_lines(f.get("patch"))
            hot = [ln.strip() for ln in lines if SENSITIVE_WORKFLOW_LINE.search(ln)]
            if hot:
                reasons.append(f"{path}: changes a trust line ({hot[0][:80]})")
            elif len(lines) > MAX_WORKFLOW_LINES:
                reasons.append(f"{path}: {len(lines)} workflow lines changed (at most {MAX_WORKFLOW_LINES})")
            continue
        if is_test_path(path):
            if f.get("status") == "removed":
                reasons.append(f"{path}: deletes a test file")
                continue
        elif not (path.startswith(CI_SCRIPT_DIRS) or is_ratchet_path(path)):
            reasons.append(f"{path}: not a test, CI script or ratchet list")
            continue
        skip = next((ln.strip() for ln in added_lines(f.get("patch")) if SKIP_ADDED.search(ln)), None)
        if skip:
            reasons.append(f"{path}: adds a test skip ({skip[:80]})")
    return reasons


def evidence(head_checks: list[dict], base_red: dict[str, str], named: Iterable[str]) -> tuple[list[str], list[str]]:
    """Rule 3: base_red maps a red job's leaf name to where it is red; head_checks are the head's check runs."""
    green = {leaf(c["name"]) for c in head_checks if c.get("conclusion") == "success"}
    red_on_head = sorted({leaf(c["name"]) for c in head_checks if c.get("conclusion") in RED})
    pending = sorted({leaf(c["name"]) for c in head_checks if c.get("conclusion") is None})
    reasons = []
    if not base_red:
        reasons.append("the base has no red job at a commit the head contains")
    if red_on_head:
        reasons.append(f"red on the head: {', '.join(red_on_head[:6])}")
    if pending:
        reasons.append(f"{len(pending)} head checks still running ({', '.join(pending[:3])})")
    for n in named:
        if leaf(n) not in base_red and not any(k.startswith("(") for k in base_red):
            reasons.append(f"Base-red-job: {n} is not red on the base")
    # Green on the head when the head ran it; a job the pull request's CI skips (a Mac package suite, run on the
    # base only) is listed as "not run on the head" and the merge's own base run proves it.
    fixed = [n if n in green else f"{n} (not run on the head)" for n in sorted(base_red)
             if n not in red_on_head and not n.startswith("(")]
    return fixed, reasons


def judge(pr: dict, files: list[dict], head_checks: list[dict], base_red: dict[str, str]) -> Verdict:
    v = Verdict(pr=int(pr["number"]), head_sha=pr["head"]["sha"], base=pr["base"]["ref"],
                labeled=any(lb.get("name") == LABEL for lb in pr.get("labels") or []))
    if pr.get("state") != "open":
        v.reasons.append(f"state {pr.get('state')}")
    if v.base not in BASES:
        v.reasons.append(f"base {v.base} is not one of {', '.join(BASES)}")
    if (pr["head"].get("repo") or {}).get("full_name") != pr["base"]["repo"]["full_name"]:
        v.reasons.append("head is a fork")
    if pr.get("draft"):
        v.reasons.append("draft")
    text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
    if not CLAIM.search(text):
        v.reasons.append('title and body never say it fixes a base red ("base red" or Base-red-job:)')
    v.reasons += scope_reasons(files)
    v.in_scope = not v.reasons
    v.fixed_jobs, why = evidence(head_checks, base_red, NAMED_JOB.findall(pr.get("body") or ""))
    v.reasons += why
    v.qualifies = not v.reasons
    return v


# ---- GitHub reads ---------------------------------------------------------------------------------------------

class Unread(RuntimeError):
    pass


_CACHE: dict[str, object] = {}


# A directory the workflow keeps between passes (actions/cache) for answers that never change: a compare between
# two commits and a pull request's files at one head (pr_files). A changing resource (a pull request, a check-run
# page) is read plainly: its ETag is per token, and each job has a new GITHUB_TOKEN, so another job's ETag is
# answered 200, never 304 (probe run 49189523731; every pass that sent them read not_modified=0).
ETAG_DIR_ENV = "QUALIFIER_ETAG_DIR"
# compare/A...B between two full commit shas never changes, so a kept answer is used without asking again (62 of
# run 49157430878's 330 logged reads were compares).
IMMUTABLE = re.compile(r"/compare/[0-9a-f]{40}\.\.\.[0-9a-f]{40}(?:\?|$)")
# What the pass cost the hour (charged) and what it answered from the kept store with no request (kept).
READS: dict[str, int] = {}


def report_reads() -> None:
    print("reads: " + " ".join(f"{k}={READS.get(k, 0)}" for k in ("charged", "kept")), file=sys.stderr)


def gh_api(path: str, pace: float) -> object:
    """One GET, read once per process: a pass judging several pull requests reads each base workflow's runs once."""
    if path in _CACHE:
        return _CACHE[path]
    store = os.environ.get(ETAG_DIR_ENV, "")
    if store:
        _CACHE[path] = conditional_get(path, Path(store))
    else:
        try:
            out = subprocess.run(["gh", "api", path], check=True, capture_output=True, text=True, timeout=60).stdout
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            raise Unread(f"gh api {path}: {getattr(e, 'stderr', '') or e}") from e
        _CACHE[path] = json.loads(out)
    if pace:
        time.sleep(pace)
    return _CACHE[path]


def conditional_get(path: str, store: Path) -> object:
    """GET `path`. An answer that never changes (IMMUTABLE) is kept in `store` and used again with no request."""
    body_file = store / f"{hashlib.sha256(path.encode('utf-8')).hexdigest()}.json"
    immutable = bool(IMMUTABLE.search(path))
    if immutable and body_file.is_file():
        try:
            value = json.loads(body_file.read_text(encoding="utf-8"))
            os.utime(body_file)  # still in use: the workflow's age prune keeps it
            READS["kept"] = READS.get("kept", 0) + 1
            return value
        except (OSError, ValueError):
            pass  # unreadable: ask again below
    try:
        done = subprocess.run(["gh", "api", "-i", path], check=False, capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired as e:
        raise Unread(f"gh api {path}: {e}") from e
    head, _, body = done.stdout.replace("\r\n", "\n").partition("\n\n")
    first = head.split("\n")[0]
    status = first.split(" ")[1] if first.startswith("HTTP/") and " " in first else ""
    if done.returncode != 0 or status != "200":
        raise Unread(f"gh api {path}: {status or 'no status'} {(done.stderr or '').strip()[:200]}")
    READS["charged"] = READS.get("charged", 0) + 1
    value = json.loads(body)
    if immutable:
        try:
            store.mkdir(parents=True, exist_ok=True)
            body_file.write_text(body, encoding="utf-8")
        except OSError:
            pass  # unkept: one read next pass, nothing else
    return value


def head_check_runs(api: Callable[[str], object], repo: str, sha: str) -> list[dict]:
    """The head's latest check runs, read only until a page shows one running or red check: such a head cannot
    qualify, and judge_pr needs no more of it. Reading every page cost run 49607048049 73 of its 157 calls.

    A head read finished green is kept in QUALIFIER_ETAG_DIR under its sha, with the count of all its check runs
    (filter=all). A finished run never changes; a rerun or a new check adds a run and raises that count. So the
    next pass asks only the count (one one-item read) and uses the kept runs while it is unchanged. An ETag
    cannot do this: each job's token gets its own ETag, so a kept one is answered 200, never 304."""
    store = os.environ.get(ETAG_DIR_ENV, "")
    kept = Path(store) / f"checks-{hashlib.sha256(f'{repo}@{sha}'.encode('utf-8')).hexdigest()}.json" \
        if store and FULL_SHA.fullmatch(sha) else None
    count_path = f"repos/{repo}/commits/{sha}/check-runs?per_page=1&filter=all"
    # The count is read before the pages: a rerun that starts after it raises the count the next pass compares,
    # so it is never hidden behind kept runs.
    total = api(count_path).get("total_count") if kept is not None else None
    if kept is not None and kept.is_file():
        try:
            value = json.loads(kept.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            value = None
        if isinstance(value, dict) and isinstance(total, int) and value.get("all") == total:
            os.utime(kept)  # still in use: the workflow's age prune keeps it
            READS["kept"] = READS.get("kept", 0) + 1
            return value["runs"]
    runs: list[dict] = []
    done = False
    for page in range(1, 11):
        got = api(f"repos/{repo}/commits/{sha}/check-runs?per_page=100&page={page}&filter=latest")["check_runs"]
        runs += [{"name": r["name"], "conclusion": r.get("conclusion"), "suite": (r.get("check_suite") or {}).get("id")}
                 for r in got]
        if any(r.get("conclusion") is None or r.get("conclusion") in RED for r in got):
            return runs
        if len(got) < 100:
            done = True
            break
    if kept is not None and done:
        if isinstance(total, int):
            try:
                kept.parent.mkdir(parents=True, exist_ok=True)
                kept.write_text(json.dumps({"all": total, "runs": runs}), encoding="utf-8")
            except OSError:
                pass  # unkept: one full read next pass, nothing else
    return runs


def workflow_names(directory: str) -> dict[str, str]:
    """Display name -> workflow path, from a checkout of the base branch's .github/workflows (data, never run)."""
    out: dict[str, str] = {}
    for path in sorted(Path(directory).glob("*.y*ml")):
        m = WORKFLOW_NAME.search(path.read_text(encoding="utf-8", errors="replace"))
        if m:
            out.setdefault(m.group(1).strip().strip("'\""), f".github/workflows/{path.name}")
    return out


def base_reds(api: Callable[[str], object], repo: str, base: str, sha: str, checks: list[dict],
              at: str | None, workflows_dir: str | None = None) -> dict[str, str]:
    """Leaf job name -> base run URL, for each workflow the head ran (or names as a reusable prefix) whose newest
    decided push run on the base failed."""
    head_runs = api(f"repos/{repo}/actions/runs?head_sha={sha}&per_page=100")["workflow_runs"]
    wanted = {r["workflow_id"] for r in head_runs}
    have = {str(r.get("path", "")).split("@")[0] for r in head_runs}
    # A caller job the head skipped still names the base workflow behind it ("Swift packages on Linux"), so a red
    # the pull request's CI did not run is still found and listed.
    created = f"&created=%3C%3D{at}" if at else ""
    prefixes = {p for p in (prefix(c["name"]) or c["name"] for c in checks) if p}
    # The workflows API names a workflow that is not on the default branch by its path, and a run's name is its
    # run-name ("cmux-next fast gates pr=72575"), so the display names come from the base's own workflow files.
    names = workflow_names(workflows_dir) if workflows_dir else {}
    missing = {names[p] for p in prefixes if p in names} - have
    # The workflows API finds a workflow by file name only on the default branch, so the id comes off a base run.
    for page in range(1, 4) if missing else ():
        got = api(f"repos/{repo}/actions/runs?branch={base}&per_page=100&page={page}{created}")["workflow_runs"]
        for r in got:
            if str(r.get("path", "")).split("@")[0] in missing:
                wanted.add(r["workflow_id"])
                missing.discard(str(r.get("path", "")).split("@")[0])
        if not missing or len(got) < 100:
            break
    reds: dict[str, str] = {}
    for wid in sorted(wanted):
        runs = api(f"repos/{repo}/actions/workflows/{wid}/runs?branch={base}&status=completed"
                   f"&per_page=30{created}")["workflow_runs"]
        # The base tier is a push run for some workflows and a dispatch for others (cmux-next fast gates is
        # dispatched by the base tier kick, cmux#74247's red).
        decided = [r for r in runs if r.get("conclusion") in ("success", "failure") and r.get("event") in BASE_EVENTS
                   and r.get("head_branch") == base]
        if not decided or decided[0]["conclusion"] != "failure":
            continue  # green now (or nothing decided): no base red here
        # The newest decided base run the head contains must be red on the same job too: a branch cut before the
        # break is green on that job without fixing anything. Most base pushes are cancelled by the next one, so
        # this is often an older run than the newest (cmux#74263 was cut at a cancelled run; the red run before
        # it is in its history).
        contained = None
        for r in decided[:MAX_COMPARES]:
            status = api(f"repos/{repo}/compare/{r['head_sha']}...{sha}?per_page=1").get("status")
            if status in ("ahead", "identical"):
                contained = r
                break
        if not contained or contained["conclusion"] != "failure":
            continue
        now = failed_jobs(api, repo, decided[0]["id"])
        then = failed_jobs(api, repo, contained["id"]) if contained is not decided[0] else now
        for name in sorted(now & then):
            reds.setdefault(name, decided[0]["html_url"])
    return reds


def failed_jobs(api: Callable[[str], object], repo: str, run_id: int) -> set[str]:
    jobs = api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]
    return {leaf(j["name"]) for j in jobs if j.get("conclusion") in RED}


FULL_SHA = re.compile(r"[0-9a-f]{40}")


def pr_files(api: Callable[[str], object], repo: str, number: int, head: str, base: str) -> list[dict]:
    """The pull request's changed files, read once per head commit. The files of one head on one base commit never
    change, yet each pass re-read every candidate's list (52 of run 49176584180's 294 charged reads), and an ETag
    kept from an earlier job never came back 304 there (not_modified=0: each job asks with a new token). The list
    is kept in QUALIFIER_ETAG_DIR under the head and base shas, so a moved head or base reads it again."""
    store = os.environ.get(ETAG_DIR_ENV, "")
    kept = None
    if store and FULL_SHA.fullmatch(head) and FULL_SHA.fullmatch(base):
        key = hashlib.sha256(f"{repo}#{number}@{base}...{head}".encode("utf-8")).hexdigest()
        kept = Path(store) / f"files-{key}.json"
        if kept.is_file():
            try:
                value = json.loads(kept.read_text(encoding="utf-8"))
                os.utime(kept)  # still in use: the workflow's age prune keeps it
                READS["kept"] = READS.get("kept", 0) + 1
                return value
            except (OSError, ValueError):
                pass  # unreadable: read it again below
    files: list[dict] = []
    for page in range(1, 4):
        got = api(f"repos/{repo}/pulls/{number}/files?per_page=100&page={page}")
        files += got
        if len(got) < 100:
            break
    if kept is not None:
        try:
            kept.parent.mkdir(parents=True, exist_ok=True)
            kept.write_text(json.dumps(files), encoding="utf-8")
        except OSError:
            pass  # unkept: one full read next pass, nothing else
    return files


PR_FIELDS = ("number state title body isDraft headRefOid baseRefOid baseRefName headRepository { nameWithOwner } "
             "baseRepository { nameWithOwner } labels(first: 50) { nodes { name } }")


def prefetch_prs(repo: str, numbers: list[int]) -> int:
    """Read every candidate in one GraphQL query and keep each as its REST GET /pulls/{n} answer would read, so
    judge_pr asks the REST hour for none of them. Each pass read each with its own GET (51 of run 49184016274's
    238 charged reads on the shared GITHUB_TOKEN hour, four passes an hour); GraphQL is its own budget. An
    unanswered query keeps nothing, and judge_pr reads each over REST as before. Returns how many it kept."""
    owner, _, name = repo.partition("/")
    numbers = sorted({int(n) for n in numbers})
    if not numbers or not owner or not name:
        return 0
    aliases = " ".join(f"p{n}: pullRequest(number: {n}) {{ {PR_FIELDS} }}" for n in numbers)
    query = f"query($owner: String!, $name: String!) {{ repository(owner: $owner, name: $name) {{ {aliases} }} }}"
    try:
        done = subprocess.run(["gh", "api", "graphql", "-f", f"query={query}", "-f", f"owner={owner}",
                               "-f", f"name={name}"], check=False, capture_output=True, text=True, timeout=60)
        nodes = (json.loads(done.stdout or "{}").get("data") or {}).get("repository") or {}
    except (subprocess.TimeoutExpired, ValueError, AttributeError):
        return 0
    if done.returncode != 0 or not isinstance(nodes, dict):
        return 0
    kept = 0
    for n in numbers:
        p = nodes.get(f"p{n}")
        if not isinstance(p, dict) or not p.get("headRefOid"):
            continue  # unanswered: read over REST
        head_repo = (p.get("headRepository") or {}).get("nameWithOwner")
        _CACHE[f"repos/{repo}/pulls/{n}"] = {
            "number": int(p.get("number") or n), "state": "open" if p.get("state") == "OPEN" else "closed",
            "title": p.get("title") or "", "body": p.get("body") or "", "draft": bool(p.get("isDraft")),
            "labels": [{"name": lb.get("name")} for lb in ((p.get("labels") or {}).get("nodes") or []) if lb],
            "head": {"sha": p["headRefOid"], "repo": {"full_name": head_repo} if head_repo else None},
            "base": {"ref": p.get("baseRefName") or "", "sha": p.get("baseRefOid") or "",
                     "repo": {"full_name": (p.get("baseRepository") or {}).get("nameWithOwner") or repo}},
        }
        kept += 1
    return kept


def judge_pr(repo: str, number: int, at: str | None, pace: float, workflows: dict[str, str] | None = None) -> Verdict:
    api = lambda p: gh_api(p, pace)  # noqa: E731
    pr = api(f"repos/{repo}/pulls/{number}")
    files = pr_files(api, repo, number, pr["head"]["sha"], str((pr.get("base") or {}).get("sha") or ""))
    if at:  # a replay of a merged pull request: judge it as it stood when it was open
        pr = {**pr, "state": "open"}
    # Rules 1, 2, 4 and 5 need no CI reads: a pull request that fails them is answered without the evidence reads.
    early = judge(pr, files, [], {"(evidence not read)": ""})
    if not early.in_scope:
        return early
    checks = head_check_runs(api, repo, pr["head"]["sha"])
    if any(c.get("conclusion") is None or c.get("conclusion") in RED for c in checks):
        # Running or red on the head: it cannot qualify yet, so the base's runs are not read (most of a pass's
        # API calls). The placeholder keeps "no base red" out of the reasons.
        return judge(pr, files, checks, {"(base not read: the head is not finished green)": ""})
    wdir = (workflows or {}).get(pr["base"]["ref"])
    return judge(pr, files, checks, base_reds(api, repo, pr["base"]["ref"], pr["head"]["sha"], checks, at, wdir))


def scan(repo: str, pace: float) -> list[int]:
    found: set[int] = set()
    for q in (f'repo:{repo} is:pr is:open -is:draft "base red"', f"repo:{repo} is:pr is:open label:{LABEL}"):
        got = gh_api(f"search/issues?per_page=50&q={q.replace(' ', '+').replace('\"', '%22')}", pace)
        found |= {int(i["number"]) for i in got["items"]}
    return sorted(found)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    j = sub.add_parser("judge")
    j.add_argument("--pr", type=int, action="append", required=True, help="repeat to judge several in one pass")
    j.add_argument("--at", help="judge the base as of this time (a replay of a merged pull request)")
    j.add_argument("--workflows", action="append", default=[], metavar="BASE=DIR",
                   help="a checkout of BASE's .github/workflows, to map caller job names to base workflows")
    s = sub.add_parser("scan")
    for p in (j, s):
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
        p.add_argument("--json", action="store_true")
        p.add_argument("--pace", type=float, default=float(os.environ.get("QUALIFIER_PACE_S", "0")))
    a = ap.parse_args(argv)
    try:
        if a.cmd == "scan":
            prs = scan(a.repo, a.pace)
            print(json.dumps(prs) if a.json else " ".join(map(str, prs)))
            return 0
    except Unread as e:
        print(f"unread: {e}", file=sys.stderr)
        return 2
    qualified = unread = False
    prefetch_prs(a.repo, a.pr)
    for n in a.pr:
        try:
            v = judge_pr(a.repo, n, a.at, a.pace, dict(w.split("=", 1) for w in a.workflows))
        except Unread as e:  # this one is judged again next pass; the others still are now
            print(f"unread #{n}: {e}", file=sys.stderr)
            unread = True
            continue
        qualified |= v.qualifies
        if a.json:
            print(json.dumps(v.as_dict()), flush=True)
        else:
            print(f"#{v.pr} {'QUALIFIES' if v.qualifies else 'no'}: fixed {', '.join(v.fixed_jobs) or '-'}")
            for r in v.reasons:
                print(f"  - {r}")
    if os.environ.get(ETAG_DIR_ENV):
        report_reads()
    return 0 if qualified else 2 if unread else 1


if __name__ == "__main__":
    sys.exit(main())
