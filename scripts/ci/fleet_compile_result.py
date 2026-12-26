#!/usr/bin/env python3
"""fleet_compile_result.py: read the build fleet's one compile of a head instead of compiling it again.

The controller's tip check (cmux_next_tip_check.go) compiles the app at every pull request head and
feat-cmux-next push in SwiftPM Release (-Onone), and the results service serves its record at
RESULTS/<sha>?repo=OWNER/NAME[&pr=N][&wait=S] (compile-status posts it as cmux-next/compile). The
fleet compile jobs (app-compile-fleet, swift-canary-fleet, release-compile-fast) compiled the same head
again: 2026-11-20..21, 5.2k of their 7.5k machine-minutes were on heads the tip check also compiled
(cmuxterm-hq docs/ci/fleet-282-2026-11-21.md). They call this first and compile only when it says
"none".

Prints one word on stdout and exits 0:
  pass   the record for exactly this sha and repo, recipe 2, release-onone, passed
  fail   that record failed (a compile verdict, not a fault)
  none   no usable verdict: no record within --no-record seconds, a record that does not match,
         unavailable, or the --wait deadline passed with no record read last. The caller compiles as before.
  pending  the --wait deadline passed while the controller's newest record said the check was still queued
         or running: the fleet holds the head and has not finished it. A caller that does not know the word
         compiles as before (every caller but the app compile's reads it as none).
  down   the build controller, which serves the results, was reached and did not answer (the CDN's 524,
         or this read's own timeout) for DOWN_AFTER seconds, counted from the start of the first read that
         failed. A compile submits to that same process, so the caller gives no verdict at once instead of
         submitting; a caller that does not know the word compiles as before. A service that cannot be
         reached at all (no connection, the tunnel's 502 or 530) is still "none" after DOWN_AFTER: the
         controller may answer its own address. Phase test-compile is the exception: no caller compiles test
         targets itself on "none", and only a read that reaches the controller submits the compile, so an
         unreachable service is retried for all of --wait (cmux#80302).
  awaiting_land  (--tier only) a pull request head with no `ready-to-land` or `full-ci` label: the controller
         runs no check for it now, and the Release compile at land compiles it. The caller ends neutral at once.
  handed_off  (--handoff only) a pull request head's test-target compile is still running and the controller
         posts its verdict itself as the commit status cmux-next/test-compile (the receipt's "status_poster":
         "controller"; cmuxterm-hq test_compile_status_poster.go). The caller ends green at once and holds no
         runner through the compile; the status gates the merge. A caller that does not know the word waits.
  superseded  a feat-cmux-next push tip (no --pr) the controller will not check because a newer push
         tip is checked instead (its check covers this push's commits, and a red there names them).
         The caller confirms the branch head moved before it skips; a caller that does not know the
         word compiles as before.
With --phase app-debug it reads the pull request app compile's own check instead (the build fleet's Debug
`--app` compile of a same-repository pull request head, configuration "debug"): the controller submits it
when that job is queued or when this read names the pull request, and it never stands for the land Release.
With --phase test-compile --packages A,B it reads the pull request's test-target compile of those packages
(`swift build --build-tests`, configuration "test-compile"); the read submits it. With --phase rd-host-macos
it reads cmux-rd-host's macOS fmt, clippy and tests (configuration "rd-host-macos"); the read submits it.

Reasons go to stderr. Usage:
  fleet_compile_result.py --sha SHA --repo OWNER/NAME [--pr N] [--phase app-debug|rd-host-macos|scheme-debug|test-compile
                          [--packages A,B]] [--job-out F] [--wait 1500] [--no-record 600] [--down-after S]
                          [--queued-max S]
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        import deadline_http  # noqa: PLC0415
        _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
    return _HTTP_POOL

RESULTS = "https://gh-events.cmux.com/compile-checks/v1"
RECIPE = 2
# 2026-11-23 09:30-12:10Z the controller answered a plain read of this service in 78 s and the CDN cut reads at
# 100 s (HTTP 524): the old two-minute bound, counted from the end of a failed read, took 6.4-7.5 min to say "none",
# and each compile then submitted to the same controller ended with no verdict 5-8.5 min later (48 of 52 app compile
# jobs from 10:00 to 10:50Z).
DOWN_AFTER = 60
# The CDN in front of the service ends a request with no answer at 100 s (524), and the service holds a read of a
# queued or running record for up to its `wait`: a hold of 300 s ends such a read in a 524 at 100 s even with the
# controller healthy. A 60 s hold answers within the CDN's bound, so a 524 means the controller did not answer.
HOLD_MAX = 60
CONFIGURATION = "release-onone"
# The phases a read can name, and the configuration each one's record carries.
# scheme-debug: the whole Debug cmux DEV app (the cmux app scheme's product) built by the fleet's app recipe for a
# feat-cmux-next push or same-repository pull request head; its job_id names the zipped app (`cmux-ci artifact`).
# rd-host-macos: cmux-rd-host's macOS fmt, clippy and tests (cmux-tui-rust-check.sh rd-host on a fleet Mac) for a
# feat-cmux-next push or same-repository pull request head; the read submits it (fleet-rd-host-macos.yml).
PHASES = {"": CONFIGURATION, "app-debug": "debug", "test-compile": "test-compile", "scheme-debug": "scheme-debug",
          "rd-host-macos": "rd-host-macos", "fast-static-checks": "fast-static-checks",
          "fast-compile-rust": "fast-compile-rust", "fast-clippy-changed": "fast-clippy-changed"}
BASE_REQUIRED_PHASES = {"fast-static-checks", "fast-compile-rust", "fast-clippy-changed"}


def judge(record, sha, repo, configuration=CONFIGURATION):
    """The verdict a record gives this head: pass, fail, pending (still running) or none."""
    if not isinstance(record, dict):
        return "none", "unreadable record"
    if record.get("sha") != sha or record.get("repo") != repo:
        return "none", f"record is for {record.get('repo')}@{record.get('sha')}"
    if record.get("recipe_version") != RECIPE or record.get("configuration") != configuration:
        return "none", f"record is recipe {record.get('recipe_version')} {record.get('configuration')}"
    state = record.get("state") or ""
    if state in ("pass", "fail"):
        # A red names why: the controller's reply carries the failing step's first error (hq#24624).
        detail = "; ".join(str(x) for x in (record.get("reason"), record.get("log_url")) if x)
        return state, f"tip check {state}: {detail}" if detail else f"tip check {state}"
    if state == "unavailable":
        return "none", "the tip check gave no verdict (unavailable)"
    if state == "awaiting_land":
        # Only a read sending tier=1 (--tier) gets it: an unlabeled pull request head, compiled at land instead.
        return "awaiting_land", f"deferred to land: {record.get('reason') or 'no land label yet'}"
    if state == "superseded":
        return "superseded", f"a newer push tip is checked instead: {record.get('superseded_by') or 'unnamed'}"
    return "pending", f"tip check {state or 'queued'}"


# Answers that mean "busy, ask again later", not "down": the service's long-poll slots are full (429) or it is
# starting (503). Busy replies have a separate retry budget from service-down errors.
BUSY = (429, 503)
BUSY_MAX = 900  # a service that only ever answers busy for 15 minutes is down after all
RUST_BUSY_MAX = 180  # fast-compile-rust can compile on Actions when the fleet has no verdict
RETRY_AFTER_MAX = 120


def retry_after(headers):
    """Seconds a Retry-After header asks for (its seconds form), or None."""
    try:
        v = float((headers or {}).get("Retry-After", ""))
    except (TypeError, ValueError):
        return None
    return min(max(v, 1), RETRY_AFTER_MAX) if v == v else None


NO_ANSWER = -1  # fetch's code for a read that timed out: something took it and did not answer


def fetch(url, timeout):
    """(HTTP code, parsed body or None, Retry-After seconds or None); code 0 when nothing could be reached,
    NO_ANSWER when the read timed out."""
    try:
        # The CDN refuses urllib's default user agent with 403 (handbook cdn-refuses-the-default-client).
        req = urllib.request.Request(url, headers={"User-Agent": "cmux-ci-fleet-compile-result/1"})
        opener = urllib.request.urlopen
        if opener is not _STDLIB_URLOPEN:
            with opener(req, timeout=timeout) as r:
                body = r.read()
                code = r.status
                after = retry_after(r.headers)
        else:
            try:
                pool = _http_pool()
            except ImportError:
                with opener(req, timeout=timeout) as r:
                    body = r.read()
                    code = r.status
                    after = retry_after(r.headers)
            else:
                code, body, headers = pool.request(req, timeout, raise_errors=True)
                after = retry_after(headers)
    except urllib.error.HTTPError as e:
        return e.code, None, retry_after(e.headers)
    except TimeoutError:
        return NO_ANSWER, None, None
    except urllib.error.URLError as e:
        is_to = isinstance(e.reason, TimeoutError) or type(e).__name__ == "RequestTimeout"
        return (NO_ANSWER if is_to else 0), None, None
    except (OSError, ValueError):
        return 0, None, None
    try:
        return code, json.loads(body), after
    except ValueError:
        return code, None, after


def read(sha, repo, pr="", wait=1500, no_record=600, results=RESULTS, fetch=fetch, now=time.monotonic,
         sleep=time.sleep, gap=30, down_after=DOWN_AFTER, phase="", packages="", seen=None, tier=False,
         handoff=False, base_sha="", queued_max=0):
    """Wait up to `wait` s for this head's verdict; (word, reason). `seen`, a dict, gets the last record's job_id.
    With `queued_max`, a record still queued (not started) that long since it was first read queued is no verdict:
    the caller compiles itself instead of holding its runner for the rest of `wait`.
    The Rust fast gate also falls back sooner on overload before a compile is known to be running."""
    start = now()
    deadline = start + wait
    q = {"repo": repo}
    if pr:
        q["pr"] = pr
    if phase:
        q["phase"] = phase
    if packages:
        q["packages"] = packages
    if base_sha:
        q["base"] = base_sha
    if tier:
        q["tier"] = "1"  # the controller may answer awaiting_land for an unlabeled head (cmux_next_tip_land_tier.go)
    if handoff:
        q["handoff"] = "status"  # the controller may post the verdict itself (test_compile_status_poster.go)
    base = f"{results}/{sha}?{urllib.parse.urlencode(q)}"
    down_since = None
    gone_since = None  # the first of the 404s in a row since a record was seen
    down_unanswered = None  # every failed read since down_since was the controller not answering
    busy_since = None
    busy_max = RUST_BUSY_MAX if phase == "fast-compile-rust" else BUSY_MAX
    busy_deadline = deadline
    queued_since = None  # the first read, in a row, whose record was queued and not yet running
    seen_record = False
    running = False  # the newest read was a record still queued or running
    last = "no read"
    wait_next = gap
    while True:
        left = min(deadline, busy_deadline) - now()
        if left <= 1:
            if busy_deadline < deadline:
                return "none", f"results service busy for {busy_max} s ({last})"
            # A record still running at the deadline is the fleet holding the head, not no verdict: the app compile
            # warns on it (2026-11-24-app-compile-fleet-4). cmux#67148 at d6f48f5d (2026-11-29) read "none (no verdict
            # in 2400 s (tip check running))" and went red after 40 min with nothing compiled.
            return ("pending" if running else "none"), f"no verdict in {wait} s ({last})"
        hold = int(min(max(left - 30, 1), HOLD_MAX))
        if queued_max and not (seen_record and queued_since is None):
            q_left = queued_max if queued_since is None else max(1, int(queued_max - (now() - queued_since)))
            hold = min(hold, max(1, q_left))
        asked = now()
        timeout = min(hold + 15, left) if busy_deadline < deadline else hold + 15
        got = fetch(f"{base}&wait={hold}", timeout)
        code, body = got[0], got[1]
        after = got[2] if len(got) > 2 else None
        wait_next = gap
        running = False
        if code != 404:
            gone_since = None
        if code == 200:
            down_since = down_unanswered = busy_since = None
            busy_deadline = deadline
            seen_record = True
            word, last = judge(body, sha, repo, PHASES[phase])
            if seen is not None and isinstance(body, dict) and body.get("job_id"):
                seen["job_id"] = str(body["job_id"])
            if word != "pending":
                return word, last
            running = True
            if isinstance(body, dict) and (body.get("state") or "queued") == "queued":
                queued_since = queued_since if queued_since is not None else asked
                # 2026-12-06/07: the landing dispatch's compile (changed cmux-tui crates) read "pending (no verdict in
                # 1200 s (tip check queued))" and then compiled on Actions anyway (jobs 146371866618, 146370968799):
                # 20 of its 33 runner minutes held idle on a check the fleet never started.
                if queued_max and now() - queued_since >= queued_max:
                    return "none", f"the tip check stayed queued for {now() - queued_since:.0f} s; the fleet has not started it"
            else:
                queued_since = None
                # Give a known running compile the usual retry budget before considering another compile.
                busy_max = BUSY_MAX
            if handoff and body.get("status_poster") == "controller":
                return "handed_off", f"{last}; the controller posts cmux-next/test-compile"
            if after:
                wait_next = after  # answered at once because the long-poll slots were full
        elif code == 404:
            down_since = down_unanswered = busy_since = None
            busy_deadline = deadline
            last = "no record yet"
            if not seen_record and now() - start >= no_record:
                return "none", f"the tip check has no record of this head after {no_record} s"
            # A record seen once and then gone (404 again) waited the whole --wait: fleet/test-compile jobs
            # 141338087789 and 141324829839 read "none (no verdict in 3600 s (no record yet))" 60 min in, and the linux
            # job 141377429466's base read did the same for 1439 s (2026-11-29, incident hosted#1534). Gone for the
            # no-record bound is no verdict, as a record never seen is.
            gone_since = gone_since if gone_since is not None else asked
            if seen_record and now() - gone_since >= no_record:
                return "none", f"the tip check's record of this head went away for {now() - gone_since:.0f} s"
        elif code in BUSY:
            # Busy is an answer: the service is up and asks us to come back (hq#24624: job 138782761400 read a 429
            # as "down" and failed closed). Back off as it says, else 30, 60, 120 s.
            down_since = down_unanswered = None
            busy_since = busy_since if busy_since is not None else now()
            last = f"HTTP {code}, busy"
            if now() - busy_since >= busy_max:
                return "none", f"results service busy for {busy_max} s ({last})"
            if busy_max < BUSY_MAX:
                busy_deadline = busy_since + busy_max
            wait_next = after or min(gap * 2 ** min(int((now() - busy_since) // gap), 2), 120)
        else:
            unanswered = code in (524, NO_ANSWER)
            last = "no answer in time" if code == NO_ANSWER else f"HTTP {code}" if code else "not reached"
            # Counted from when the failed read was sent: one read the CDN holds 100 s before its 524 is
            # already past the bound.
            down_since = down_since if down_since is not None else asked
            down_unanswered = unanswered and (down_unanswered is not False)
            if now() - down_since >= down_after:
                if down_unanswered:
                    return "down", f"the controller did not answer ({last}) for {now() - down_since:.0f} s"
                # cmux#80302 at c77f6946 (2026-12-13 00:07Z): the push run's test-target read got the tunnel's 530
                # for 60 s and said none; nothing reached the controller, so nothing submitted the compile or posted
                # cmux-next/test-compile, and land-judge held the PR on compile_missing. The app compile's callers
                # compile themselves on "none"; no test-compile caller does, so its read keeps trying until --wait
                # (the deadline above still answers none: unreachable all along is no verdict, never a pass).
                if phase != "test-compile":
                    return "none", f"results service down ({last})"
                last = f"results service down ({last})"
                wait_next = min(gap * 2 ** min(int((now() - down_since) // max(gap, 1)), 2), 120)
        cap = min(deadline, busy_deadline)
        if queued_max and queued_since is not None:
            cap = min(cap, queued_since + queued_max)
        sleep(min(wait_next, max(cap - now(), 0)))


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--sha", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--pr", default="")
    p.add_argument("--wait", type=int, default=1500)
    p.add_argument("--no-record", type=int, default=600)
    p.add_argument("--down-after", type=int, default=DOWN_AFTER,
                   help="seconds of an unanswered results service before returning a no-verdict answer")
    p.add_argument("--phase", default="", choices=sorted(PHASES))
    p.add_argument("--packages", default="", help="comma or space separated; phase test-compile only")
    p.add_argument("--base", default="", help="40-hex base commit sha; required for fast-static-checks, fast-compile-rust, and fast-clippy-changed")
    p.add_argument("--tier", action="store_true",
                   help="accept awaiting_land: an unlabeled pull request head is compiled at land, not now")
    p.add_argument("--handoff", action="store_true",
                   help="phase test-compile with --pr: accept handed_off, the controller posts the verdict as a status")
    p.add_argument("--queued-max", type=int, default=0,
                   help="seconds a record may stay queued (not started) before the answer is none; 0 waits all of --wait")
    p.add_argument("--job-out", default="", help="write the matching record's fleet job id to this file")
    a = p.parse_args(argv)
    if len(a.sha) != 40 or any(c not in "0123456789abcdef" for c in a.sha):
        print(f"fleet compile result: bad sha {a.sha!r}", file=sys.stderr)
        print("none")
        return 0
    packages = ",".join(sorted({x for x in a.packages.replace(",", " ").split() if x}))
    if a.phase == "test-compile" and not packages:
        print("fleet compile result: --phase test-compile needs --packages", file=sys.stderr)
        print("none")
        return 0
    base_sha = a.base.strip().lower()
    if a.phase in BASE_REQUIRED_PHASES and (len(base_sha) != 40 or any(c not in "0123456789abcdef" for c in base_sha)):
        print(f"fleet compile result: --phase {a.phase} needs a 40-hex --base sha", file=sys.stderr)
        print("none")
        return 0
    seen = {}
    word, why = read(a.sha, a.repo, a.pr if a.pr.isdigit() else "", a.wait, a.no_record, phase=a.phase,
                     packages=packages if a.phase == "test-compile" else "", seen=seen, tier=a.tier,
                     handoff=a.handoff and a.phase == "test-compile" and a.pr.isdigit(),
                     base_sha=base_sha if a.phase in BASE_REQUIRED_PHASES else "",
                     down_after=max(a.down_after, 0), queued_max=max(a.queued_max, 0))
    if a.job_out:
        with open(a.job_out, "w") as f:
            f.write(seen.get("job_id", "") + "\n")
    print(f"fleet compile result for {a.sha}: {word} ({why})", file=sys.stderr)
    print(word)
    return 0


if __name__ == "__main__":
    sys.exit(main())
