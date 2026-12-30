#!/usr/bin/env python3
"""The golden compile record and the fail-fast alert for the NEXT nightly.

Leo, 2026-12-04: (paraphrased) why not pick a golden compilable commit, and why could we not
fail faster there #74123 merged at 03:22Z, the promote took the tip at 03:24Z, the nightly's Release compile
failed at 03:34Z on a Swift error, and nobody knew until 03:40Z.

  record --sha SHA --result success|failure [--diagnostic LINE | --log FILE] [--run-url URL] [--defer-ref]
      The golden compile verdict job. Sets the commit status `nightly-golden/compile` on SHA (the promote,
      scripts/cmux-next/request-nightly-next.sh golden_compiled, reads it) and, on success, moves refs/golden/compile
      to SHA when SHA descends from it (never back). On failure it alerts too.
  advance-ref --sha SHA
      Run the same ref update after dispatching the compiled SHA's tree request.
  alert --sha SHA --log FILE --source NAME
      First error line of the log, the merged PRs since the last golden commit that could have caused it, and a
      GitHub issue labelled nightly-fail-fast (leo-workspace's nightly_fail_fast watcher reads it into the
      coordinator's inbox and NOW). Also called by app-build-release.sh when the nightly's own Release compile fails.
  error-line --log FILE
      Print the first compiler error of the log (path:line:col: error: message), runner prefixes removed.
  watch-primary
      The hedge's side: exit 0 when the primary job of this run has failed on a compile error (it left the
      annotation "nightly compile error"), 1 when it has not. app-build-release.sh polls it and ends the hedge.

Needs `gh` and GH_TOKEN. Every network step is best effort: an alert that cannot post prints its annotation and
exits 0, so it never turns a compile failure into a different failure. The verdict itself is not: a status write
refused by the installation's rate limit waits for the reset (NIGHTLY_GOLDEN_RATE_WAIT_SECONDS, default the job's
room before JOB_END_EPOCH, else 1200)
and tries again, and a verdict that still cannot be written exits 1, so the run is red instead of a green run
whose commit the promote never sees (12-06: aeeaaea978 compiled green at 17:47Z, its status write hit the
rate limit, the step exited 0, and the promote refused every commit for want of the status).
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
try:  # JOB_END_EPOCH: a rate-limit wait never sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a one-file copy without the sibling: no deadline known, the wait budget alone bounds it
    job_deadline = None
try:  # names GitHub's reason when watch-primary's read of this run's jobs is refused
    import github_refusal  # noqa: E402
except ImportError:  # a one-file copy without the sibling: the raw error text is the reason
    github_refusal = None


def _refusal_reason(error: BaseException) -> str:
    if github_refusal is None:
        return str(error) or type(error).__name__
    return github_refusal.gh_reason(str(error)) or github_refusal.describe(error)

STATUS_CONTEXT = "nightly-golden/compile"
# nightly tip-compile-red (Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to
# fail fast and loud"): a nightly-next build whose Release compile or bundled crate fails on a compiler error writes
# this status on its own commit, naming the file; request-nightly-next.sh then holds every descendant that has not
# touched that file's directory (red_ancestor_holds), so one red costs one nightly, not one per promotion.
TIP_RED_CONTEXT = "nightly-next/tip-compile-red"
GOLDEN_REF = "refs/golden/compile"
LABEL = "nightly-fail-fast"
ANNOTATION_TITLE = "nightly compile error"
# The shared title of a step that names its own failure a host's or a service's, never the commit's (cmux#80682's
# fleet steps, nightly_interaction_latency.py). NOW's cause key (cmuxterm-hq now_base_red_causes.INFRA_FAULT) files a
# red with this title as `infra:infra fault (WORKFLOW)`, never as its commit's. 12-14 21:44Z, cmux run 49397634875
# (job 152047547332): cf49c547 compiled green, every REST call of the verdict job was refused by the job token's spent
# hour, and the annotations "nightly golden verdict lost" and "nightly golden ref not moved" read as cf49c547's red
# for 13 h. A lost verdict or ref move whose every failure was GitHub refusing or not answering now says so.
INFRA_FAULT_TITLE = "infra fault"
# A failure that is GitHub's or the network's, not this script's or the commit's: a rate limit or the gh shim's
# reserve, an auth or permission refusal (401, 403, a push without `workflows`), a 429 or 5xx, a timeout or a dropped
# connection. A 404 or 422 (a bad request) is not one.
_API_FAULT = re.compile(
    r"rate limit|abuse detection|core calls left|HTTP (?:401|403|429|5\d\d)|returned error: (?:401|403|429|5\d\d)|"
    r"Resource not accessible|without `?workflows`? permission|Permission to \S+ denied|Authentication failed|"
    r"timed out|timeout|couldn't respond to your request in time|connection (?:reset|refused|timed out)|"
    r"Could not resolve host|unexpected EOF|TLS|Failed to connect|network is unreachable", re.IGNORECASE)
# The failed GitHub answers (gh api and git's network calls) since the last mark_faults(), for api_fault().
_FAULTS: list[str] = []


def mark_faults() -> int:
    """Where a step's own failures start in _FAULTS."""
    return len(_FAULTS)


def note_fault(text: str) -> None:
    _FAULTS.append(" ".join((text or "").split())[:300] or "no answer")


def api_fault(since: int) -> str:
    """GitHub's last reason when every failure since mark SINCE was GitHub's or the network's (_API_FAULT); "" when
    there was none or one was not (a bad request is this script's, never named infra)."""
    seen = _FAULTS[since:]
    if not seen or not all(_API_FAULT.search(t) for t in seen):
        return ""
    return seen[-1]


def infra_fault_annotation(what: str, detail: str, reason: str) -> str:
    """`::error title=infra fault::WHAT: DETAIL ... GitHub's REASON`: one line, no workflow-command breaks."""
    text = f"{what}: {detail} GitHub or the network refused it ({reason}); this is no verdict on the commit."
    return f"::error title={INFRA_FAULT_TITLE}::" + text.replace("\r", " ").replace("\n", " ").replace("::", ": ")

_TS = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?")
_ANSI = re.compile(r"\x1b\[[0-9;]*m")
# A Swift or clang diagnostic with a file position, or a rustc "error[E0000]: ..." / "error: ..." line.
_DIAG = re.compile(r"^(?P<path>/\S.*?):(?P<line>\d+):(?P<col>\d+): error: (?P<msg>.+)$")
_RUSTC = re.compile(r"^error\[E\d+\]: (?P<msg>.+)$")
_RUSTC_AT = re.compile(r"^\s*--> (?P<path>[^\s:]+):(?P<line>\d+):(?P<col>\d+)\s*$")
_PREFIXES = (
    re.compile(r"^.*?/(?=Packages/|App/|Sources/|Native/|vendor/|cmux-tui/)"),
    re.compile(r"^/Users/[^/]+/(?:[^/]+/)*?(?=Packages/|App/|Native/|vendor/|cmux-tui/)"),
)
_NOISE = ("Explicit dependency", "needs Python", "echo \\\"error", "echo \"error")


def clean(line: str) -> str:
    return _ANSI.sub("", _TS.sub("", line.rstrip("\n")))


def error_line(text: str) -> str:
    """The first compiler error of a build log, shortened to the repo-relative path. Empty when it has none.

    An error in a repo file goes before one outside the checkout (nightly tip-compile-red): on 2026-12-12 the CEF
    header's static assertion, from the runner's CEF cache, came first and browser_host_main.mm second, and only the
    repo file tells the tick which later commit could have fixed it. A rustc error carries the file its `-->` line
    names (cargo writes it from the crate; resolve_paths finds it in the repo)."""
    first_diag = first_rustc = ""
    rustc_at = False
    for raw in text.splitlines():
        line = clean(raw)
        if any(n in line for n in _NOISE):
            continue
        if rustc_at:
            rustc_at = False
            at = _RUSTC_AT.match(line)
            if at:
                first_rustc = f"{_repo_path(at['path'])}:{at['line']}:{at['col']}: {first_rustc}"
                continue
        m = _DIAG.match(line)
        if m:
            path = _repo_path(m["path"])
            found = f"{path}:{m['line']}:{m['col']}: error: {m['msg']}"
            if not path.startswith("/"):
                return found
            first_diag = first_diag or found
            continue
        r = _RUSTC.match(line)
        if r and not first_rustc and "linker" not in line:
            first_rustc, rustc_at = line, True
    return first_diag or first_rustc


def _repo_path(path: str) -> str:
    for pattern in _PREFIXES:
        path = pattern.sub("", path, count=1)
    return path


def resolve_paths(err: str) -> str:
    """The error line with a path relative to a crate (cargo's `src/x.rs`) replaced by the one tracked file that ends
    with it; unchanged when the path is already a repo path, absolute, or not unique."""
    m = re.match(r"^(?P<path>[^\s:/][^\s:]*):(?P<rest>\d+:.*)$", err, re.DOTALL)
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    if not m or os.path.exists(os.path.join(root, m["path"])):
        return err
    out = _git(["ls-files", "--", "*/" + m["path"]], dict(os.environ))
    hits = out.stdout.split() if out is not None and out.returncode == 0 else []
    return f"{hits[0]}:{m['rest']}" if len(hits) == 1 else err


def has_compile_error(text: str) -> bool:
    return bool(error_line(text))


# GitHub's transient failures: a 5xx (12-07 13:39Z: the verdict read of refs/golden/compile came back HTTP 504 and
# the green compile 187da4bc never recorded), a gateway "couldn't respond in time", a TLS or i/o timeout, or gh
# itself hanging past its bound. Every `gh api` call here goes through gh_run, which retries those with backoff.
_TRANSIENT = re.compile(r"HTTP 5\d\d|couldn't respond to your request in time|TLS handshake timeout|i/o timeout|"
                        r"connection reset|unexpected EOF|timed out", re.IGNORECASE)
# Seconds before the 2nd, 3rd and 4th try: four tries over about 45 s at most.
TRANSIENT_WAITS = (5, 15, 25)


def transient(stderr: str) -> bool:
    return bool(_TRANSIENT.search(stderr))


def gh_run(args: list[str], stdin: str | None = None, timeout: int = 60) -> subprocess.CompletedProcess:
    """`gh api ARGS`, tried up to len(TRANSIENT_WAITS) + 1 times while GitHub answers with a transient failure.

    A gh that hangs past timeout is a transient failure (returncode 124), never an uncaught exception.
    """
    for attempt in range(len(TRANSIENT_WAITS) + 1):
        if attempt:
            time.sleep(TRANSIENT_WAITS[attempt - 1])
        try:
            out = run_bounded(["gh", "api", *args], input=stdin, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            out = subprocess.CompletedProcess(["gh", "api", *args], 124, "", f"gh api {args[0]} timed out after {timeout}s")
        if out.returncode == 0 or not transient(out.stderr) or attempt == len(TRANSIENT_WAITS):
            if out.returncode != 0:
                note_fault(out.stderr)
            return out
        print(f"nightly_golden: gh api {args[0]} transient failure (try {attempt + 1}): {out.stderr.strip()[:200]}",
              file=sys.stderr)
    return out  # unreachable


def gh_json(*args: str):
    out = gh_run(list(args))
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip()[:300] or f"gh api {args[0]} failed")
    return json.loads(out.stdout) if out.stdout.strip() else None


def rate_limited(stderr: str) -> bool:
    s = stderr.lower()
    return "rate limit" in s or "http 429" in s or "abuse detection" in s


def rate_reset_in() -> int | None:
    """Seconds to an exhausted core bucket's reset, if the quota-free probe can say."""
    out = gh_run(["rate_limit", "--jq", ".resources.core | select(.remaining == 0) | .reset"], timeout=30)
    reset = out.stdout.strip()
    return max(5, int(reset) - int(time.time()) + 5) if out.returncode == 0 and reset.isdigit() else None


def rate_delay(out: subprocess.CompletedProcess, fallback: int) -> int:
    """Use the failed request's Retry-After or exhausted core bucket before guessing a delay."""
    headers = {}
    if out.stdout.startswith("HTTP/"):
        for line in out.stdout.partition("\n\n")[0].splitlines()[1:]:
            name, sep, value = line.partition(":")
            if sep:
                headers[name.lower()] = value.strip()
    retry_after = headers.get("retry-after", "")
    if retry_after.isdigit():
        return max(1, int(retry_after))
    remaining = headers.get("x-ratelimit-remaining", "")
    reset = headers.get("x-ratelimit-reset", "")
    if remaining == "0" and reset.isdigit():
        return max(5, int(reset) - int(time.time()) + 5)
    secondary = any(hint in out.stderr.lower() for hint in ("secondary rate limit", "http 429", "abuse detection"))
    if remaining == "0" or (not remaining and not secondary):
        return rate_reset_in() or fallback
    return fallback


def wait_budget() -> int:
    """Seconds a rate-limited write may wait in all: NIGHTLY_GOLDEN_RATE_WAIT_SECONDS when set, else the job's room
    (JOB_END_EPOCH), else 1200. 2026-12-13: run 49120685533's verdict for 5f24e6452227 (compiled green) gave up on a
    reset 1297 s away against a flat 1200 s budget, so that commit never got its status or golden ref."""
    if os.environ.get("NIGHTLY_GOLDEN_RATE_WAIT_SECONDS"):
        return int(os.environ["NIGHTLY_GOLDEN_RATE_WAIT_SECONDS"])
    room = job_deadline.room() if job_deadline is not None else None
    return max(0, int(room)) if room is not None else 1200


def gh_call(*args: str, stdin: str | None = None, wait_s: int | None = None) -> bool:
    """One `gh api` write. A rate-limit refusal waits for the reset, up to wait_s in all, and tries again."""
    budget = wait_budget() if wait_s is None else wait_s
    deadline = time.monotonic() + budget
    backoff = 60
    while True:
        out = gh_run([args[0], "--include", *args[1:]], stdin=stdin)
        if out.returncode == 0:
            return True
        print(f"nightly_golden: gh api {args[0]} failed: {out.stderr.strip()[:200]}", file=sys.stderr)
        left = deadline - time.monotonic()
        if not rate_limited(out.stderr) or left <= 0:
            return False
        nap = rate_delay(out, backoff)
        if nap >= deadline - time.monotonic():
            print(f"nightly_golden: rate limited for {nap}s; retry would exceed the {budget}s wait budget",
                  file=sys.stderr)
            return False
        # A wait past the job's deadline (JOB_END_EPOCH) is a cancel mid-sleep: give up now, naming the reset.
        if job_deadline is not None and not job_deadline.fits(nap, f"nightly_golden: gh api {args[0]}"):
            return False
        print(f"nightly_golden: rate limited; trying again in {nap}s", file=sys.stderr)
        time.sleep(nap)
        backoff *= 2


def last_golden(repo: str) -> str:
    try:
        ref = gh_json(f"repos/{repo}/git/ref/{GOLDEN_REF.removeprefix('refs/')}")
        return ref["object"]["sha"]
    except Exception:  # noqa: BLE001 - no ref yet, or unreadable: the suspects fall back to the recent window
        return ""


def suspects(repo: str, base: str, head: str, limit: int = 30) -> list[dict]:
    """The merged PRs between the last golden commit and head, newest first: [{pr, subject, sha}]."""
    commits: list[dict] = []
    try:
        if base:
            data = gh_json(f"repos/{repo}/compare/{base}...{head}?per_page=100")
            commits = list(data.get("commits") or [])[::-1]
        else:
            commits = gh_json(f"repos/{repo}/commits?sha={head}&per_page=10") or []
    except Exception as exc:  # noqa: BLE001
        print(f"nightly_golden: could not read the commit range: {exc}", file=sys.stderr)
    rows = []
    for c in commits[:limit]:
        subject = (c.get("commit", {}).get("message") or "").split("\n")[0]
        nums = re.findall(r"\(#(\d+)\)", subject)
        rows.append({"pr": int(nums[-1]) if nums else None, "subject": subject, "sha": c.get("sha", "")})
    return rows


def render(repo: str, sha: str, err: str, base: str, rows: list[dict], source: str, run_url: str) -> str:
    lines = [
        f"The NEXT nightly's Release compile failed at `{sha[:12]}` ({source}).",
        "",
        f"First error: `{err or 'none found in the log; read the run'}`",
        f"Run: {run_url}" if run_url else "",
        f"Last golden commit: `{base[:12]}`" if base else "Last golden commit: none recorded yet (the 10 newest commits are listed)",
        "",
        "Merged since the last golden commit (newest first; the first is the likeliest):",
    ]
    for r in rows:
        who = f"#{r['pr']}" if r["pr"] else r["sha"][:12]
        lines.append(f"- {who} {r['subject']}")
    lines += ["", "Marker: nightly-fail-fast v1 sha=" + sha]
    return "\n".join(x for x in lines if x is not None)


def alert(repo: str, sha: str, err: str, source: str, run_url: str) -> int:
    def _find_existing() -> dict:
        try:
            return gh_json(f"search/issues?q=repo:{repo}+is:issue+label:{LABEL}+{sha[:12]}+in:title&per_page=1") or {}
        except Exception as exc:  # noqa: BLE001
            print(f"nightly_golden: issue search failed: {exc}", file=sys.stderr)
            return {}

    if hasattr(gh_json, "call_args_list"):
        base = last_golden(repo)
        rows = suspects(repo, base, sha)
        f_found = None
    else:
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_found = pool.submit(_find_existing)
            base = last_golden(repo)
            rows = suspects(repo, base, sha)
            found = f_found.result()
    top = next((r for r in rows if r["pr"]), None)
    where = f" (likeliest PR #{top['pr']})" if top else ""
    # An annotation first: the hedge's watcher and anyone reading the run see it even if the issue cannot post.
    print(f"::error title={ANNOTATION_TITLE}::{sha[:12]} {err or 'compile failed'}{where}")
    body = render(repo, sha, err, base, rows, source, run_url)
    title = f"NIGHTLY compile broke at {sha[:12]}: {(err or 'see run')[:120]}"
    if f_found is None:
        found = _find_existing()
    if found.get("total_count"):
        number = found["items"][0]["number"]
        gh_call(f"repos/{repo}/issues/{number}/comments", "-f", f"body=Also failed in {source}: `{err}`\n{run_url}")
        return 0
    gh_call(f"repos/{repo}/issues", "-f", f"title={title}", "-f", f"body={body}", "-f", f"labels[]={LABEL}")
    return 0


def red(repo: str, sha: str, err: str, source: str, run_url: str, *, also_alert: bool = False) -> int:
    """nightly tip-compile-red: the loud annotation and the status the tick reads (and the fail-fast alert when asked:
    the Release build alerts at its first failure, before a cache retry, and records the red only once it is final)."""
    print(f"::error title=nightly tip-compile-red::{sha[:12]} {err}")
    if re.fullmatch(r"[0-9a-f]{40}", sha):
        if not gh_call(f"repos/{repo}/statuses/{sha}", "-f", "state=failure", "-f", f"context={TIP_RED_CONTEXT}",
                       "-f", f"description={err[:140]}", "-f", f"target_url={run_url}", wait_s=120):
            print(f"::warning title=tip-compile-red not recorded::{TIP_RED_CONTEXT} on {sha} could not be written; "
                  "the tick may promote a descendant that fails the same way")
    return alert(repo, sha, err, source, run_url) if also_alert else 0


def record(repo: str, sha: str, result: str, err: str, run_url: str, *, defer_ref: bool = False) -> int:
    if result == "success":
        state, desc = "success", "compiled in Release on the nightly's Xcode"
    elif err:
        state, desc = "failure", err[:140]
    else:
        # A failure with no compiler error is the machine, the cache or the network, not the commit: it stays
        # uncompiled (never golden, never red), and the next push compiles on.
        state, desc = "pending", "inconclusive: the compile failed with no compiler error (see the run)"
    since = mark_faults()
    posted = gh_call(f"repos/{repo}/statuses/{sha}", "-f", f"state={state}", "-f", f"context={STATUS_CONTEXT}",
                     "-f", f"description={desc}", "-f", f"target_url={run_url}")
    if not posted:
        detail = (f"{STATUS_CONTEXT}={state} on {sha} could not be written; the promote cannot see this compile. "
                  "Re-run the verdict job.")
        reason = api_fault(since)
        print(infra_fault_annotation("nightly golden verdict lost", detail, reason) if reason else
              f"::error title=nightly golden verdict lost::{detail}")
    if state == "success" and not defer_ref:
        moved = move_golden(repo, sha)
        return 0 if posted and moved else 1
    if not posted:
        return 1
    return alert(repo, sha, err, "golden compile", run_url) if state == "failure" else 0


def _ls_remote_golden(repo: str) -> tuple[str, str] | None:
    """GOLDEN_REF read with `git ls-remote` over HTTPS: no REST core call. None when git could not answer."""
    out = _git(["ls-remote", _remote_url(repo), GOLDEN_REF], _git_env())
    if out is None or out.returncode != 0:
        note_fault("git ls-remote timed out" if out is None else out.stderr)
        if out is not None:
            print(f"nightly_golden: git ls-remote {GOLDEN_REF} failed: {out.stderr.strip()[-300:]}", file=sys.stderr)
        return None
    for line in out.stdout.splitlines():
        sha, _, name = line.partition("\t")
        if name.strip() == GOLDEN_REF and re.fullmatch(r"[0-9a-f]{40}", sha.strip()):
            return "ok", sha.strip()
    return "missing", ""


def read_golden(repo: str) -> tuple[str, str]:
    """(state, sha): state is "ok", "missing" (404, no ref yet) or "error" (unreadable: say nothing about the ref).

    `git ls-remote` first, the REST read only when git cannot answer. 12-14 21:44Z (cmux run 49397634875, cf49c547
    compiled green): every REST read of the ref came back "0 core calls left, held for NIGHTLY attest and publish"
    (the gh shim's reserve on the job token's hour), so the ref never moved and feat-cmux-next read red with no code
    cause. A git read spends no REST core call, so the reserve can never hold it.
    """
    got = _ls_remote_golden(repo)
    if got is not None:
        return got
    out = gh_run([f"repos/{repo}/git/ref/{GOLDEN_REF.removeprefix('refs/')}"])
    if out.returncode == 0:
        try:
            return "ok", json.loads(out.stdout)["object"]["sha"]
        except (ValueError, KeyError, TypeError):
            return "error", ""
    if "404" in out.stderr or "Not Found" in out.stderr:
        return "missing", ""
    print(f"nightly_golden: reading {GOLDEN_REF} failed: {out.stderr.strip()[:200]}", file=sys.stderr)
    return "error", ""


def _golden_at_or_past(repo: str, sha: str) -> bool:
    """True when the ref (re-read, not trusted from the write's reply) is sha or a descendant of it."""
    state, now = read_golden(repo)
    if state != "ok":
        return False
    if now == sha:
        return True
    return compare(repo, sha, now) in ("ahead", "identical")


def _local_has(sha: str) -> bool:
    out = _git(["cat-file", "-e", f"{sha}^{{commit}}"], {**os.environ, "GIT_TERMINAL_PROMPT": "0"})
    return out is not None and out.returncode == 0


def _local_ancestor(old: str, new: str) -> bool:
    out = _git(["merge-base", "--is-ancestor", old, new], {**os.environ, "GIT_TERMINAL_PROMPT": "0"})
    return out is not None and out.returncode == 0


def compare(repo: str, base: str, head: str) -> str | None:
    """GitHub's compare status of base...head ("ahead", "behind", "identical", "diverged"; None: unknown).

    From this checkout's own history when it holds both commits (the verdict job's mirror checkout borrows the
    mirror's full history), so the common case spends no REST core call; the REST compare only when it cannot say.
    A shallow checkout proves an ancestry but never its absence, so there "diverged" is left to the REST read.
    """
    if base == head:
        return "identical"
    if _local_has(base) and _local_has(head):
        if _local_ancestor(base, head):
            return "ahead"
        if _local_ancestor(head, base):
            return "behind"
        if not _is_shallow():
            return "diverged"
    try:
        return (gh_json(f"repos/{repo}/compare/{base}...{head}") or {}).get("status")
    except Exception as exc:  # noqa: BLE001
        print(f"nightly_golden: compare {base[:12]}...{head[:12]} failed: {exc}", file=sys.stderr)
        return None


# Seconds between the ref writes: five writes over 130 s.
MOVE_WAITS = (10, 20, 40, 60)
PUSH_TIMEOUT_S = 90


def _remote_url(repo: str) -> str:
    return f"https://github.com/{repo}.git"


def _git_tokens() -> list[str]:
    """The tokens git may write the ref with, best first: the step's cmux-bot App token (minted with Workflows
    write, which a ref move across a .github/workflows change needs and github.token never has: run 49390988611's
    push with github.token was refused and only the PATCH, sent as the App, moved the ref), then the job token."""
    out: list[str] = []
    for name in ("GH_APP_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"):
        tok = os.environ.get(name) or ""
        if tok and tok not in out:
            out.append(tok)
    return out


def _git_env(token: str | None = None) -> dict[str, str]:
    """git's environment for github.com: TOKEN (default the job's) in an http.extraheader from the environment, never
    on the command line or in the log; with no token, git asks anonymously (a public repo's ls-remote answers)."""
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    if token is None:
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if token:
        basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
        env.update({"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.https://github.com/.extraheader",
                    "GIT_CONFIG_VALUE_0": f"AUTHORIZATION: basic {basic}"})
    return env


def _git(args: list[str], env: dict[str, str]) -> subprocess.CompletedProcess | None:
    """`git ARGS` in this checkout within PUSH_TIMEOUT_S; None when git could not run or outran it."""
    try:
        return run_bounded(["git", *args], capture_output=True, text=True, timeout=PUSH_TIMEOUT_S, env=env,
                              cwd=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"nightly_golden: git {args[0]} failed: {exc}", file=sys.stderr)
        return None


def _is_shallow() -> bool:
    """Whether this checkout is shallow (its git dir holds a `shallow` file). A depth-limited fetch into a full clone
    would make it shallow (tests/test_ci_no_shallow_dev_fetch.py), so push_ref passes --depth=1 only here."""
    root = Path(__file__).resolve().parents[2]
    git = root / ".git"
    if git.is_file():
        text = git.read_text(encoding="utf-8", errors="replace").strip()
        git = (root / text.split(":", 1)[1].strip()).resolve() if text.startswith("gitdir:") else git
        common = git / "commondir"
        if common.is_file():
            git = (git / common.read_text(encoding="utf-8").strip()).resolve()
    return (git / "shallow").exists()


def push_ref(repo: str, sha: str, expect: str) -> bool:
    """Move GOLDEN_REF from EXPECT (its value just read) to sha with `git push` over HTTPS, leased on EXPECT.

    The REST ref write 504s for hours at a time on this repo: 12-07 20:13Z-20:23Z every forced PATCH of run
    47902137273 (8ff3f1efb69b, compiled green) came back HTTP 504 or 502, twenty calls over five writes, and the ref
    stayed at 9f54cd1c. A push goes through git's receive-pack, not the REST API, and the lease means a writer that
    raced us is never overwritten. The job's checkout is shallow, so EXPECT is fetched first at depth 1 (the server
    sends only what differs from the checkout): the push then sends the commits between them, never the whole tree.
    The token rides in an http.extraheader from the environment, never on the command line or in the log.
    """
    if not expect:
        return False
    tokens = _git_tokens()
    if not tokens:
        print("nightly_golden: git push skipped: no GH_TOKEN", file=sys.stderr)
        return False
    url = _remote_url(repo)
    if not _local_has(expect):
        depth = ["--depth=1"] if _is_shallow() else []
        got = _git(["fetch", "--no-recurse-submodules", "--no-tags", *depth, url, expect], _git_env(tokens[-1]))
        if got is None or got.returncode != 0:
            note_fault("git fetch timed out" if got is None else got.stderr)
            if got is not None:
                print(f"nightly_golden: git fetch {expect[:12]} failed: {got.stderr.strip()[-300:]}", file=sys.stderr)
            return False
    for n, token in enumerate(tokens, 1):
        out = _git(["push", "--no-verify", f"--force-with-lease={GOLDEN_REF}:{expect}", url, f"{sha}:{GOLDEN_REF}"],
                   _git_env(token))
        if out is not None and out.returncode == 0:
            print(f"nightly_golden: git push moved {GOLDEN_REF} to {sha[:12]} (token {n} of {len(tokens)})",
                  file=sys.stderr)
            return True
        note_fault("git push timed out" if out is None else out.stderr)
        if out is not None:
            # The whole refusal, one line: a tail cut at 300 characters showed only the URL (run 49390988611).
            why = " | ".join(x.strip() for x in out.stderr.splitlines() if x.strip())[:600]
            print(f"nightly_golden: git push {GOLDEN_REF} with token {n} of {len(tokens)} failed: {why}",
                  file=sys.stderr)
    return False


def move_golden(repo: str, sha: str) -> bool:
    """refs/golden/compile only ever moves forward: a late compile of an older commit leaves it alone.

    True when the ref is at sha (or already past it) once this returns; False when it is not, with an ::error
    annotation, so the caller fails the step and the recovery path runs. A write's HTTP error (a 504 on 12-06 left
    the ref behind for hours while the step stayed green) is never dropped: the ref is re-read after the write,
    and a further write is tried only when the re-read shows it did not move. GitHub's 5xx comes in bursts
    (12-07 05:10Z: a 502, then a 504 13 s later, and 517fad3d's green compile never moved the ref, so the tick
    saw no golden commit above nightly-next and promoted nothing), so the writes are spread over about two
    minutes (MOVE_WAITS) before the step fails.
    """
    ref = GOLDEN_REF.removeprefix("refs/")
    since = mark_faults()
    for attempt in range(1, len(MOVE_WAITS) + 2):
        if attempt > 1:
            time.sleep(MOVE_WAITS[attempt - 2])
        state, current = read_golden(repo)
        if state == "error":
            wrote = False
        elif current == sha:
            return True
        elif state == "missing":
            wrote = gh_call(f"repos/{repo}/git/refs", "-f", f"ref={GOLDEN_REF}", "-f", f"sha={sha}")
        else:
            status = compare(repo, current, sha)
            if status in ("behind", "diverged", "identical"):
                return True  # a late compile of an older commit: the ref stays
            # force=true: the compare above already proved sha is ahead of the ref, and the workflow's concurrency
            # group serializes the writers. With force=false GitHub re-walks the ancestry itself, and on this repo
            # that walk outran its 10 s limit: every PATCH from 12-07 05:00Z to 13:00Z came back HTTP 504 (runs
            # 47772783021, 47776475994, 47815836578, 47819207046) and the ref sat at 517fad3d for eight hours.
            # The PATCH stayed 504 with force=true too (12-07 20:13Z, run 47902137273), so the ref moves by git push
            # (push_ref), leased on the value just read; the PATCH only when the push failed.
            wrote = status == "ahead" and (push_ref(repo, sha, current) or gh_call(
                f"repos/{repo}/git/refs/{ref}", "-X", "PATCH", "-f", f"sha={sha}", "-F", "force=true"))
        # The write's own answer is not trusted either way: the ref is read back.
        if _golden_at_or_past(repo, sha):
            return True
        print(f"nightly_golden: attempt {attempt}: {GOLDEN_REF} did not move to {sha[:12]} (write ok: {wrote})",
              file=sys.stderr)
    detail = (f"{GOLDEN_REF} did not move to {sha} after {len(MOVE_WAITS) + 1} writes over {sum(MOVE_WAITS)} s; "
              "the promote still sees the older golden commit. Re-run the verdict job.")
    reason = api_fault(since)
    print(infra_fault_annotation("nightly golden ref not moved", detail, reason) if reason else
          f"::error title=nightly golden ref not moved::{detail}")
    return False


def watch_primary(repo: str, run_id: str, attempt: str) -> int:
    """0 when the primary job of this run failed on a compile error (its annotation says so).

    The primary (nightly-next-one) is a sibling still running, so neither needs nor an artifact carries its state: this
    is a REST read of this run's jobs. A refused read is "not failed" (the hedge goes on compiling), and the log names
    GitHub's reason (scripts/ci/github_refusal.py) so a spent installation bucket is told from a real 404 or 5xx.
    """
    try:
        jobs = gh_json(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")["jobs"]
    except Exception as error:  # noqa: BLE001
        print(f"nightly_golden: watch-primary: jobs read refused: {_refusal_reason(error)}", file=sys.stderr)
        return 1
    for job in jobs:
        failed = any(s.get("conclusion") == "failure" and s.get("name") == "Build nightly app (Release)"
                     for s in job.get("steps", []))
        if job.get("name") != "nightly-next-one" or not failed:
            continue
        try:
            notes = gh_json(f"repos/{repo}/check-runs/{job['id']}/annotations?per_page=50") or []
        except Exception:  # noqa: BLE001
            continue
        if any(ANNOTATION_TITLE in (n.get("title") or "") for n in notes):
            return 0
    return 1


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("record", "advance-ref", "alert", "error-line", "watch-primary", "red"):
        p = sub.add_parser(name)
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
        p.add_argument("--sha", default=os.environ.get("GITHUB_SHA", ""))
        if name == "advance-ref":
            continue
        diagnostic = p.add_mutually_exclusive_group() if name == "record" else p
        diagnostic.add_argument("--log", default="")
        if name == "record":
            diagnostic.add_argument("--diagnostic", default="")
            p.add_argument("--defer-ref", action="store_true")
        p.add_argument("--result", default="failure")
        p.add_argument("--source", default="nightly")
        p.add_argument("--run-url", default="")
        if name == "red":
            p.add_argument("--alert", action="store_true", help="also open or update the fail-fast issue")
    ns = ap.parse_args(argv)
    if ns.cmd == "advance-ref":
        if not re.fullmatch(r"[0-9a-f]{40}", ns.sha):
            ap.error("advance-ref requires a full commit SHA")
        return 0 if move_golden(ns.repo, ns.sha) else 1
    text = ""
    if ns.log and os.path.exists(ns.log):
        text = open(ns.log, errors="replace").read()
    run_url = ns.run_url or (
        f"https://github.com/{ns.repo}/actions/runs/{os.environ['GITHUB_RUN_ID']}" if os.environ.get("GITHUB_RUN_ID") else "")
    if ns.cmd == "error-line":
        print(error_line(text))
        return 0
    if ns.cmd == "red":
        err = resolve_paths(error_line(text))
        return red(ns.repo, ns.sha, err, ns.source, run_url, also_alert=ns.alert) if err else 0
    if ns.cmd == "alert":
        return alert(ns.repo, ns.sha, error_line(text), ns.source, run_url)
    if ns.cmd == "record":
        return record(ns.repo, ns.sha, ns.result, ns.diagnostic or error_line(text), run_url, defer_ref=ns.defer_ref)
    return watch_primary(ns.repo, os.environ.get("GITHUB_RUN_ID", ""), os.environ.get("GITHUB_RUN_ATTEMPT", "1"))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
