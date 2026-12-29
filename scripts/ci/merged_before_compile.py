#!/usr/bin/env python3
"""Act on a pull request that merged into feat-cmux-next before its compile gates were green.

feat-cmux-next has no required status checks on purpose: merges are not blocked on checks (the required-checks
ruleset 26534979 is disabled). So the merge button does not wait for cmux-next-fast-gates.yml's compile jobs.
cmux#69330 merged at 05:50:14Z on 2026-11-30, 40 s after its `compile (changed cmux-tui crates)` started on the
head merged with the base (run 46362082838, job 141659536478). That compile failed at 06:10:01Z: cmux#69224
(04:21Z) had removed methods #69330 newly called. The base did not compile for about 3.5 h with no owner, until
cmux#69482.

The Swift test-target compile is a commit status, not a check run: the fast gate's `compile (Swift test targets,
build fleet)` hands off to the build fleet and goes green at once, and the controller posts the verdict later as
`cmux-next/test-compile` (COMPILE_STATUSES). cmux#71827 merged at 10:49:30Z on 2026-12-01; that status was queued at
10:49:31Z and failed at 11:49:10Z, and #72148 (15:08:41Z, failed 15:32:56Z) the same: CmuxNext's test targets did not
compile and no CmuxNext suite ran on any head until the fix forward. Such a status reads as a run here
(`status_runs`), so a red one pages like a red check run, and the wait outlasts its queue (MERGED_COMPILE_WAIT_S).

This runs on each merge (.github/workflows/cmux-next-merged-before-compile.yml):

1. Read the head's `compile (...)` check runs. Any that was red, or still queued or running, at the merge is late.
   None late: done (one API read).
2. Wait for the late compiles to finish (MERGED_COMPILE_WAIT_S). All green: done, nothing posted.
3. Page the merging pull request's lane: one comment naming the lane (the pr-owner claim marker's session, else
   the head branch `lane/<name>`), the author, the merger and the failed job, with a machine-readable
   `merged-before-compile-page` marker for lane tooling. The run goes red.
4. Wait ACK_WAIT_S (15 min) for an ack: a comment on the pull request after the page whose first word is `ack`
   (or `/ack`), by anyone but the bot, or an open pull request into feat-cmux-next that names `#N` (a fix forward
   or a revert someone opened).
5. No ack: open a revert pull request of the merge commit (`git revert`, pushed as
   `revert/merged-before-compile-N`), so the breaker reverts or fixes forward. A revert that does not apply
   cleanly is said on the pull request instead.

A read of GitHub that fails is retried with backoff for about 2 min (scripts/ci/gate_read.py). One that still fails
is an unknown verdict ("unknown"): a warning that names the read error, no page, no revert, and the run stays
green. A compile status with no verdict (`[no-verdict]`: superseded, results service down, no result in time) is
unknown too, never red: cmux#77360's head compile was stopped as superseded after its merge, posted `failure
[no-verdict]`, and this paged its lane and pushed a revert of a merge that compiled.

Decisions are pure functions over JSON (`late_compiles`, `ended_red`, `lane_of`, `acked`, `page_body`);
`act` runs the steps through a client (`GitHub`, or a fake in tests/test_merged_before_compile.py) with an
injectable clock.

A compile green on a stale base is late too. cmux#74898 merged at 21:12:43Z on 2026-12-05 with every compile green
(`cmux-next/compile` 21:11:15Z, `compile (changed Swift and Rust)` 21:12:17Z), but those compiles had started at
20:32Z, before cmux#75012 merged at 21:07:32Z. Both added `SessionExposureError` to CmuxNextMobile, so the merged
result did not compile. It was merged in the GitHub UI, so land-judge's stale-green rule never ran, and this file
read "green at the merge" and ended in one read. `nightly-golden/compile` went red at 21:29:24Z and opened one
issue per tip (14 by 23:16Z), and no page reached either pull request; the fix forward (#75227) merged at 23:14:56Z,
122 min after the break. Leo, 2026-12-06: "how did we not catch this compile break". Now (`stale_base`): when a
merge landed on feat-cmux-next after the head's green compile started and it changed a compiled Swift module or
Rust crate this pull request changes too, the merge is late: one warning names those pull requests at once, then
the merged result's own `nightly-golden/compile` verdict (the merge commit or the first commit after it that has
one) decides. Green: done. Red on a file of a shared module: the page and the 15 min ack/revert above.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate_read  # noqa: E402
import gh_pages  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

# cmux-next-fast-gates.yml's compile jobs (check-run names carry no workflow prefix).
COMPILE = re.compile(r"^compile \(")
# Compile verdicts the build fleet posts as commit statuses (scripts/ci/fleet_compile_result.py's handoff).
# `cmux-next/compile` is the Swift Release (-Onone) verdict of the head: cmux#74123 merged at 03:22:20Z with it pending
# (the PR checks' only other word was the one warning below), it went red at 03:22:50Z, and the NIGHTLY Release compile
# broke on `runAnimationGroup`; nothing followed the verdict, so no page and no revert came until #74154 landed by hand.
COMPILE_STATUSES = frozenset({"cmux-next/test-compile", "cmux-next/compile"})
STATUS_RED = {"failure", "error"}
# A compile status that ended with no verdict: the fleet's compile-status steps put this first in the description
# (base_red_excuse.py COMPILE_STATUS_NO_VERDICT_MARKER). Its failure/error state is not a compile result.
NO_VERDICT_MARKER = "[no-verdict]"
NO_VERDICT = "no_verdict"
# The compile gate's own commit status (cmux-next-fast-gates.yml, required_checks_compile_gate.go). In the cheap tier
# it stays pending ("No compile passed at this head yet") until ready-to-land or full-ci is added: cmux#73303 merged
# with it pending and every compile check run skipped, so nothing above read it, and its merge did not compile.
PENDING_WARN_STATUSES = frozenset({"compile (changed Swift and Rust)"})
# The merged result's compile verdict: nightly-golden-compile.yml compiles every feat-cmux-next push (a burst
# compiles its newest commit), posting this status with the first error line as its description.
GOLDEN_STATUS = "nightly-golden/compile"
# A stale-base page follows the golden verdict of at most this many commits from the merge on.
GOLDEN_SCAN = 15
STALE_MARKER = "<!-- cmux-next-merged-on-stale-compile -->"
# Files a compile reads: a change to one of these in the same module or crate can break the other's compile.
COMPILED = re.compile(r"(\.(swift|rs|m|mm|c|cc|cpp|h|hpp|modulemap|metal)|/Package\.swift|/Cargo\.toml)$")
_DIAG_PATH = re.compile(r"^(?P<path>[^\s:]+\.(?:swift|rs|m|mm|c|cc|cpp|h|hpp)):\d+")
RED = {"failure", "timed_out", "cancelled", "action_required", "startup_failure"}
MARKER = "<!-- cmux-next-merged-before-compile -->"
WARN_MARKER = "<!-- cmux-next-merged-with-compile-pending -->"
PAGE_MARKER = "merged-before-compile-page"
# pr-owner's claim comment (leo-workspace tools/pr_owner.py MARKER_RE).
OWNER_MARKER = re.compile(r"<!--\s*pr-owner\s+(\{[^<]*?\})\s*-->", re.S)
ACK = re.compile(r"^\s*/?ack\b", re.I)
ACK_WAIT_S = 15 * 60
REVERT_BRANCH = "revert/merged-before-compile-{n}"


def newest_by_name(runs: Iterable[Mapping[str, Any]]) -> dict[str, Mapping[str, Any]]:
    """The newest run of each compile check (a rerun replaces the attempt before it)."""
    out: dict[str, Mapping[str, Any]] = {}
    for run in runs:
        name = str(run.get("name") or "")
        if not COMPILE.match(name) and name not in COMPILE_STATUSES:
            continue
        key = (str(run.get("started_at") or ""), int(run.get("id") or 0))
        old = out.get(name)
        if old is None or key > (str(old.get("started_at") or ""), int(old.get("id") or 0)):
            out[name] = run
    return out


def status_runs(statuses: Iterable[Mapping[str, Any]]) -> list[dict[str, Any]]:
    """COMPILE_STATUSES commit statuses as check-run-shaped records: each status post is one attempt (a pending post
    is still running), so `newest_by_name` keeps the newest post of each context and the rest of the file reads it
    as a run. A status post's time is both its start and, once it is not pending, its end."""
    out: list[dict[str, Any]] = []
    for st in statuses:
        context = str(st.get("context") or "")
        if context not in COMPILE_STATUSES:
            continue
        state, at = str(st.get("state") or ""), str(st.get("created_at") or st.get("updated_at") or "")
        done = state != "pending"
        no_verdict = str(st.get("description") or "").lstrip().startswith(NO_VERDICT_MARKER)
        conclusion = (NO_VERDICT if no_verdict else "failure" if state in STATUS_RED else "success") if done else None
        out.append({"name": context, "status": "completed" if done else "in_progress", "conclusion": conclusion,
                    "started_at": at, "completed_at": at if done else None, "id": int(st.get("id") or 0),
                    "html_url": str(st.get("target_url") or "")})
    return out


def pending_at_merge(statuses: Iterable[Mapping[str, Any]], merged_at: str) -> dict[str, str]:
    """PENDING_WARN_STATUSES whose newest post at or before the merge was pending: context -> its description.
    A context first posted after the merge was not pending at it."""
    newest: dict[str, tuple[str, int, Mapping[str, Any]]] = {}
    for st in statuses:
        context, at = str(st.get("context") or ""), str(st.get("created_at") or st.get("updated_at") or "")
        if context not in PENDING_WARN_STATUSES or not at or at > merged_at:
            continue
        key = (at, int(st.get("id") or 0))
        if context not in newest or key > newest[context][:2]:
            newest[context] = (*key, st)
    return {c: str(st.get("description") or "") for c, (_, _, st) in sorted(newest.items())
            if st.get("state") == "pending"}


def _can_parallel(client: Any) -> bool:
    """Avoid concurrent calls when a test injects a non-thread-safe fake clock into GitHub."""
    return not (isinstance(client, GitHub) and (client.sleep is not None or client.now is not None))


def _head_checks_and_statuses(client: Any, sha: str) -> tuple[list[Mapping[str, Any]], list[Mapping[str, Any]]]:
    statuses_fn = getattr(client, "statuses", None)
    if statuses_fn is None:
        return list(client.check_runs(sha)), []
    if not _can_parallel(client):
        st = list(statuses_fn(sha))
        return list(client.check_runs(sha)), st
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_st = pool.submit(statuses_fn, sha)
        f_runs = pool.submit(client.check_runs, sha)
        return list(f_runs.result()), list(f_st.result())


def read_statuses(client: Any, sha: str) -> list[Mapping[str, Any]]:
    statuses = getattr(client, "statuses", None)
    return list(statuses(sha)) if statuses else []


def compile_runs(client: Any, sha: str) -> list[Mapping[str, Any]]:
    """The head's compile gates: its check runs, plus its compile statuses when the client reads statuses."""
    runs, statuses = _head_checks_and_statuses(client, sha)
    return runs + status_runs(statuses) if statuses else runs


def late_compiles(runs: Iterable[Mapping[str, Any]], merged_at: str) -> dict[str, str]:
    """Compile checks that were not green when the pull request merged: name -> "red" or "running".

    ISO-8601 UTC timestamps from GitHub compare as strings. A run that completed after the merge was still
    running at it, whatever it concluded later. Success, skipped and neutral before the merge are fine."""
    late: dict[str, str] = {}
    for name, run in newest_by_name(runs).items():
        done = str(run.get("completed_at") or "")
        if run.get("status") != "completed" or not done or done > merged_at:
            late[name] = "running"
        elif run.get("conclusion") in RED:
            late[name] = "red"
    return late


def still_running(runs: Iterable[Mapping[str, Any]], names: Iterable[str]) -> list[str]:
    newest = newest_by_name(runs)
    return sorted(n for n in names if n in newest and newest[n].get("status") != "completed")


def ended_red(runs: Iterable[Mapping[str, Any]], names: Iterable[str]) -> dict[str, str]:
    """Of NAMES, the compiles whose newest run ended red: name -> its job URL."""
    newest = newest_by_name(runs)
    return {n: str(newest[n].get("html_url") or "") for n in sorted(names)
            if n in newest and newest[n].get("status") == "completed" and newest[n].get("conclusion") in RED}


def ended_without_verdict(runs: Iterable[Mapping[str, Any]], names: Iterable[str]) -> list[str]:
    """Of NAMES, the compiles whose newest run ended with no verdict (a `[no-verdict]` status): unknown, not red."""
    newest = newest_by_name(runs)
    return sorted(n for n in names if n in newest and newest[n].get("status") == "completed"
                  and newest[n].get("conclusion") == NO_VERDICT)


def lane_of(head_ref: str, comments: Iterable[Mapping[str, Any]]) -> dict[str, str]:
    """The merging pull request's lane: the newest pr-owner claim (session id, host), else `lane/<name>`."""
    lane: dict[str, str] = {}
    if head_ref.startswith("lane/"):
        lane["lane"] = head_ref[len("lane/"):]
    for c in comments:
        m = OWNER_MARKER.search(str(c.get("body") or ""))
        if not m:
            continue
        try:
            row = json.loads(m.group(1))
        except ValueError:
            continue
        if isinstance(row, dict) and row.get("id") and row.get("id") != "none":
            lane["owner"] = str(row["id"])
            if row.get("host"):
                lane["host"] = str(row["host"])
    return lane


def compile_unit(path: str) -> str:
    """The compile unit a source file belongs to: a Swift package target (`.../Sources/<Module>/`, `.../Tests/<T>/`),
    a Rust crate (`.../crates/<name>/`, else the folder holding `src/`), else the file itself. Two pull requests that
    each change a file of the same unit can break its compile together (duplicate declarations, a removed member)."""
    parts = path.split("/")
    for marker in ("Sources", "Tests", "crates"):
        if marker in parts[:-1]:
            i = parts.index(marker)
            if i + 1 < len(parts) - 1:
                return "/".join(parts[: i + 2]) + "/"
    if "src" in parts[:-1]:
        return "/".join(parts[: parts.index("src")]) + "/"
    return path


def compiled_units(files: Iterable[str]) -> set[str]:
    return {compile_unit(f) for f in files if COMPILED.search(f)}


def green_compile_start(runs: Iterable[Mapping[str, Any]], statuses: Iterable[Mapping[str, Any]],
                        merged_at: str) -> str:
    """When the oldest compile the merge relied on started: the earliest start of a compile check run green before
    the merge, and of a compile status green before it (its start: the newest pending post before that green, else
    the green post). "" when no compile was green at the merge. A base merge landing after this was not compiled."""
    starts: list[str] = []
    for name, r in newest_by_name(runs).items():
        done = str(r.get("completed_at") or "")
        if r.get("status") == "completed" and done and done <= merged_at and r.get("conclusion") not in RED:
            starts.append(str(r.get("started_at") or done))
    contexts = COMPILE_STATUSES | PENDING_WARN_STATUSES
    by_ctx: dict[str, list[Mapping[str, Any]]] = {}
    for st in statuses:
        at = str(st.get("created_at") or st.get("updated_at") or "")
        if str(st.get("context") or "") in contexts and at and at <= merged_at:
            by_ctx.setdefault(str(st["context"]), []).append(st)
    for posts in by_ctx.values():
        posts.sort(key=lambda st: (str(st.get("created_at") or st.get("updated_at") or ""), int(st.get("id") or 0)))
        if posts[-1].get("state") != "success":
            continue
        green = str(posts[-1].get("created_at") or posts[-1].get("updated_at"))
        pend = [str(p.get("created_at") or p.get("updated_at")) for p in posts if p.get("state") == "pending"]
        starts.append(pend[-1] if pend else green)
    return min(starts) if starts else ""


def landed_prs(commits: Iterable[Mapping[str, Any]]) -> list[str]:
    """`#N` of each squash merge in COMMITS (its subject's last `(#N)`), else the short sha."""
    out = []
    for c in commits:
        subject = str((c.get("commit") or {}).get("message") or "").split("\n", 1)[0]
        nums = re.findall(r"\(#(\d+)\)", subject)
        out.append(f"#{nums[-1]}" if nums else str(c.get("sha") or "")[:12])
    return out


def stale_base(client: Any, pr: Mapping[str, Any], runs: list[Mapping[str, Any]],
               statuses: list[Mapping[str, Any]]) -> dict[str, Any]:
    """{} unless the merge's green compiles ran on a stale base: a merge landed on feat-cmux-next after they started
    and changed a compile unit this pull request changes too. Else {"since", "prs", "units"}. Three reads at most;
    a client without `commit` (old fakes) never says stale."""
    if not hasattr(client, "commit"):
        return {}
    merged_at, merge_sha = str(pr.get("merged_at") or ""), str(pr.get("merge_commit_sha") or "")
    since = green_compile_start(runs, statuses, merged_at)
    if not since or not merge_sha:
        return {}
    merge = client.commit(merge_sha)
    mine = compiled_units(str(f.get("filename") or "") for f in merge.get("files") or [])
    parents = merge.get("parents") or []
    if not mine or not parents:
        return {}
    parent = str(parents[0].get("sha") or "")
    base_then = client.commit_before(parent, since)
    if not base_then or base_then == parent:
        return {}
    cmp = client.compare(base_then, parent)
    theirs = compiled_units(str(f.get("filename") or "") for f in cmp.get("files") or [])
    shared = sorted(mine & theirs)
    if not shared:
        return {}
    commits = list(cmp.get("commits") or [])
    return {"since": since, "prs": landed_prs(commits), "units": shared, "base": base_then}


def golden_verdict(client: Any, merge_sha: str, units: Iterable[str], files: Iterable[str] = ()) -> dict[str, str]:
    """The merged result's compile verdict: the oldest commit from MERGE_SHA on (GOLDEN_SCAN at most) whose
    `nightly-golden/compile` is final. {"state": "success"|"failure"|"other"|"", "sha", "url", "error"}: "failure"
    when its first error is in a shared unit (or a file of this pull request), "other" for a red elsewhere (it
    hides this merge's verdict; the scan goes on past it), "" while none is final."""
    shared, files = set(units), set(files)
    chain = [merge_sha] + [str(c.get("sha") or "") for c in client.compare(merge_sha, "feat-cmux-next").get("commits")
                           or []]
    other: dict[str, str] = {}
    targets = chain[:GOLDEN_SCAN]
    wave_size = 4 if len(targets) > 1 and _can_parallel(client) else 1
    for start in range(0, len(targets), wave_size):
        batch = targets[start:start + wave_size]
        if len(batch) > 1:
            with ThreadPoolExecutor(max_workers=len(batch)) as pool:
                batch_statuses = list(pool.map(client.statuses, batch))
        else:
            batch_statuses = [client.statuses(batch[0])]
        for sha, statuses in zip(batch, batch_statuses):
            posts = [s for s in statuses if s.get("context") == GOLDEN_STATUS]
            if not posts:
                continue
            newest = max(posts, key=lambda s: (str(s.get("created_at") or ""), int(s.get("id") or 0)))
            state, desc = str(newest.get("state") or ""), str(newest.get("description") or "")
            row = {"sha": sha, "url": str(newest.get("target_url") or ""), "error": desc}
            if state == "success":
                return {"state": "success", **row}
            if state in STATUS_RED:
                m = _DIAG_PATH.match(desc)
                path = m.group("path") if m else ""
                if path and (path in files or compile_unit(path) in shared):
                    return {"state": "failure", **row}
                other = other or {"state": "other", **row}
    return other or {"state": "", "sha": "", "url": "", "error": ""}


def stale_body(number: int, merged_at: str, author: str, merger: str, stale: Mapping[str, Any]) -> str:
    prs = ", ".join(stale["prs"][:12]) + (" and more" if len(stale["prs"]) > 12 else "")
    units = ", ".join(f"`{u}`" for u in stale["units"][:6])
    return "\n".join([
        STALE_MARKER,
        f"Warning ({_people(author, merger)}): #{number} merged into feat-cmux-next at {merged_at} on compiles that "
        f"started at {stale['since']}, before {prs} landed. Both sides changed {units}, and nothing compiled them "
        "together. cmux#74898 and #75012 broke the base this way on 2026-12-05 (two `SessionExposureError`).",
        "",
        f"This run follows the merged result's `{GOLDEN_STATUS}` verdict; red in one of those units pages this pull "
        "request and opens a revert after 15 min without an ack. Fix forward at once if you see it red first."])


def acked(comments: Iterable[Mapping[str, Any]], open_prs: Iterable[Mapping[str, Any]], number: int, paged_at: str,
          bot: str) -> str:
    """Why the page counts as answered, or "": an `ack` comment after the page by anyone but BOT, or an open pull
    request that names #NUMBER (a fix forward or a revert)."""
    for c in comments:
        who = str((c.get("user") or {}).get("login") or "")
        if str(c.get("created_at") or "") >= paged_at and who != bot and ACK.match(str(c.get("body") or "")):
            return f"ack by @{who}"
    named = re.compile(rf"#{number}\b")
    for pr in open_prs:
        if pr.get("number") == number:
            continue
        if named.search(f"{pr.get('title') or ''}\n{pr.get('body') or ''}"):
            return f"#{pr.get('number')} names #{number}"
    return ""


def _people(author: str, merger: str) -> str:
    return " ".join(f"@{p}" for p in dict.fromkeys(x for x in (author, merger) if x))


def page_body(number: int, merged_at: str, author: str, merger: str, late: Mapping[str, str],
              red: Mapping[str, str], lane: Mapping[str, str], wait_min: int) -> str:
    who = lane.get("lane") or lane.get("owner") or "no lane"
    row = json.dumps({"pr": number, **lane}, sort_keys=True)
    lines = [MARKER, f"<!-- {PAGE_MARKER} {row} -->",
             f"Page for lane `{who}` ({_people(author, merger)}): #{number} merged into feat-cmux-next at "
             f"{merged_at} before its compile gate was green, and that compile failed on this pull request merged "
             "with the base:", ""]
    for name, url in red.items():
        when = {"red": "red before the merge", "stale": "the merged result; this pull request's compile ran on "
                "a base without the merges it now sits on"}.get(late.get(name, ""), "still running at the merge")
        lines.append(f"- `{name}` ({when}): {url}" if url else f"- `{name}` ({when})")
    lines += ["", "feat-cmux-next most likely does not compile now. Fix it forward or revert this merge now. "
              f"Reply `ack` here, or open the fix pull request naming #{number}, within {wait_min} min; otherwise "
              "a revert pull request of this merge opens (scripts/ci/merged_before_compile.py)."]
    return "\n".join(lines)


def warn_body(number: int, merged_at: str, author: str, merger: str, pending: Mapping[str, str],
              merge_sha: str) -> str:
    lines = [WARN_MARKER,
             f"Warning ({_people(author, merger)}): #{number} merged into feat-cmux-next at {merged_at} while its "
             "compile status was still pending:", ""]
    for context, description in pending.items():
        lines.append(f"- `{context}`: {description}" if description else f"- `{context}`")
    lines += ["", "No compile of this pull request merged with the base had passed, so the merge "
              f"({merge_sha[:12] or 'its merge commit'}) may not compile on feat-cmux-next (cmux#73303 did not). "
              "Check the `cmux-next/compile` status of the merge commit, and fix forward at once if it is red. "
              "Before the next merge, compile its merge commit with the current tip: "
              "`python3 scripts/ci/merged_compile_gate.py --repo manaflow-ai/cmux --pr N --head <full head sha> "
              "--base feat-cmux-next` (docs/ci/landing.md)."]
    return "\n".join(lines)


def revert_body(number: int, merge_sha: str, red: Mapping[str, str]) -> str:
    jobs = ", ".join(f"[`{n}`]({u})" if u else f"`{n}`" for n, u in red.items())
    return (f"Reverts #{number} ({merge_sha[:12]}). It merged into feat-cmux-next before its compile gate was green, "
            f"and {jobs} failed after the merge. Its lane did not ack the page within {ACK_WAIT_S // 60} min "
            "(scripts/ci/merged_before_compile.py). Land this, or close it once a fix forward lands.")


class GitHub:
    """The real client: gh for the API, git for the revert."""

    def __init__(self, repo: str, bot: str, base_dir: str = ".", read_budget_s: float | None = None,
                 sleep: Callable[[float], None] | None = None, now: Callable[[], float] | None = None):
        self.repo, self.bot, self.base_dir = repo, bot, base_dir
        self.read_budget_s, self.sleep, self.now = read_budget_s, sleep, now

    def _gh_once(self, *args: str) -> Any:
        done = run_bounded(["gh", "api", *args], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise RuntimeError(f"gh api {' '.join(args)}: {done.stderr.strip()[:300]}")
        return json.loads(done.stdout or "null")

    def _gh(self, *args: str) -> Any:
        """One `gh api` call. A read (no -X) is retried with backoff (gate_read.read) and raises gate_read.Unread
        when it still fails; a write is made once, so a comment is never posted twice."""
        if "-X" in args:
            return self._gh_once(*args)
        return gate_read.read(lambda: self._gh_once(*args), what=f"gh api {args[0] if args else ''}",
                              budget=self.read_budget_s, sleep=self.sleep, now=self.now,
                              retry=(RuntimeError, ValueError, OSError, subprocess.SubprocessError))

    def _items(self, route: str) -> list[Mapping[str, Any]]:
        """Every item of a GitHub list, one bounded page per `gh api` call (scripts/ci/gh_pages.py): the gh quota
        wrapper refuses an unbounded paginating call. A list past the page cap raises (a ValueError), never a short
        list read as whole."""
        return gh_pages.items(self._gh, route)

    def check_runs(self, sha: str) -> list[Mapping[str, Any]]:
        return self._items(f"repos/{self.repo}/commits/{sha}/check-runs")

    def statuses(self, sha: str) -> list[Mapping[str, Any]]:
        return self._items(f"repos/{self.repo}/commits/{sha}/statuses")

    def commit(self, sha: str) -> Mapping[str, Any]:
        """One commit with its parents and files (a squash merge's files are its pull request's)."""
        return self._gh(f"repos/{self.repo}/commits/{sha}") or {}

    def commit_before(self, ref: str, until: str) -> str:
        """The newest first-parent commit of REF committed at or before UNTIL: the base a compile started on."""
        rows = self._gh(f"repos/{self.repo}/commits?sha={ref}&until={until}&per_page=1") or []
        return str(rows[0].get("sha") or "") if rows else ""

    def compare(self, base: str, head: str) -> Mapping[str, Any]:
        return self._gh(f"repos/{self.repo}/compare/{base}...{head}?per_page=100") or {}

    def comments(self, number: int) -> list[Mapping[str, Any]]:
        return self._items(f"repos/{self.repo}/issues/{number}/comments")

    def open_prs(self) -> list[Mapping[str, Any]]:
        return self._gh(f"repos/{self.repo}/pulls?state=open&base=feat-cmux-next&sort=created&direction=desc"
                        "&per_page=100") or []

    def comment(self, number: int, body: str) -> str:
        return str((self._gh(f"repos/{self.repo}/issues/{number}/comments", "-X", "POST", "-f", f"body={body}")
                    or {}).get("created_at") or "")

    def revert(self, number: int, merge_sha: str, title: str, body: str) -> str:
        """Revert MERGE_SHA on feat-cmux-next's tip in the checkout at self.base_dir (a full checkout whose origin
        pushes with a token that starts workflows), push it as REVERT_BRANCH and open the pull request. "" when the
        revert does not apply cleanly."""
        branch = REVERT_BRANCH.format(n=number)

        def git(*a: str, ok: bool = True) -> subprocess.CompletedProcess:
            done = run_bounded(["git", "-C", self.base_dir, *a], capture_output=True, text=True, timeout=300)
            if ok and done.returncode != 0:
                raise RuntimeError(f"git {' '.join(a)}: {done.stderr.strip()[:300]}")
            return done

        git("fetch", "--no-tags", "origin", "+refs/heads/feat-cmux-next:refs/remotes/origin/feat-cmux-next")
        git("checkout", "-B", branch, "origin/feat-cmux-next")
        if git("-c", "user.name=cmux-bot", "-c", "user.email=cmux-bot@users.noreply.github.com",
               "revert", "--no-edit", merge_sha, ok=False).returncode != 0:
            git("revert", "--abort", ok=False)
            return ""
        git("push", "--force", "origin", f"HEAD:refs/heads/{branch}")
        pr = self._gh(f"repos/{self.repo}/pulls", "-X", "POST", "-f", f"title={title}", "-f", f"head={branch}",
                      "-f", "base=feat-cmux-next", "-f", f"body={body}")
        return str((pr or {}).get("html_url") or "")


def act(pr: Mapping[str, Any], client: Any, *, wait_s: int, poll_s: int = 60, ack_wait_s: int = ACK_WAIT_S,
        now: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep,
        log: Callable[[str], None] = print) -> str:
    """Run the steps for one merged pull request. Returns what happened: "green", "warned" (a compile status was
    pending at the merge, and nothing compiled late and red), "acked", "reverted", "revert-failed", "late-green" or
    "unknown" (a GitHub read still failed after its retries, or a late compile ended with no verdict: no page and no
    revert follow, and the run is not red)."""
    try:
        return _act(pr, client, wait_s=wait_s, poll_s=poll_s, ack_wait_s=ack_wait_s, now=now, sleep=sleep, log=log)
    except gate_read.Unread as error:
        log(gate_read.unknown_annotation(
            "Merged before compile", error,
            f"#{pr.get('number')}: no verdict, so no page and no revert; re-run this job once GitHub answers"))
        return gate_read.UNKNOWN


def _act(pr: Mapping[str, Any], client: Any, *, wait_s: int, poll_s: int, ack_wait_s: int,
         now: Callable[[], float], sleep: Callable[[float], None], log: Callable[[str], None]) -> str:
    number, sha, merged_at = int(pr["number"]), pr["head"]["sha"], str(pr["merged_at"])
    check_runs, statuses = _head_checks_and_statuses(client, sha)
    pending = pending_at_merge(statuses, merged_at)
    if pending:
        if any(WARN_MARKER in str(c.get("body") or "") for c in client.comments(number)):
            log(f"#{number}: merged with {sorted(pending)} pending; warned before")
        else:
            client.comment(number, warn_body(number, merged_at, pr["user"]["login"],
                                             (pr.get("merged_by") or {}).get("login", ""), pending,
                                             str(pr.get("merge_commit_sha") or "")))
            log(f"#{number}: merged with {sorted(pending)} pending; warned on the pull request")
    runs = check_runs + status_runs(statuses)
    late = late_compiles(runs, merged_at)
    if not late:
        stale = stale_base(client, pr, runs, statuses)
        if stale:
            return _act_stale(pr, client, stale, wait_s=wait_s, poll_s=poll_s, ack_wait_s=ack_wait_s, now=now,
                              sleep=sleep, log=log)
        log(f"#{number}: every compile gate was green or skipped at the merge ({merged_at})")
        return "warned" if pending else "green"
    log(f"#{number} merged at {merged_at} with compile gates not green: {late}")
    deadline = now() + wait_s
    runs = compile_runs(client, sha)
    # A handed-off compile's status can appear just after the merge (cmux#71827: 1 s later): late too.
    late = {**late_compiles(runs, merged_at), **late}
    while still_running(runs, late) and now() < deadline:
        sleep(poll_s)
        runs = compile_runs(client, sha)
        late = {**late_compiles(runs, merged_at), **late}
    red = ended_red(runs, late)
    unread = ended_without_verdict(runs, late)
    if not red and unread:
        log(f"::warning title=Merged before compile: unknown::#{number}: {unread} ended with no compile verdict "
            f"({NO_VERDICT_MARKER}); no page and no revert. The post-merge head compile gives the merge its verdict.")
        return gate_read.UNKNOWN
    if not red:
        log(f"#{number}: the late compiles ended green or are still running: {still_running(runs, late)}")
        return "warned" if pending else "late-green"
    return _page_then_revert(pr, client, late, red, poll_s=poll_s, ack_wait_s=ack_wait_s, now=now, sleep=sleep,
                             log=log)


def _act_stale(pr: Mapping[str, Any], client: Any, stale: Mapping[str, Any], *, wait_s: int, poll_s: int,
               ack_wait_s: int, now: Callable[[], float], sleep: Callable[[float], None],
               log: Callable[[str], None]) -> str:
    """The merge's compiles were green on a stale base (`stale_base`): warn once, then follow the merged result's
    golden verdict; red in a shared unit pages and reverts like a late compile. "stale-green", "stale-unknown" (no
    verdict within WAIT_S, or only a red elsewhere), or the page's outcome."""
    number, merged_at = int(pr["number"]), str(pr["merged_at"])
    merge_sha = str(pr.get("merge_commit_sha") or "")
    author, merger = pr["user"]["login"], (pr.get("merged_by") or {}).get("login", "")
    log(f"#{number}: compiled on a stale base: {dict(stale)}")
    if _can_parallel(client):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_comments = pool.submit(client.comments, number)
            f_commit = pool.submit(client.commit, merge_sha)
            existing_comments = f_comments.result()
            commit_obj = f_commit.result()
    else:
        existing_comments = client.comments(number)
        commit_obj = client.commit(merge_sha)
    if not any(STALE_MARKER in str(c.get("body") or "") for c in existing_comments):
        client.comment(number, stale_body(number, merged_at, author, merger, stale))
    files = [str(f.get("filename") or "") for f in (commit_obj.get("files") or [])]
    deadline = now() + wait_s
    while True:
        verdict = golden_verdict(client, merge_sha, stale["units"], files)
        if verdict["state"] == "success":
            log(f"#{number}: the merged result compiled at {verdict['sha'][:12]}")
            return "stale-green"
        if verdict["state"] == "failure":
            break
        if now() >= deadline:
            log(f"#{number}: no golden verdict on the merged result in time ({verdict})")
            return "stale-unknown"
        sleep(poll_s)
    name = f"{GOLDEN_STATUS} at {verdict['sha'][:12]}: {verdict['error']}"
    return _page_then_revert(pr, client, {name: "stale"}, {name: verdict["url"]}, poll_s=poll_s,
                             ack_wait_s=ack_wait_s, now=now, sleep=sleep, log=log)


def _page_then_revert(pr: Mapping[str, Any], client: Any, late: Mapping[str, str], red: Mapping[str, str], *,
                      poll_s: int, ack_wait_s: int, now: Callable[[], float], sleep: Callable[[float], None],
                      log: Callable[[str], None]) -> str:
    number, merged_at = int(pr["number"]), str(pr["merged_at"])
    author, merger = pr["user"]["login"], (pr.get("merged_by") or {}).get("login", "")
    lane = lane_of(str(pr["head"].get("ref") or ""), client.comments(number))
    paged_at = client.comment(number, page_body(number, merged_at, author, merger, late, red, lane,
                                                ack_wait_s // 60))
    log(f"#{number}: paged lane {lane or '(none)'} at {paged_at}")
    deadline = now() + ack_wait_s
    while True:
        if _can_parallel(client):
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_comments = pool.submit(client.comments, number)
                f_open = pool.submit(client.open_prs)
                comments_now, open_now = f_comments.result(), f_open.result()
        else:
            comments_now, open_now = client.comments(number), client.open_prs()
        why = acked(comments_now, open_now, number, paged_at, client.bot)
        if why:
            log(f"#{number}: answered ({why}); no revert")
            return "acked"
        if now() >= deadline:
            break
        sleep(poll_s)
    merge_sha = str(pr.get("merge_commit_sha") or "")
    url = client.revert(number, merge_sha, f"Revert #{number}: merged before its compile was green",
                        revert_body(number, merge_sha, red))
    if url:
        client.comment(number, f"{MARKER}\nNo ack within {ack_wait_s // 60} min: revert pull request {url}. "
                               "Land it, or close it once a fix forward lands.")
        return "reverted"
    client.comment(number, f"{MARKER}\nNo ack within {ack_wait_s // 60} min, and the revert of {merge_sha[:12]} "
                           "does not apply cleanly on feat-cmux-next: fix forward now.")
    return "revert-failed"


def gate(pr: Mapping[str, Any], client: Any, output: str | None = None) -> int:
    """The workflow's warm-pool gate: need=false only when every compile gate was green or skipped at the merge.

    The check job holds the cmux-bot App key, so it runs on a one-job secret JIT VM; on 2026-12-01 (02-08Z) it
    started 136 of them in 6 h, a median 5.6 min queue each, and a merge whose compiles were green ends in act's
    first read. This makes that read (the job token's checks: read) on the warm pool. need=true when a compile was
    late; a read that fails says so and writes nothing, so the check job runs as before (fail open)."""
    output = output if output is not None else os.environ.get("GITHUB_OUTPUT")
    if not pr.get("merged"):
        need, why = False, "not merged"
    else:
        try:
            sha, merged_at = pr["head"]["sha"], str(pr["merged_at"])
            check_runs, statuses = _head_checks_and_statuses(client, sha)
            runs = check_runs + status_runs(statuses)
            late = late_compiles(runs, merged_at)
            pending = pending_at_merge(statuses, merged_at)
            stale = {} if late else stale_base(client, pr, runs, statuses)
        except (RuntimeError, ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
            # Unknown: need stays unset, so the check job runs and reads again (with its own retries).
            print(gate_read.unknown_annotation("Merged before compile gate", error,
                                               "the check job runs and reads again"))
            return 0
        need = bool(late or pending or stale)
        why = (f"late at the merge: {late}" if late else
               f"compiled on a stale base: {stale}" if stale else
               f"pending at the merge (warn): {sorted(pending)}" if pending else
               "every compile gate was green or skipped at the merge")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"need={'true' if need else 'false'}\n")
    print(f"need={'true' if need else 'false'}: #{pr.get('number')} {why}", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--event", required=True, help="the pull_request event JSON ($GITHUB_EVENT_PATH)")
    ap.add_argument("--repo", required=True)
    ap.add_argument("--bot", default=os.environ.get("MERGED_COMPILE_BOT", "github-actions[bot]"),
                    help="the login the page is posted as (its own comments never ack)")
    ap.add_argument("--wait-s", type=int, default=int(os.environ.get("MERGED_COMPILE_WAIT_S", "4800")))
    ap.add_argument("--ack-wait-s", type=int, default=int(os.environ.get("MERGED_COMPILE_ACK_WAIT_S", ACK_WAIT_S)))
    ap.add_argument("--poll-s", type=int, default=60)
    ap.add_argument("--base-dir", default=".", help="a full feat-cmux-next checkout the revert is made and pushed in")
    ap.add_argument("--gate", action="store_true",
                    help="one check-runs read; write need=true|false to GITHUB_OUTPUT: whether any compile was late")
    a = ap.parse_args(argv)
    with open(a.event, encoding="utf-8") as fh:
        pr = json.load(fh)["pull_request"]
    if a.gate:
        # The gate step has 2 min: its retries stop sooner, and a read it cannot make starts the check job.
        return gate(pr, GitHub(a.repo, a.bot, a.base_dir, read_budget_s=min(gate_read.budget_s(), 60.0)))
    if not pr.get("merged"):
        print("not merged: nothing to check")
        return 0
    what = act(pr, GitHub(a.repo, a.bot, a.base_dir), wait_s=a.wait_s, poll_s=a.poll_s, ack_wait_s=a.ack_wait_s)
    if what == gate_read.UNKNOWN:
        print(f"#{pr['number']}: unknown: no compile verdict could be read; not red, no page, no revert")
    elif what == "warned":
        print(f"::warning title=Merged with its compile pending::#{pr['number']}: merged while its compile status "
              "was pending; warned on the pull request")
    elif exit_code(what):  # the compile went red after the merge
        print(f"::error title=Merged before its compile was green::#{pr['number']}: compile failed after the merge "
              f"({what})")
    return exit_code(what)


def exit_code(what: str) -> int:
    """1 when a compile went red after the merge (the run goes red), else 0: a pending-status warning is not red."""
    return 1 if what in ("reverted", "revert-failed", "acked") else 0


if __name__ == "__main__":
    sys.exit(main())
