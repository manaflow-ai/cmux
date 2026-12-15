"""Reuse only a completed, clean early webview check in this NIGHTLY push.

Both jobs run the same command on the same revision. A separate, conditional
step records the clean result because the check itself can continue on error.
GitHub supplies the job and step outcomes. No artifact or shared cache is trusted.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

# Match the checker's exact output. Any advisory, duplicate field or new
# report format needs a normal run, even when the check exited zero.
CLEAN_REPORT = (json.dumps({"failed": []}, indent=2) + "\n").encode()


def eligible(env):
    sha = env.get("GITHUB_SHA", "")
    return (env.get("GITHUB_REPOSITORY") == "manaflow-ai/cmux"
            and env.get("GITHUB_EVENT_NAME") == "push"
            and env.get("GITHUB_REF") == "refs/heads/nightly-next"
            and env.get("GITHUB_RUN_ATTEMPT") == "1"
            and bool(re.fullmatch(r"[1-9][0-9]*", env.get("GITHUB_RUN_ID", "")))
            and bool(re.fullmatch(r"[0-9a-f]{40}", sha))
            and sha == env.get("GITHUB_WORKFLOW_SHA") == env.get("CHECK_SHA"))


def clean(path):
    try:
        return path.read_bytes() == CLEAN_REPORT
    except OSError:
        return False


def accepts(jobs, run_id, sha):
    def passed(row):
        return row.get("status") == "completed" and row.get("conclusion") == "success"

    matches = [j for j in jobs if isinstance(j, dict) and j.get("name") == "nightly webview checks before the signer"]
    if len(matches) != 1:
        return False
    job = matches[0]
    if not (passed(job) and job.get("run_id") == run_id and job.get("run_attempt") == 1
            and job.get("head_sha") == sha):
        return False
    for name in ("Webview checks on the tip commit", "Confirm clean tip webview checks"):
        steps = [s for s in job.get("steps", []) if isinstance(s, dict) and s.get("name") == name]
        if len(steps) != 1 or not passed(steps[0]):
            return False
    return True


def same_inputs(sha):
    def read(*argv):
        return subprocess.check_output(argv, text=True, timeout=2).strip()

    node = Path(".node-version").read_text().strip()
    return (sys.platform == "linux" and os.uname().machine == "x86_64"
            and read("git", "rev-parse", "HEAD") == sha
            and read("node", "--version") == "v" + node and read("bun", "--version") == "1.4.4"
            and not read("git", "diff", "--name-only", "HEAD", "--", ".node-version", "scripts/ci", "webviews"))


def check(mode, env):
    if not eligible(env) or not same_inputs(env["GITHUB_SHA"]):
        return False
    report = Path(env["RUNNER_TEMP"]) / "webview-lint.json"
    if mode == "verify":
        return clean(report)
    if mode != "reuse":
        return False
    # One anonymous read of the public run. Do not wait for an in-flight job or retry a missed lookup.
    run_id = int(env["GITHUB_RUN_ID"])
    url = f"https://api.github.com/repos/manaflow-ai/cmux/actions/runs/{run_id}/attempts/1/jobs?per_page=100"
    raw = subprocess.check_output(["curl", "-q", "-fsS", "--max-time", "3", "--max-filesize", "2097152", url],
                                  timeout=4)
    payload = json.loads(raw)
    jobs = payload["jobs"]
    if payload["total_count"] != len(jobs) or not accepts(jobs, run_id, env["GITHUB_SHA"]):
        return False
    report.write_bytes(CLEAN_REPORT)
    return True


if __name__ == "__main__":
    mode = sys.argv[1]
    try:
        ok = check(mode, os.environ)
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        ok = False
    if mode == "verify":
        if ok:
            with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
                print("clean=true", file=out)
    elif not ok:
        sys.exit(1)
