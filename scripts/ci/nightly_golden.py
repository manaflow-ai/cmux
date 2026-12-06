#!/usr/bin/env python3
"""The golden compile record and the fail-fast alert for the NEXT nightly.

Leo, 2026-12-04: (paraphrased) why not pick a golden compilable commit, and why could we not
fail faster there #74123 merged at 03:22Z, the promote took the tip at 03:24Z, the nightly's Release compile
failed at 03:34Z on a Swift error, and nobody knew until 03:40Z.

  record --sha SHA --result success|failure --log FILE [--run-url URL]
      nightly-golden-compile.yml's last step. Sets the commit status `nightly-golden/compile` on SHA (the promote,
      scripts/cmux-next/request-nightly-next.sh golden_compiled, reads it) and, on success, moves refs/golden/compile
      to SHA when SHA descends from it (never back). On failure it alerts too.
  alert --sha SHA --log FILE --source NAME
      First error line of the log, the merged PRs since the last golden commit that could have caused it, and a
      GitHub issue labelled nightly-fail-fast (leo-workspace's nightly_fail_fast watcher reads it into the
      coordinator's inbox and NOW). Also called by app-build-release.sh when the nightly's own Release compile fails.
  error-line FILE
      Print the first compiler error of the log (path:line:col: error: message), runner prefixes removed.
  watch-primary
      The hedge's side: exit 0 when the primary job of this run has failed on a compile error (it left the
      annotation "nightly compile error"), 1 when it has not. app-build-release.sh polls it and ends the hedge.

Needs `gh` and GH_TOKEN. Every network step is best effort: an alert that cannot post prints its annotation and
exits 0, so it never turns a compile failure into a different failure.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time

STATUS_CONTEXT = "nightly-golden/compile"
GOLDEN_REF = "refs/golden/compile"
LABEL = "nightly-fail-fast"
ANNOTATION_TITLE = "nightly compile error"

_TS = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?")
_ANSI = re.compile(r"\x1b\[[0-9;]*m")
# A Swift or clang diagnostic with a file position, or a rustc "error[E0000]: ..." / "error: ..." line.
_DIAG = re.compile(r"^(?P<path>/\S.*?):(?P<line>\d+):(?P<col>\d+): error: (?P<msg>.+)$")
_RUSTC = re.compile(r"^error\[E\d+\]: (?P<msg>.+)$")
_PREFIXES = (
    re.compile(r"^.*?/(?=Packages/|App/|Sources/|Native/|vendor/|cmux-tui/)"),
    re.compile(r"^/Users/[^/]+/(?:[^/]+/)*?(?=Packages/|App/|Native/|vendor/|cmux-tui/)"),
)
_NOISE = ("Explicit dependency", "needs Python", "echo \\\"error", "echo \"error")


def clean(line: str) -> str:
    return _ANSI.sub("", _TS.sub("", line.rstrip("\n")))


def error_line(text: str) -> str:
    """The first compiler error of a build log, shortened to the repo-relative path. Empty when it has none."""
    first_rustc = ""
    for raw in text.splitlines():
        line = clean(raw)
        if any(n in line for n in _NOISE):
            continue
        m = _DIAG.match(line)
        if m:
            path = m["path"]
            for pattern in _PREFIXES:
                path = pattern.sub("", path, count=1)
            return f"{path}:{m['line']}:{m['col']}: error: {m['msg']}"
        r = _RUSTC.match(line)
        if r and not first_rustc and "linker" not in line:
            first_rustc = line
    return first_rustc


def has_compile_error(text: str) -> bool:
    return bool(error_line(text))


# A 5xx or a timeout from the API is GitHub's, not the request's: the call is sent again (2026-12-06: a 504 from the
# refs/golden/compile write was dropped, so the next tick read the old golden commit and the nightly waited on it).
GH_ATTEMPTS = 4
GH_BACKOFF_S = 5.0
_TRANSIENT = re.compile(r"HTTP 5\d\d|timed out|timeout|connection reset|EOF|TLS handshake", re.I)


def _gh(args: tuple[str, ...], stdin: str | None = None) -> subprocess.CompletedProcess:
    out = None
    for attempt in range(GH_ATTEMPTS):
        try:
            out = subprocess.run(["gh", "api", *args], input=stdin, capture_output=True, text=True, timeout=60)
        except subprocess.TimeoutExpired:
            out = subprocess.CompletedProcess(["gh", "api", *args], 1, "", "gh api timed out after 60 s")
        if out.returncode == 0 or not _TRANSIENT.search(out.stderr or ""):
            return out
        if attempt + 1 < GH_ATTEMPTS:
            print(f"nightly_golden: gh api {args[0]}: {out.stderr.strip()[:200]}; retrying", file=sys.stderr)
            time.sleep(GH_BACKOFF_S * (attempt + 1))
    return out


def gh_json(*args: str):
    out = _gh(args)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip()[:300] or f"gh api {args[0]} failed")
    return json.loads(out.stdout) if out.stdout.strip() else None


def gh_call(*args: str, stdin: str | None = None) -> bool:
    out = _gh(args, stdin)
    if out.returncode != 0:
        print(f"nightly_golden: gh api {args[0]} failed: {out.stderr.strip()[:200]}", file=sys.stderr)
    return out.returncode == 0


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


def alert(repo: str, sha: str, log_text: str, source: str, run_url: str) -> int:
    err = error_line(log_text)
    base = last_golden(repo)
    rows = suspects(repo, base, sha)
    top = next((r for r in rows if r["pr"]), None)
    where = f" (likeliest PR #{top['pr']})" if top else ""
    # An annotation first: the hedge's watcher and anyone reading the run see it even if the issue cannot post.
    print(f"::error title={ANNOTATION_TITLE}::{sha[:12]} {err or 'compile failed'}{where}")
    body = render(repo, sha, err, base, rows, source, run_url)
    title = f"NIGHTLY compile broke at {sha[:12]}: {(err or 'see run')[:120]}"
    try:
        found = gh_json(f"search/issues?q=repo:{repo}+is:issue+label:{LABEL}+{sha[:12]}+in:title&per_page=1") or {}
        if found.get("total_count"):
            number = found["items"][0]["number"]
            gh_call(f"repos/{repo}/issues/{number}/comments", "-f", f"body=Also failed in {source}: `{err}`\n{run_url}")
            return 0
    except Exception as exc:  # noqa: BLE001
        print(f"nightly_golden: issue search failed: {exc}", file=sys.stderr)
    gh_call(f"repos/{repo}/issues", "-f", f"title={title}", "-f", f"body={body}", "-f", f"labels[]={LABEL}")
    return 0


def record(repo: str, sha: str, result: str, log_text: str, run_url: str) -> int:
    err = "" if result == "success" else error_line(log_text)
    if result == "success":
        state, desc = "success", "compiled in Release on the nightly's Xcode"
    elif err:
        state, desc = "failure", err[:140]
    else:
        # A failure with no compiler error is the machine, the cache or the network, not the commit: it stays
        # uncompiled (never golden, never red), and the next push compiles on.
        state, desc = "pending", "inconclusive: the compile failed with no compiler error (see the run)"
    gh_call(f"repos/{repo}/statuses/{sha}", "-f", f"state={state}", "-f", f"context={STATUS_CONTEXT}",
            "-f", f"description={desc}", "-f", f"target_url={run_url}")
    if state == "success":
        if move_golden(repo, sha):
            return 0
        # Loud, never dropped: the run goes red so the miss is seen, and the next golden compile moves it.
        print(f"::error title=golden ref not moved::{GOLDEN_REF} was not moved to {sha} (see the gh api lines above)")
        return 1
    return alert(repo, sha, log_text, "golden compile", run_url) if state == "failure" else 0


def move_golden(repo: str, sha: str) -> bool:
    """refs/golden/compile only ever moves forward: a late compile of an older commit leaves it alone. True once the
    ref is at sha or past it; False when it could not be moved or read back (the caller fails the run)."""
    ref = GOLDEN_REF.removeprefix("refs/")
    try:
        current = gh_json(f"repos/{repo}/git/ref/{ref}")["object"]["sha"]
    except Exception as exc:  # noqa: BLE001
        if "HTTP 404" not in str(exc):
            print(f"nightly_golden: {GOLDEN_REF} unreadable: {exc}", file=sys.stderr)
            return False
        current = ""
    if current == sha:
        return True
    if current:
        try:
            cmp = gh_json(f"repos/{repo}/compare/{current}...{sha}")
        except Exception as exc:  # noqa: BLE001
            print(f"nightly_golden: compare {current[:12]}...{sha[:12]} failed: {exc}", file=sys.stderr)
            return False
        if cmp.get("status") != "ahead":
            return True  # an older or diverged compile: the ref stays where it is
        gh_call(f"repos/{repo}/git/refs/{ref}", "-X", "PATCH", "-f", f"sha={sha}", "-F", "force=false")
    else:
        gh_call(f"repos/{repo}/git/refs", "-f", f"ref={GOLDEN_REF}", "-f", f"sha={sha}")
    # The write's own answer is not the verdict: a 504 may have written it, a 200 from a retry may race another run.
    # The ref read back is.
    after = last_golden(repo)
    if after == sha:
        return True
    if after and after != current:
        try:
            return gh_json(f"repos/{repo}/compare/{sha}...{after}").get("status") in ("ahead", "identical")
        except Exception:  # noqa: BLE001
            pass
    print(f"nightly_golden: {GOLDEN_REF} reads {after[:12] or 'nothing'} after the write of {sha[:12]}", file=sys.stderr)
    return False


def watch_primary(repo: str, run_id: str, attempt: str) -> int:
    """0 when the primary job of this run failed on a compile error (its annotation says so)."""
    try:
        jobs = gh_json(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")["jobs"]
    except Exception:  # noqa: BLE001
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
    for name in ("record", "alert", "error-line", "watch-primary"):
        p = sub.add_parser(name)
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
        p.add_argument("--sha", default=os.environ.get("GITHUB_SHA", ""))
        p.add_argument("--log", default="")
        p.add_argument("--result", default="failure")
        p.add_argument("--source", default="nightly")
        p.add_argument("--run-url", default="")
    ns = ap.parse_args(argv)
    text = ""
    if ns.log and os.path.exists(ns.log):
        text = open(ns.log, errors="replace").read()
    run_url = ns.run_url or (
        f"https://github.com/{ns.repo}/actions/runs/{os.environ['GITHUB_RUN_ID']}" if os.environ.get("GITHUB_RUN_ID") else "")
    if ns.cmd == "error-line":
        print(error_line(text))
        return 0
    if ns.cmd == "alert":
        return alert(ns.repo, ns.sha, text, ns.source, run_url)
    if ns.cmd == "record":
        return record(ns.repo, ns.sha, ns.result, text, run_url)
    return watch_primary(ns.repo, os.environ.get("GITHUB_RUN_ID", ""), os.environ.get("GITHUB_RUN_ATTEMPT", "1"))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
