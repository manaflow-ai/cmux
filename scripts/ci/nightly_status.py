#!/usr/bin/env python3
"""What is blocking cmux NEXT nightlies, any time: the one answer for "where is the nightly?".

    python3 scripts/ci/nightly_status.py [--repo OWNER/REPO] [--json]
    python3 scripts/ci/nightly_status.py notify [--stale-hours 3] [--state FILE] [--send CMD...]

status (default) prints the last published nightly-next build (build number, commit, age), how many feat-cmux-next
commits wait behind it, and the current blocker: the newest nightly-next run since that publication that failed, its
first failed job and step, the cause class (scripts/ci/nightly-steps/nightly-cause-classes.json), the error lines, and the culprit
(for an app FFI pin drift: the commit that last changed the FFI inputs; else the commits between the published build
and the failed one) with author.

notify is the staleness watchdog: when the published build is more than --stale-hours older than the feat-cmux-next
tip, it sends one notice per distinct cause (job, step and cause class; or `stalled` when no run failed and none runs:
nothing asked for a build) and never again for the same cause. `--send github` (the hourly
.github/workflows/nightly-next-watchdog.yml) comments on the open nightly-next-failure incident, or opens it, with the
same `<!-- nightly-cause: KEY -->` marker report-nightly-failure.cjs writes, so a cause is said once whichever side saw
it first; the next publication closes the incident. Any other --send is a command that takes the text (`{}` marks
where), with its record in --state; a publication clears the record.

GitHub reads go through `gh api` (about 6 calls); nothing is written to GitHub.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

ROOT = Path(__file__).resolve().parents[2]
CLASSES = ROOT / "scripts/ci/nightly-steps/nightly-cause-classes.json"
WORKFLOW = "nightly.yml"
STATE = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "cmux-nightly-status/notified.json"
PUBLISHED_RE = re.compile(r"cmux-published-sha:\s*([0-9a-f]{40})")
DMG_RE = re.compile(r"cmux-nightly-next-macos-arm64-(\d+)\.dmg$")
# error: only at a line's start or after a compiler's `file:line:col: `, not a Swift `_ error: Error` parameter.
ERROR_RE = re.compile(r"##\[error\]|(^|: )(error[:\[])|(^|\s)(red: |Error:|fatal:|FAIL)|refused: |stale-in-pin|GB floor")
NOISE_RE = re.compile(r"Process completed with exit code|^glaeda-|^cmux-ws-clean|^runner_job_meter|^gh-refused\t|^\s*echo ")
# The build pinned the release of its own FFI sources after the op check named the committed pin stale (#73593): the
# stale-in-pin lines before it are not the failure.
FFI_REPINNED_RE = re.compile(r"app-ffi-op-pin: ok:|app FFI tip pin: this build links")
FFI_DRIFT = "pin-drift"

Gh = Callable[[str], Any]


def gh_json(path: str) -> Any:
    out = subprocess.run(["gh", "api", path], capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def gh_text(path: str) -> str:
    return subprocess.run(["gh", "api", "--allow-escape-sequences", path], capture_output=True, text=True,
                          check=True).stdout


def classify(job: str, step: str, text: str, rules: list[dict] | None = None) -> str:
    rules = rules if rules is not None else json.loads(CLASSES.read_text())["rules"]
    for rule in rules:
        if "job" in rule and not re.search(rule["job"], job or "", re.I):
            continue
        if "step" in rule and not re.search(rule["step"], step or "", re.I):
            continue
        if "text" in rule and not re.search(rule["text"], text or "", re.I):
            continue
        return rule["class"]
    return "other"


def cause_key(job: str, step: str, klass: str) -> str:
    return f"{klass}|{job}|{step}"


def first_failure(jobs: list[dict]) -> tuple[dict | None, str]:
    """The job and step that failed first (by start time), skipping jobs that only report a failure."""
    reporters = re.compile(r"report|close-nightly-failure|fixit|retry-nightly-next|wake-", re.I)
    failed = [j for j in jobs if j.get("conclusion") in ("failure", "timed_out") and not reporters.search(j.get("name", ""))]
    if not failed:
        failed = [j for j in jobs if j.get("conclusion") == "cancelled"]
    if not failed:
        return None, ""
    job = min(failed, key=lambda j: j.get("started_at") or "")
    step = next((s.get("name", "") for s in job.get("steps") or [] if s.get("conclusion") == "failure"), "")
    return job, step


def error_lines(log: str, limit: int = 4) -> list[str]:
    lines: list[str] = []
    for raw in log.splitlines():
        line = re.sub(r"\x1b\[[0-9;]*m", "", raw)[29:].strip()
        if FFI_REPINNED_RE.search(line):
            lines = [kept for kept in lines if "stale-in-pin" not in kept]
        elif ERROR_RE.search(line) and not NOISE_RE.search(line):
            lines.append(line[:300])
    return lines[:limit]


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True).stdout.strip()


def culprit(klass: str, published: str, failed_sha: str, gh: Gh | None = None, repo: str = "") -> dict:
    """The commit that caused it, when the class names one: the last FFI-input change for a pin drift; else the
    first-parent range from the published build to the failed one (authors listed)."""
    if klass == FFI_DRIFT and (ROOT / "scripts/cmux-next/check-app-ffi-pin.sh").exists():
        specs = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/check-app-ffi-pin.sh"), "--list-inputs"],
                               capture_output=True, text=True).stdout.split()
        sha = git("log", "-1", "--format=%H", failed_sha, "--", *specs) if specs else ""
        if sha:
            line = git("log", "-1", "--format=%h|%an|%cI|%s", sha).split("|", 3)
            return {"sha": sha, "short": line[0], "author": line[1], "date": line[2], "subject": line[3][:90],
                    "why": "the newest change to the app FFI inputs, whose release the build needs"}
    rows = git("log", "--first-parent", "--format=%h|%an|%cI|%s", f"{published}..{failed_sha}").splitlines()
    if not rows and gh is not None and repo:
        # A checkout without that history (the watchdog's sparse one): GitHub's compare (at most 250 commits).
        try:
            commits = gh(f"repos/{repo}/compare/{published}...{failed_sha}").get("commits") or []
        except (subprocess.CalledProcessError, KeyError, ValueError):
            commits = []
        rows = [f"{c['sha'][:12]}|{(c.get('commit') or {}).get('author', {}).get('name', '?')}||" for c in commits]
    authors = sorted({r.split("|")[1] for r in rows if "|" in r})
    return {"range": f"{published[:12]}..{failed_sha[:12]}", "commits": len(rows), "authors": authors,
            "why": "the commits between the published build and the failed one"}


def status(repo: str, gh: Gh = gh_json, text: Gh = gh_text, now: datetime | None = None) -> dict:
    now = now or datetime.now(timezone.utc)
    release = gh(f"repos/{repo}/releases/tags/nightly-next")
    found = PUBLISHED_RE.search(release.get("body") or "")
    published = found.group(1) if found else ""
    dmgs = sorted(((a["updated_at"], m.group(1)) for a in release.get("assets", []) if (m := DMG_RE.search(a["name"]))))
    published_at, build = dmgs[-1] if dmgs else ("", "")
    tip = gh(f"repos/{repo}/branches/feat-cmux-next")["commit"]
    waiting = gh(f"repos/{repo}/compare/{published}...{tip['sha']}").get("ahead_by") if published else None
    runs = gh(f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?branch=nightly-next&per_page=15")["workflow_runs"]
    out: dict[str, Any] = {
        "published": {"build": build, "sha": published, "at": published_at,
                      "age_h": round((now - parse(published_at)).total_seconds() / 3600, 1) if published_at else None},
        "tip": {"sha": tip["sha"], "at": tip["commit"]["committer"]["date"]},
        "waiting_commits": waiting,
        "running": [{"run": r["html_url"], "sha": r["head_sha"][:12]} for r in runs if r["status"] != "completed"],
        "blocker": None,
    }
    tip_at = parse(out["tip"]["at"])
    out["stale_h"] = round((tip_at - parse(published_at)).total_seconds() / 3600, 1) if published_at else None
    for run in runs:
        if run["status"] != "completed" or (published_at and run["updated_at"] < published_at):
            continue
        if run["conclusion"] not in ("failure", "cancelled"):
            continue
        jobs = gh(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"]
        job, step = first_failure(jobs)
        if job is None:
            continue
        try:
            lines = error_lines(text(f"repos/{repo}/actions/jobs/{job['id']}/logs"))
        except subprocess.CalledProcessError:
            lines = []
        klass = classify(job["name"], step, "\n".join(lines))
        out["blocker"] = {"run": run["html_url"], "sha": run["head_sha"], "job": job["name"], "step": step,
                          "runner": job.get("runner_name") or "", "class": klass, "errors": lines,
                          "key": cause_key(job["name"], step, klass),
                          "culprit": culprit(klass, published, run["head_sha"], gh, repo) if published else {}}
        break
    return out


def parse(stamp: str) -> datetime:
    return datetime.fromisoformat(stamp.replace("Z", "+00:00"))


def render(s: dict) -> str:
    p, b = s["published"], s["blocker"]
    lines = [f"cmux NEXT nightly: last published build {p['build'] or '?'} from {p['sha'][:12] or '?'} at {p['at'] or '?'}"
             f" ({p['age_h']} h ago); feat-cmux-next is {s['waiting_commits']} commits ahead"
             f" ({s['stale_h']} h of commits waiting)."]
    for r in s["running"]:
        lines.append(f"running: {r['run']} on {r['sha']}")
    if b:
        c = b["culprit"]
        who = (f"{c['short']} by {c['author']} ({c['date']}): {c['subject']}" if "short" in c
               else f"{c.get('commits')} commits {c.get('range')} by {', '.join(c.get('authors', [])[:6])}")
        lines += [f"blocker: {b['class']}: {b['job']} / {b['step'] or '(no step)'} on {b['runner'] or '?'} in {b['run']}",
                  *[f"  {e}" for e in b["errors"]], f"culprit: {who} ({c.get('why', '')})"]
    else:
        lines.append("blocker: none (no failed nightly-next run since the last publication)")
    return "\n".join(lines)


def stale_cause(s: dict, stale_hours: float) -> str | None:
    """The key of what keeps a stale nightly stale, or None when it is not stale or a run is still on its way."""
    if s["stale_h"] is None or s["stale_h"] <= stale_hours:
        return None
    if s["blocker"]:
        return s["blocker"]["key"]
    if s["running"]:
        return None  # a run is building it; a failure names its own cause
    # Stale, nothing failed and nothing runs: nobody asked for a build (the tick found no buildable commit, or stopped).
    return f"stalled|{s['published']['sha'][:12]}"


def notice(s: dict) -> str:
    head = f"nightly watchdog: cmux NEXT nightly is {s['stale_h']} h behind feat-cmux-next."
    if not s["blocker"]:
        head += (" No nightly-next run failed since the publication and none runs: nothing asked for a build"
                 " (scripts/cmux-next/request-nightly-next.sh finds no buildable commit, or the tick stopped).")
    return f"{head}\n{render(s)}"


def github_deliver(repo: str, key: str, text: str, gh: Gh = gh_json, post=None) -> bool:
    """Comment once per cause on the open nightly-next-failure incident (or open it); False when it already says it."""
    post = post or (lambda path, fields: subprocess.run(
        ["gh", "api", "-X", "POST", path, *[a for k, v in fields.items() for a in ("-f", f"{k}={v}")]],
        capture_output=True, text=True, check=True))
    marker = f"<!-- nightly-cause: {key} -->"
    body = f"{text}\n{marker}"
    issues = gh(f"repos/{repo}/issues?labels=nightly-next-failure&state=open&per_page=1")
    if not issues:
        post(f"repos/{repo}/issues", {"title": "cmux NEXT nightly is stale", "body": body, "labels[]": "nightly-next-failure"})
        return True
    number = issues[0]["number"]
    page = 1
    while True:
        comments = gh(f"repos/{repo}/issues/{number}/comments?per_page=100&page={page}")
        if any(marker in (c.get("body") or "") for c in comments):
            return False
        if len(comments) < 100:
            break
        page += 1
    post(f"repos/{repo}/issues/{number}/comments", {"body": body})
    return True


def notify(s: dict, state: Path, stale_hours: float, send: list[str], runner=subprocess.run,
           deliver: Callable[[str, str], bool] | None = None) -> str:
    """Send one notice per distinct cause while the nightly is stale; a publication clears the record."""
    key = stale_cause(s, stale_hours)
    if deliver is not None:
        if not key:
            return "quiet: not stale" if s["stale_h"] is None or s["stale_h"] <= stale_hours else "quiet: stale, a run is on its way"
        return f"sent {key}" if deliver(key, notice(s)) else f"quiet: already said {key}"
    record = json.loads(state.read_text()) if state.exists() else {}
    published = s["published"]["sha"]
    if record.get("published") != published:
        record = {"published": published, "sent": []}
    if not key or key in record["sent"]:
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps(record))
        if key:
            return f"quiet: already sent {key}"
        return "quiet: not stale" if s["stale_h"] is None or s["stale_h"] <= stale_hours else "quiet: stale, a run is on its way"
    text = notice(s)
    runner([*send, text] if "{}" not in send else [a.replace("{}", text) for a in send], check=False)
    record["sent"].append(key)
    state.parent.mkdir(parents=True, exist_ok=True)
    state.write_text(json.dumps(record))
    return f"sent {key}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("command", nargs="?", default="status", choices=["status", "notify"])
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY") or "manaflow-ai/cmux")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--stale-hours", type=float, default=3.0)
    parser.add_argument("--state", type=Path, default=STATE)
    parser.add_argument("--send", default='cmux chief --no-wait --from "nightly watchdog" -p {}',
                        help="`github`: one comment per cause on the nightly-next-failure incident; else a command")
    args = parser.parse_args(argv)
    s = status(args.repo)
    if args.command == "notify":
        deliver = (lambda key, text: github_deliver(args.repo, key, text)) if args.send == "github" else None
        print(notify(s, args.state, args.stale_hours, shlex.split(args.send), deliver=deliver))
        return 0
    print(json.dumps(s, indent=1) if args.json else render(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
