#!/usr/bin/env python3
"""What is blocking cmux NEXT nightlies, any time: the one answer for "where is the nightly?".

    python3 scripts/ci/nightly_status.py [--repo OWNER/REPO] [--json]
    python3 scripts/ci/nightly_status.py notify [--stale-hours 3] [--state FILE] [--send CMD...]

status (default) prints the last published nightly-next build (build number, commit, age), how many feat-cmux-next
commits wait behind it, and the current blocker: the newest nightly-next run since that publication that failed, its
first failed job and step, the cause class (scripts/ci/nightly-steps/nightly-cause-classes.json), the error lines, and the culprit
(for an app FFI pin drift: the commit that last changed the FFI inputs; else the commits between the published build
and the failed one) with author.

notify is the staleness watchdog's Chief side: when the published build is more than --stale-hours older than the
feat-cmux-next tip, it sends one notice per distinct cause (job, step and cause class) with --send (default
`cmux chief -p TEXT --no-wait --from "nightly watchdog"`), and never again for the same cause; a publication clears
the record. The CI side (report-nightly-failure.cjs) keeps one comment per distinct cause on the fix-it issue.

GitHub reads go through `gh api` (about 6 calls); nothing is written to GitHub.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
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
ERROR_RE = re.compile(r"##\[error\]|(^|\s)(red: |error[:\[]|Error:|fatal:|FAIL)|refused|stale-in-pin|floor")
NOISE_RE = re.compile(r"Process completed with exit code|^glaeda-|^cmux-ws-clean|^runner_job_meter")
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


def job_url(job: dict, run: dict) -> str:
    """Return a direct job link, retaining a useful fallback for compact API rows."""
    direct = str(job.get("html_url") or "").strip()
    if direct:
        return direct
    job_id = job.get("id")
    run_url = str(run.get("html_url") or "").rstrip("/")
    return f"{run_url}/job/{job_id}" if job_id and run_url else ""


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
    lines = []
    for raw in log.splitlines():
        line = re.sub(r"\x1b\[[0-9;]*m", "", raw)[29:].strip()
        if ERROR_RE.search(line) and not NOISE_RE.search(line):
            lines.append(line[:300])
        if len(lines) >= limit:
            break
    return lines


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True).stdout.strip()


def culprit(klass: str, published: str, failed_sha: str) -> dict:
    """The commit that caused it, when the class names one: the last FFI-input change for a pin drift; else the
    first-parent range from the published build to the failed one (authors listed)."""
    if klass == FFI_DRIFT and (ROOT / "scripts/cmux-next/check-app-ffi-pin.sh").exists():
        specs = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/check-app-ffi-pin.sh"), "--list-inputs"],
                               capture_output=True, text=True).stdout.split()
        raw = git("log", "-1", "--format=%H|%h|%an|%cI|%s", failed_sha, "--", *specs) if specs else ""
        if raw:
            line = raw.split("|", 4)
            if len(line) == 5:
                return {"sha": line[0], "short": line[1], "author": line[2], "date": line[3], "subject": line[4][:90],
                        "why": "the newest change to the app FFI inputs, whose release the build needs"}
    rows = git("log", "--first-parent", "--format=%h|%an|%cI|%s", f"{published}..{failed_sha}").splitlines()
    authors = sorted({r.split("|")[1] for r in rows if "|" in r})
    return {"range": f"{published[:12]}..{failed_sha[:12]}", "commits": len(rows), "authors": authors,
            "why": "the commits between the published build and the failed one"}


def status(repo: str, gh: Gh = gh_json, text: Gh = gh_text, now: datetime | None = None) -> dict:
    now = now or datetime.now(timezone.utc)
    with ThreadPoolExecutor(max_workers=3) as pool:
        release_fut = pool.submit(gh, f"repos/{repo}/releases/tags/nightly-next")
        tip_fut = pool.submit(gh, f"repos/{repo}/branches/feat-cmux-next")
        runs_fut = pool.submit(gh, f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?branch=nightly-next&per_page=15")
        release = release_fut.result()
        tip = tip_fut.result()["commit"]
        runs = runs_fut.result()["workflow_runs"]
    found = PUBLISHED_RE.search(release.get("body") or "")
    published = found.group(1) if found else ""
    dmgs = sorted(((a["updated_at"], m.group(1)) for a in release.get("assets", []) if (m := DMG_RE.search(a["name"]))))
    published_at, build = dmgs[-1] if dmgs else ("", "")
    waiting = gh(f"repos/{repo}/compare/{published}...{tip['sha']}").get("ahead_by") if published else None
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
        out["blocker"] = {"run": run["html_url"], "job_url": job_url(job, run), "sha": run["head_sha"],
                          "job": job["name"], "step": step,
                          "runner": job.get("runner_name") or "", "class": klass, "errors": lines,
                          "key": cause_key(job["name"], step, klass),
                          "culprit": culprit(klass, published, run["head_sha"]) if published else {}}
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
        lines += [f"blocker: {b['class']}: {b['job']} / {b['step'] or '(no step)'} on {b['runner'] or '?'} in {b['run']}"
                  f" (job {b.get('job_url') or '?'})",
                  *[f"  {e}" for e in b["errors"]], f"culprit: {who} ({c.get('why', '')})"]
    else:
        lines.append("blocker: none (no failed nightly-next run since the last publication)")
    return "\n".join(lines)


def notify(s: dict, state: Path, stale_hours: float, send: list[str], runner=subprocess.run) -> str:
    """Send one notice per distinct cause while the nightly is stale; a publication clears the record."""
    record = json.loads(state.read_text()) if state.exists() else {}
    published = s["published"]["sha"]
    if record.get("published") != published:
        record = {"published": published, "sent": []}
    stale = s["stale_h"] is not None and s["stale_h"] > stale_hours
    b = s["blocker"]
    if not stale or not b:
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps(record))
        return "quiet: not stale" if not stale else "quiet: stale, no failed run to name yet"
    if b["key"] in record["sent"]:
        return f"quiet: already sent {b['key']}"
    text = f"nightly watchdog: cmux NEXT nightly is {s['stale_h']} h behind feat-cmux-next.\n{render(s)}"
    runner([*send, text] if "{}" not in send else [a.replace("{}", text) for a in send], check=False)
    record["sent"].append(b["key"])
    state.parent.mkdir(parents=True, exist_ok=True)
    state.write_text(json.dumps(record))
    return f"sent {b['key']}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("command", nargs="?", default="status", choices=["status", "notify"])
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY") or "manaflow-ai/cmux")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--stale-hours", type=float, default=3.0)
    parser.add_argument("--state", type=Path, default=STATE)
    parser.add_argument("--send", default='cmux chief --no-wait --from "nightly watchdog" -p {}')
    args = parser.parse_args(argv)
    s = status(args.repo)
    if args.command == "notify":
        print(notify(s, args.state, args.stale_hours, shlex.split(args.send)))
        return 0
    print(json.dumps(s, indent=1) if args.json else render(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
