#!/usr/bin/env python3
"""Proof records: what a pre-PR verify loop ran on a pull request's exact head, posted on the PR as one comment.

The format is shared by every flow suite: iOS (`cmux ios verify`, scripts/ci/ios_verify.py, suite `ios-flows`) and
the Mac, web and GUI suites that reuse the FlowSuite schema (cmux-next-ios/FlowSuite/README.md). ci/proof-record/
README.md describes it and ci/proof-record/schema.json is its JSON Schema; this module is the one reader and writer.

A record is a JSON object (version 1):

  kind "cmux-proof-record", version 1, suite (ios-flows | mac-flows | web-flows | gui-flows | math-proof), repo, pr, head_sha
  (the commit the runs built, the PR's head when it was posted), base_ref, base_sha (the base commit under the head),
  selection (the suite's selector output: flows and the tests behind them), runs ([{name, step, args, result,
  seconds}]; no worker: PR text names no fleet host), captures ([{name, sha256, verdict, diff_ratio}] against baseline), baseline ({source, sha,
  pr, step} or null), video, verdict ("pass" | "fail"), timing ({pushed_at, proof_at, push_to_proof_s}), tool.

On the PR it is one comment whose first line is the marker `<!-- cmux-proof-record SUITE HEAD_SHA -->` and whose body
holds the record in a ```json fence. A gate reads the PR's comments (`find`), takes the newest record of its suite
whose head_sha is the PR's current head, and trusts it only when the comment's author may write to the repository
(author_association OWNER, MEMBER or COLLABORATOR, or a bot this repository runs).

    python3 -I scripts/ci/proof_record.py gate --suite ios-flows   (env REPO, PR, SHA, GH_TOKEN: prints the state)
    python3 -I scripts/ci/proof_record.py validate FILE
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextvars
import fnmatch
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable, Iterable, TypeVar

T = TypeVar("T")

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate_read  # noqa: E402
import gh_http  # noqa: E402

KIND = "cmux-proof-record"
VERSION = 1
SUITES = ("ios-flows", "mac-flows", "web-flows", "gui-flows", "math-proof")
VERDICTS = ("pass", "fail")
RUN_RESULTS = ("pass", "fail", "error", "skipped")
CAPTURE_VERDICTS = ("same", "changed", "new", "missing", "unbaselined")
TRUSTED_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
MARKER = re.compile(r"<!-- cmux-proof-record (?P<suite>[a-z-]+) (?P<sha>[0-9a-f]{40}) -->")
FENCE = re.compile(r"```json\n(?P<body>\{.*?\})\n```", re.S)
REQUIRED = ("kind", "version", "suite", "repo", "pr", "head_sha", "selection", "runs", "verdict", "timing", "tool")


def problems(record: object) -> list[str]:
    """What makes RECORD not a valid version-1 record (empty when it is one)."""
    if not isinstance(record, dict):
        return ["not a JSON object"]
    out = [f"missing {k}" for k in REQUIRED if k not in record]
    if record.get("kind") != KIND:
        out.append(f"kind is not {KIND}")
    if record.get("version") != VERSION:
        out.append(f"version is not {VERSION}")
    if record.get("suite") not in SUITES:
        out.append(f"suite is not one of {', '.join(SUITES)}")
    if not re.fullmatch(r"[0-9a-f]{40}", str(record.get("head_sha", ""))):
        out.append("head_sha is not a full commit id")
    if record.get("verdict") not in VERDICTS:
        out.append("verdict is not pass or fail")
    runs = record.get("runs")
    if not isinstance(runs, list):
        out.append("runs is not a list")
    else:
        for i, r in enumerate(runs):
            if not isinstance(r, dict) or r.get("result") not in RUN_RESULTS or not r.get("name"):
                out.append(f"runs[{i}] needs a name and a result ({', '.join(RUN_RESULTS)})")
        if record.get("verdict") == "pass" and any(isinstance(r, dict) and r.get("result") in ("fail", "error")
                                                   for r in runs):
            out.append("verdict is pass but a run failed")
        if record.get("verdict") == "pass" and not runs:
            out.append("verdict is pass with no run")
    for i, c in enumerate(record.get("captures") or []):
        if not isinstance(c, dict) or c.get("verdict") not in CAPTURE_VERDICTS:
            out.append(f"captures[{i}] verdict is not one of {', '.join(CAPTURE_VERDICTS)}")
    return out


# A gh call worth trying again: one that died of a signal (SIGPIPE, -13: the gh shim's hub socket closed under it,
# before gh ran) or answered a transient error. A real refusal (no such PR, no permission) is not.
GH_TRANSIENT = re.compile(r"HTTP 5\d\d|HTTP 429|timed? ?out|connection (reset|refused)|unexpected EOF|TLS handshake|"
                          r"temporar|secondary rate limit|broken pipe|no such host|i/o timeout", re.I)


def gh_transient(rc: int, stderr: str) -> bool:
    return rc < 0 or rc in (141, 143) or bool(GH_TRANSIENT.search(stderr or ""))


def gh_run(cmd: list[str], tries: int = 4, backoff_s: float = 5.0, **kw) -> subprocess.CompletedProcess:
    """CMD (a gh call) run with capture, tried again while it fails transiently; the last answer is returned."""
    for i in range(tries):
        p = subprocess.run(cmd, capture_output=True, text=True, **kw)
        if not p.returncode or i + 1 == tries or not gh_transient(p.returncode, p.stderr):
            return p
        print(f"{' '.join(cmd[:3])} failed ({p.returncode}): {p.stderr.strip()[-200:]}; trying again "
              f"({i + 2}/{tries})", file=sys.stderr, flush=True)
        time.sleep(backoff_s * (i + 1))
    return p


# The longest comment render returns: the lane-gh broker refuses a body past 32768, GitHub one past 65536.
COMMENT_BUDGET = 32000
SUMMARY_KEEP_MIN = 2000
SUMMARY_TRUNCATED = "\n\n...(summary truncated to fit comment budget)"


def _cap_str(value: object, limit: int) -> object:
    if isinstance(value, str) and len(value) > limit:
        return value[:limit - 3] + "..."
    return value


def _truncate_summary(summary: str, max_len: int) -> str:
    """Trim SUMMARY to at most MAX_LEN characters on a line boundary when possible, closing any open code fence."""
    if len(summary) <= max_len:
        return summary
    if max_len <= 0:
        return ""
    marker = SUMMARY_TRUNCATED if max_len >= len(SUMMARY_TRUNCATED) + 16 else "..."
    if max_len < len(marker):
        return ""
    close = "\n```"
    budget = max_len - len(marker) - len(close)
    if budget <= 0:
        return marker.lstrip("\n")[:max_len]
    head = summary[:budget]
    nl = head.rfind("\n")
    if nl > 0:
        head = head[:nl]
    head = head.rstrip()
    in_fence = sum(1 for ln in head.splitlines() if ln.lstrip().startswith("```")) % 2 == 1
    return head + (close if in_fence else "") + marker


def _short_captures(record: dict) -> dict:
    return {**record, "captures": [{**c, "sha256": c["sha256"][:12]} if isinstance(c, dict) and
                                   isinstance(c.get("sha256"), str) else c for c in record.get("captures") or []]}


def _trim_verbose_fields(record: dict) -> dict:
    """Drop redundant selector/arg lists and cap oversized notes while keeping every gate-relevant field."""
    out = dict(record)
    runs = record.get("runs")
    if isinstance(runs, list):
        trimmed_runs = []
        for r in runs:
            if not isinstance(r, dict):
                trimmed_runs.append(r)
                continue
            nr = {k: v for k, v in r.items() if k != "args"}
            if "name" in nr:
                nr["name"] = _cap_str(nr["name"], 200)
            if "note" in nr:
                nr["note"] = _cap_str(nr["note"], 300)
            if "reason" in nr:
                nr["reason"] = _cap_str(nr["reason"], 300)
            trimmed_runs.append(nr)
        out["runs"] = trimmed_runs
    sel = record.get("selection")
    if isinstance(sel, dict):
        nsel = dict(sel)
        omitted_sel = False
        for key in ("kit", "ui", "swift", "scripts"):
            if isinstance(nsel.get(key), list) and nsel[key]:
                nsel[f"{key}_count"] = len(nsel.pop(key))
                omitted_sel = True
        if omitted_sel:
            nsel["truncated"] = True
        out["selection"] = nsel
    unread = record.get("unread")
    if isinstance(unread, list) and unread:
        trimmed_unread = [
            {k: _cap_str(v, 200) for k, v in u.items()} if isinstance(u, dict) else u
            for u in unread[:10]
        ]
        if len(unread) > 10:
            trimmed_unread.append({"what": f"{len(unread) - 10} more unread entries",
                                   "why": "truncated to fit budget"})
        out["unread"] = trimmed_unread
    vis = record.get("visual")
    if isinstance(vis, dict) and isinstance(vis.get("changed"), list) and len(vis["changed"]) > 20:
        nvis = dict(vis)
        nvis["changed_count"] = len(vis["changed"])
        nvis["changed"] = vis["changed"][:20]
        out["visual"] = nvis
    return out


def _trim_captures_and_skipped(record: dict) -> dict:
    """Drop bulk unchanged captures and excess skipped runs while preserving every failure and unjustified diff."""
    out = dict(record)
    caps = record.get("captures")
    if isinstance(caps, list) and caps:
        kept = [c for c in caps if isinstance(c, dict) and (c.get("unjustified") or c.get("verdict") == "changed")]
        if len(kept) > 100:
            unjust = [c for c in kept if c.get("unjustified")]
            rest_changed = [c for c in kept if not c.get("unjustified")]
            kept = unjust + rest_changed[:max(0, 100 - len(unjust))]
        if len(kept) < len(caps):
            out["captures"] = kept
            out["captures_omitted"] = (record.get("captures_omitted") or 0) + (len(caps) - len(kept))
    runs = record.get("runs")
    if isinstance(runs, list):
        active = [r for r in runs if not (isinstance(r, dict) and r.get("result") == "skipped")]
        skipped = [r for r in runs if isinstance(r, dict) and r.get("result") == "skipped"]
        if len(skipped) > 10:
            omitted = len(skipped) - 10
            out["runs"] = active + skipped[:10] + [
                {"name": f"... ({omitted} more skipped runs omitted)", "result": "skipped"}
            ]
    return out


def _trim_extreme(record: dict) -> dict:
    """Last-resort cap for extreme flow/capture counts so the machine-readable footer still fits COMMENT_BUDGET."""
    out = dict(record)
    sel = record.get("selection")
    if isinstance(sel, dict) and isinstance(sel.get("flows"), list) and len(sel["flows"]) > 100:
        nsel = dict(sel)
        nsel["flows_count"] = len(sel["flows"])
        nsel["flows"] = sel["flows"][:100]
        nsel["truncated"] = True
        out["selection"] = nsel
    caps = record.get("captures")
    if isinstance(caps, list) and len(caps) > 50:
        kept = [c for c in caps if isinstance(c, dict) and c.get("unjustified")][:50]
        out["captures"] = kept
        out["captures_omitted"] = (record.get("captures_omitted") or 0) + (len(caps) - len(kept))
    vis = record.get("visual")
    if isinstance(vis, dict) and isinstance(vis.get("unjustified"), list) and len(vis["unjustified"]) > 50:
        nvis = dict(vis)
        nvis["unjustified_count"] = len(vis["unjustified"])
        nvis["unjustified"] = vis["unjustified"][:50]
        out["visual"] = nvis
    return out


def render(record: dict, summary_md: str = "") -> str:
    """The PR comment for RECORD: the marker, a short human summary, and the record itself."""
    bad = problems(record)
    if bad:
        raise ValueError("not a proof record: " + "; ".join(bad))
    head = f"<!-- {KIND} {record['suite']} {record['head_sha']} -->"
    summary = summary_md.strip()

    def comment(body: str, summ: str = summary) -> str:
        return f"{head}\n{summ}\n\n<details><summary>Proof record</summary>\n\n```json\n{body}\n```\n</details>\n"

    # A comment past COMMENT_BUDGET is refused (the lane-gh broker caps a body at 32768), so the proof never posts
    # and the gate waits forever (cmux#38466: 201 screens rendered 38365; cmux#87970: 47 flows rendered 32071).
    # Try progressively tighter forms while keeping the machine-readable JSON footer intact and valid.
    short = _short_captures(record)
    compact = json.dumps(record, separators=(",", ":"), sort_keys=True)
    short_json = json.dumps(short, separators=(",", ":"), sort_keys=True)
    initial_forms = (json.dumps(record, indent=1, sort_keys=True), compact, short_json)
    for form in initial_forms:
        out = comment(form)
        if len(out) <= COMMENT_BUDGET:
            return out

    trimmed = _trim_verbose_fields(short)
    lean = _trim_captures_and_skipped(trimmed)
    extreme = _trim_extreme(lean)
    fallback_forms = (
        compact,
        short_json,
        json.dumps(trimmed, separators=(",", ":"), sort_keys=True),
        json.dumps(lean, separators=(",", ":"), sort_keys=True),
        json.dumps(extreme, separators=(",", ":"), sort_keys=True),
    )
    min_summary = min(len(summary), SUMMARY_KEEP_MIN)
    for form in fallback_forms:
        out = comment(form)
        if len(out) <= COMMENT_BUDGET:
            return out
        room = COMMENT_BUDGET - len(comment(form, ""))
        if room >= min_summary:
            return comment(form, _truncate_summary(summary, room))

    last = fallback_forms[-1]
    room = COMMENT_BUDGET - len(comment(last, ""))
    if room >= 0:
        return comment(last, _truncate_summary(summary, room))
    out = comment(last, "")
    raise ValueError(f"proof record comment is {len(out)} characters, past {COMMENT_BUDGET}")


def parse(comment_body: str) -> dict | None:
    """The record in one comment body, or None when it holds none (or a malformed one)."""
    m = MARKER.search(comment_body or "")
    f = FENCE.search(comment_body or "")
    if not (m and f):
        return None
    try:
        record = json.loads(f.group("body"))
    except ValueError:
        return None
    if problems(record) or record["suite"] != m.group("suite") or record["head_sha"] != m.group("sha"):
        return None
    return record


DEFAULT_BOTS = "quota-goblin-*[[]bot[]],yap-goblin-*[[]bot[]],cmux-bot[[]bot[]]"


def trusted(comment: dict, bots: Iterable[str] = (), can_write: Callable[[str], bool] | None = None) -> bool:
    """A collaborator's comment, or one by a GitHub App this repository installed (BOTS: fnmatch patterns; a
    fleet agent's `gh pr comment` goes through the broker and posts as its pool app, quota-goblin-N[bot]), or a
    person CAN_WRITE says can push here. author_association is computed for the token that reads the comment: a
    member whose org membership is private reads as CONTRIBUTOR to a workflow's github.token, so their record never
    counted (cmux#62808, 2026-11-28: a passing look at the head, posted by a private member, left the gate red)."""
    user = comment.get("user") or {}
    if comment.get("author_association") in TRUSTED_ASSOCIATIONS:
        return True
    login = user.get("login") or ""
    if user.get("type") == "Bot":
        return any(fnmatch.fnmatchcase(login, b) for b in bots)
    return bool(can_write and login and user.get("type") == "User" and can_write(login))


# The collaborator permission levels that may push (GitHub reports maintain as write and triage as read).
WRITE_PERMISSIONS = frozenset({"admin", "write"})


def writer_check(repo: str, tokens: list[str]) -> Callable[[str], bool]:
    """LOGIN -> whether GitHub says LOGIN can push to REPO (GET /repos/R/collaborators/LOGIN/permission, which counts
    org members whose membership is private and needs only the metadata read every token has). One read per login;
    a read that fails is no, never a pass."""
    seen: dict[str, bool] = {}

    def can_write(login: str) -> bool:
        if login not in seen:
            def read(token: str) -> bool:
                req = urllib.request.Request(
                    f"https://api.github.com/repos/{repo}/collaborators/{urllib.parse.quote(login)}/permission",
                    headers={"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                             "X-GitHub-Api-Version": "2022-11-28"})
                _, body, _ = gh_http.request(req, 20, raise_errors=True, rate_budget_s=_rate_wait_s.get())
                return (json.loads(body or b"{}").get("permission") or "") in WRITE_PERMISSIONS
            try:
                seen[login] = with_tokens(read, tokens)
            except Exception as e:  # noqa: BLE001 - an unread permission is untrusted
                print(f"permission of {login} not read ({read_error(e)}): not trusted", file=sys.stderr)
                seen[login] = False
        return seen[login]

    return can_write


def find(comments: list[dict], suite: str, head_sha: str, bots: Iterable[str] = (),
         can_write: Callable[[str], bool] | None = None) -> dict | None:
    """The newest trusted record of SUITE at HEAD_SHA among a PR's issue comments (GitHub's REST shape)."""
    best = None
    for c in comments:
        record = parse(c.get("body") or "")
        if record and not trusted(c, bots, can_write):
            continue
        if record and record["suite"] == suite and record["head_sha"] == head_sha:
            if best is None or (c.get("created_at") or "") >= best[0]:
                best = (c.get("created_at") or "", {**record, "_comment": c.get("html_url", "")})
    return best[1] if best else None


def gate(record: dict | None, suite: str) -> tuple[str, str]:
    """The commit-status state and description a gate posts for the record it found."""
    if record is None:
        return "pending", f"Waiting for the {suite} proof at this head: run `cmux ios verify`"
    if record["verdict"] != "pass":
        failed = [r["name"] for r in record["runs"] if r.get("result") == "fail"]
        not_run = [r for r in record["runs"] if r.get("result") == "error"]
        changed = (record.get("visual") or {}).get("unjustified") or []
        if not_run and not failed and not changed:
            # A step that never ran says so: an `error` the rerun clears, not a test red to chase (cmux#65607).
            # A status description holds 140 characters and the gate job prefixes "Build passed; ": the reason
            # gives way, the next step stays.
            head, tail = f"{suite} proof at this head did not run (", "); rerun `cmux ios verify`"
            why = "; ".join(f"{r['name']}: {r.get('reason') or 'not placed'}" for r in not_run)
            room = 140 - len("Build passed; ") - len(head) - len(tail)
            return "error", head + (why if len(why) <= room else why[:room - 3] + "...") + tail
        failed += [r["name"] for r in not_run]
        return "failure", f"{suite} proof at this head failed: {', '.join(failed) or 'see the record'}"
    took = (record.get("timing") or {}).get("push_to_proof_s")
    flows = (record.get("selection") or {}).get("flows") or []
    return "success", f"{suite} proof at this head: {len(flows)} flows passed" + (f" in {took}s" if took else "")


# How long a read waits out a rate limit that names its end (gh_http's rate_budget_s). with_tokens sets it per token:
# 0 while another token is left (that token reads it now), RATE_WAIT_LAST_S for the last one. Both gates run in
# 5-min jobs; before, the run token's 403 slept gh_http's 900 s and the job was cancelled at its timeout, unposted.
RATE_WAIT_LAST_S = 90.0
_rate_wait_s: contextvars.ContextVar[float] = contextvars.ContextVar("proof_record_rate_wait_s",
                                                                     default=RATE_WAIT_LAST_S)


_LINK_LAST = re.compile(r'<[^>]*[?&]page=(\d+)[^>]*>\s*;\s*rel="last"')


def pr_comments(repo: str, pr: int | str, token: str, pages: int = 10) -> list[dict]:
    rate_wait = _rate_wait_s.get()

    def _read_page(page: int) -> tuple[list[dict], object]:
        req = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/issues/{pr}/comments?per_page=100&page={page}",
            headers={"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                     "X-GitHub-Api-Version": "2022-11-28"})
        # A passing refusal (429, rate-limit 403, 5xx, a dropped connection) is asked again (gh_http): one
        # blip used to turn a passed build into "proof record not read (HTTPError): rerun this job".
        _, body, headers = gh_http.request(req, 20, raise_errors=True, rate_budget_s=rate_wait)
        return json.loads(body or b"[]"), headers

    if pages <= 0:
        return []
    first, headers = _read_page(1)
    out: list[dict] = list(first)
    if len(first) < 100 or pages == 1:
        return out
    link = ""
    if hasattr(headers, "get"):
        link = str(headers.get("Link") or headers.get("link") or "")
    match = _LINK_LAST.search(link)
    if match:
        last_page = min(pages, int(match.group(1)))
        rest_pages = list(range(2, last_page + 1))
        if len(rest_pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(rest_pages))) as pool:
                rest = list(pool.map(_read_page, rest_pages))
        else:
            rest = [_read_page(p) for p in rest_pages]
        for got, _ in rest:
            out += got
            if len(got) < 100:
                break
        return out
    for page in range(2, pages + 1):
        got, _ = _read_page(page)
        out += got
        if len(got) < 100:
            break
    return out


# GitHub refusing this token (spent, or not allowed here), not the read: the next token may get it.
TOKEN_REFUSED = (401, 403, 429)


def read_tokens() -> list[str]:
    """GH_TOKEN (or GITHUB_TOKEN) first, then the TOKENS pool the step also posts with, each once."""
    first = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    return list(dict.fromkeys(t for t in [first, *os.environ.get("TOKENS", "").split()] if t))


def with_tokens(read: Callable[[str], T], tokens: list[str]) -> T:
    """READ(token) with each token in turn while GitHub refuses the token (TOKEN_REFUSED); the last refusal, or any
    other error, raises. A run's own github.token 403s once the repo's shared budget is spent, so a gate that read
    with it alone posted `error` on every visual PR until the hour turned."""
    if not tokens:
        raise ValueError("no token")
    for i, token in enumerate(tokens):
        mark = _rate_wait_s.set(RATE_WAIT_LAST_S if i == len(tokens) - 1 else 0.0)
        try:
            return read(token)
        except urllib.error.HTTPError as e:
            if e.code not in TOKEN_REFUSED or i == len(tokens) - 1:
                raise
            print(f"read refused (HTTP {e.code}) with token {i + 1} of {len(tokens)}; trying the next", file=sys.stderr)
        finally:
            _rate_wait_s.reset(mark)
    raise AssertionError("unreachable")


def read_error(error: Exception) -> str:
    """Log only diagnostic metadata: never response bodies, URL credentials or query strings."""
    kind = type(error).__name__
    details = {"error": kind}
    if isinstance(error, urllib.error.HTTPError):
        details["status"] = error.code
        kind += f" {error.code}"
        path = urllib.parse.urlsplit(error.url).path
        if re.fullmatch(r"/repos/[\w.-]+/[\w.-]+/(?:pulls/\d+|issues/\d+/comments)", path):
            details["endpoint"] = path
        headers = error.headers or {}
        for header, field, pattern in (
                ("X-GitHub-Request-Id", "request_id", r"[A-Za-z0-9:-]{1,128}"),
                ("X-RateLimit-Remaining", "rate_remaining", r"\d{1,20}"),
                ("X-RateLimit-Reset", "rate_reset", r"\d{1,20}"),
                ("Retry-After", "retry_after", r"\d{1,20}")):
            value = headers.get(header, "")
            if re.fullmatch(pattern, value):
                details[field] = value
    print(json.dumps(details, sort_keys=True), file=sys.stderr)
    return kind


# A lane VM's gh is the lane-gh broker, which refuses to rerun a job that passed ("a rerun only repeats its answer";
# `--force` sends it). A new proof record is exactly when the gate's rerun changes its answer: cmux#61741
# (2026-11-28) passed its look, its record was posted, and the ui proof status job, passed at the old record, was
# refused, so cmux/ui-proof stayed at the cancelled look's failure and glaeda land stopped red_not_excused. GitHub's
# own gh has no --force, so it is asked only after the broker named it.
BROKER_FORCE = "--force"
# GitHub's gh refuses a run id with --job ("specify only one of `<run-id>` or `--job`"), so on a host with that gh
# every gate rerun failed: cmux#79028 (2026-12-11) passed its record at 10:14Z and cmux/ui-proof sat pending 70+ min
# ("gate not rerun: ... specify only one of"). The lane-gh broker takes the run id; GitHub's gh takes --job alone.
GH_ONE_OF = "specify only one of"


def rerun_gate_job(repo: str, run_id: int | str, job_id: int | str, run=subprocess.run) -> str:
    """Rerun job JOB_ID of RUN_ID in REPO so the gate reads a new record; again with --force when the broker refused a
    passed job's rerun. Raises subprocess.CalledProcessError (its stderr kept) when neither took."""
    cmd = ["gh", "run", "rerun", str(run_id), "--job", str(job_id), "--repo", repo]
    done = run(cmd, capture_output=True, text=True)
    if done.returncode and GH_ONE_OF in (done.stderr or ""):
        cmd = ["gh", "run", "rerun", "--job", str(job_id), "--repo", repo]
        done = run(cmd, capture_output=True, text=True)
    if done.returncode and BROKER_FORCE in (done.stderr or ""):
        done = run([*cmd, BROKER_FORCE], capture_output=True, text=True)
        if done.returncode == 0:
            return f"reran with {BROKER_FORCE} (the broker refuses a passed job's plain rerun)"
    if done.returncode:
        raise subprocess.CalledProcessError(done.returncode, cmd, done.stdout, (done.stderr or "").strip()[-400:])
    return "reran"


# Exit status of `gate` when the record could not be read after its retries (scripts/ci/gate_read.py, about 2 min).
# It prints `pending` with an "unknown" description: an unread record is no verdict, so never a pass and never a red
# (a rate limit or a 5xx is not the pull request's fault). Callers post that pending, warn, and do not fail the job.
UNREAD = 3


def unread_line(what: str, error: BaseException) -> str:
    """The state and description a gate prints for a read that still failed: pending, unknown, never a pass.
    The description names the error's kind only (read_error), never a response body."""
    inner = error.error if isinstance(error, gate_read.Unread) else error
    kind = read_error(inner) if isinstance(inner, Exception) else type(inner).__name__
    print(f"::warning title={what}: unknown (GitHub read failed)::{what} not read ({kind}) after its retries; "
          "posted pending, not a verdict. Re-run this job once GitHub answers.", file=sys.stderr)
    return f"pending\tunknown: {what} not read ({kind}); re-run this job"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("gate", help="print STATE<TAB>DESCRIPTION for the PR's current head (env REPO, PR, SHA, GH_TOKEN)")
    g.add_argument("--suite", required=True, choices=SUITES)
    g.add_argument("--bots", default=os.environ.get("PROOF_RECORD_BOTS", DEFAULT_BOTS))
    v = sub.add_parser("validate")
    v.add_argument("file")
    a = ap.parse_args(argv)
    if a.cmd == "validate":
        text = open(a.file, encoding="utf-8").read()
        record = parse(text) if MARKER.search(text) else json.loads(text)
        bad = ["no record in the comment"] if record is None else problems(record)
        for p in bad:
            print(p, file=sys.stderr)
        return 1 if bad else 0
    repo, pr, sha = os.environ.get("REPO", ""), os.environ.get("PR", ""), os.environ.get("SHA", "")
    tokens = read_tokens()
    if not (repo and pr and sha and tokens):
        print("error\tproof record not read: REPO, PR, SHA and GH_TOKEN are needed")
        return UNREAD
    bots = [b for b in a.bots.split(",") if b]
    try:
        record = gate_read.read(
            lambda: find(with_tokens(lambda token: pr_comments(repo, pr, token), tokens), a.suite, sha, bots,
                         writer_check(repo, tokens)),
            what=f"the {a.suite} proof record", describe=gate_read.kind)
    except gate_read.Unread as e:  # unknown: never a pass, never a red
        print(unread_line(f"{a.suite} proof record", e))
        return UNREAD
    state, desc = gate(record, a.suite)
    print(f"{state}\t{desc}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
