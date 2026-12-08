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
"""

from __future__ import annotations

import argparse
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


def read_statuses(client: Any, sha: str) -> list[Mapping[str, Any]]:
    statuses = getattr(client, "statuses", None)
    return list(statuses(sha)) if statuses else []


def compile_runs(client: Any, sha: str) -> list[Mapping[str, Any]]:
    """The head's compile gates: its check runs, plus its compile statuses when the client reads statuses."""
    runs = list(client.check_runs(sha))
    statuses = getattr(client, "statuses", None)
    return runs + status_runs(statuses(sha)) if statuses else runs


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
        when = "red before the merge" if late.get(name) == "red" else "still running at the merge"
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
                 sleep: Callable[[float], None] | None = None):
        self.repo, self.bot, self.base_dir = repo, bot, base_dir
        self.read_budget_s, self.sleep = read_budget_s, sleep

    def _gh_once(self, *args: str) -> Any:
        done = subprocess.run(["gh", "api", *args], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise RuntimeError(f"gh api {' '.join(args)}: {done.stderr.strip()[:300]}")
        return json.loads(done.stdout or "null")

    def _gh(self, *args: str) -> Any:
        """One `gh api` call. A read (no -X) is retried with backoff (gate_read.read) and raises gate_read.Unread
        when it still fails; a write is made once, so a comment is never posted twice."""
        if "-X" in args:
            return self._gh_once(*args)
        return gate_read.read(lambda: self._gh_once(*args), what=f"gh api {args[0] if args else ''}",
                              budget=self.read_budget_s, sleep=self.sleep,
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
            done = subprocess.run(["git", "-C", self.base_dir, *a], capture_output=True, text=True, timeout=300)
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
    statuses = read_statuses(client, sha)
    pending = pending_at_merge(statuses, merged_at)
    if pending:
        if any(WARN_MARKER in str(c.get("body") or "") for c in client.comments(number)):
            log(f"#{number}: merged with {sorted(pending)} pending; warned before")
        else:
            client.comment(number, warn_body(number, merged_at, pr["user"]["login"],
                                             (pr.get("merged_by") or {}).get("login", ""), pending,
                                             str(pr.get("merge_commit_sha") or "")))
            log(f"#{number}: merged with {sorted(pending)} pending; warned on the pull request")
    runs = list(client.check_runs(sha)) + status_runs(statuses)
    late = late_compiles(runs, merged_at)
    if not late:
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
    author, merger = pr["user"]["login"], (pr.get("merged_by") or {}).get("login", "")
    lane = lane_of(str(pr["head"].get("ref") or ""), client.comments(number))
    paged_at = client.comment(number, page_body(number, merged_at, author, merger, late, red, lane,
                                                ack_wait_s // 60))
    log(f"#{number}: paged lane {lane or '(none)'} at {paged_at}")
    deadline = now() + ack_wait_s
    while True:
        why = acked(client.comments(number), client.open_prs(), number, paged_at, client.bot)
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
            statuses = read_statuses(client, sha)
            late = late_compiles(list(client.check_runs(sha)) + status_runs(statuses), merged_at)
            pending = pending_at_merge(statuses, merged_at)
        except (RuntimeError, ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
            # Unknown: need stays unset, so the check job runs and reads again (with its own retries).
            print(gate_read.unknown_annotation("Merged before compile gate", error,
                                               "the check job runs and reads again"))
            return 0
        need = bool(late or pending)
        why = (f"late at the merge: {late}" if late else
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
