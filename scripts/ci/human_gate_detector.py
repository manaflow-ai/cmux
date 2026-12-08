#!/usr/bin/env python3
"""Flag any agent gate a person's pull request hits (Leo, 2026-11-29: "for everybody else, just keep stuff normal").

Two checks, both pure over fetched JSON:

  static   every pull_request job in .github/workflows whose name or key reads as a gate (GATE_WORDS) carries
           pr_author.AGENT_PR_EXPR, unless STATIC_EXEMPT says why it is normal CI. Run by tests/test_human_prs_normal_ci.py.
  live     GET rules/branches/{main,feat-cmux-next}: a required context outside NORMAL_REQUIRED fails; the heads of the
           last N people's pull requests: an agent-gate status (AGENT_STATUSES) left pending or red fails.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pr_author  # noqa: E402

ROOT = HERE.parents[1]
GATE_WORDS = re.compile(r"ratchet|ui.proof|risk.evidence|private.names|land.tier|merge.freeze|language.boundar|size.budget|crash.class", re.I)
# Gate-sounding jobs that are not gates on a person's pull request, and why.
STATIC_EXEMPT = {
    ("pr-router.yml", "land-tier-status"): "posts the land tier status, which pr_router.land_status makes success for people",
    ("pr-router.yml", "ui-proof-status"): "runs only when the route posted ui_status pending, never for people",
    ("language-boundaries.yml", "language-boundaries"): "pull_request_target: main's copy runs, and it is agent-only there "
                                                       "(changing this check needs Leo's leo-approved-port)",
    ("swift-linux-packages.yml", "*"): "Swift packages compile on Linux: a build",
    ("cmux-next-size-budget.yml", "*"): "reusable: started only by pr-router.yml's size-budget job, which is agent-only",
    ("swift-acpmux-protocol.yml", "ratchet"): "reusable: on pull requests started only by pr-router.yml's swift-logic-ratchet job, agent-only",
}
# Required contexts that are normal CI (or the CLA, which every contributor signs).
# `web / Web status`: ci.yml's web verdict (ci-web.yml web-status), run on every pull request and passing in seconds
# with no web change; main requires it since 2026-12-07 (main's scripts/ci/required_status_checks.py), so web PRs
# cannot auto-merge before web CI finishes. Normal CI for everyone: the live run failed on it 12-07 and 12-08.
NORMAL_REQUIRED = {"CLA Assistant", "CLA policy guard", "backend migrations applied", "web / Web status",
                   "clippy (changed cmux-tui packages)", "React Doctor (changed React projects)"}
AGENT_STATUSES = ("cmux/land-tier", "cmux/ui-proof", "cmux/ios-fast", "risk evidence", "private-names",
                  "language-boundaries", "merge freeze", "Swift logic", "ratchet", "size budget", "next-autoland")


def _jobs(text: str) -> dict[str, str]:
    """job key -> its block text, for a workflow file (top-level `jobs:` children at two-space indent)."""
    out, key, buf, in_jobs = {}, None, [], False
    for line in text.split("\n"):
        if line.startswith("jobs:"):
            in_jobs = True
            continue
        if in_jobs and re.match(r"^\S", line):
            break
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line) if in_jobs else None
        if m:
            if key:
                out[key] = "\n".join(buf)
            key, buf = m.group(1), []
        elif key:
            buf.append(line)
    if key:
        out[key] = "\n".join(buf)
    return out


def static_findings(workflows: Path = ROOT / ".github" / "workflows") -> list[str]:
    bad = []
    for f in sorted(workflows.glob("*.yml")):
        text = f.read_text()
        if not re.search(r"^\s+(pull_request|pull_request_target|workflow_call):", text, re.M):
            continue
        for key, block in _jobs(text).items():
            name = (re.search(r"^    name:\s*(.*)$", block, re.M) or [None, ""])[1]
            if not GATE_WORDS.search(key + " " + name):
                continue
            if (f.name, key) in STATIC_EXEMPT or (f.name, "*") in STATIC_EXEMPT:
                continue
            if pr_author.AGENT_PR_EXPR not in block:
                bad.append(f"{f.name}: job `{key}` ({name.strip() or key}) gates a person's pull request; add "
                           f"pr_author.AGENT_PR_EXPR to its if:, or list it in STATIC_EXEMPT with why it is normal CI")
    return bad


def required_findings(rules_by_branch: dict[str, list]) -> list[str]:
    bad = []
    for branch, rules in rules_by_branch.items():
        for rule in rules or []:
            if rule.get("type") != "required_status_checks":
                continue
            for c in (rule.get("parameters") or {}).get("required_status_checks") or []:
                if c.get("context") not in NORMAL_REQUIRED:
                    bad.append(f"{branch}: required check `{c.get('context')}` is not normal CI; scope it to agents "
                               f"(a check that passes at once for people) or add it to NORMAL_REQUIRED")
    return bad


def head_findings(pr: dict, statuses: list[dict]) -> list[str]:
    """PR: {number, user.login, user.type, head.ref}; STATUSES: the combined status list of its head."""
    u = pr.get("user") or {}
    if pr_author.is_agent(u.get("login", ""), u.get("type", ""), (pr.get("head") or {}).get("ref", "")):
        return []
    latest: dict[str, str] = {}
    for s in statuses:
        latest.setdefault(s.get("context", ""), s.get("state", ""))
    return [f"#{pr.get('number')} ({u.get('login')}): agent gate `{c}` is {st} on a person's pull request"
            for c, st in latest.items() if st in ("pending", "failure", "error") and any(g in c for g in AGENT_STATUSES)]


def _gh(path: str):
    # gh's stderr (and the budget wrapper's wait or refusal lines) go to the log: a refused read said only
    # "returned non-zero exit status 1" (run 48073341316, a spent core hour), hiding why.
    r = subprocess.run(["gh", "api", path], stdout=subprocess.PIPE, text=True)
    if r.returncode != 0:
        raise SystemExit(f"human gate detector: gh api {path} failed (exit {r.returncode}); its stderr is above")
    return json.loads(r.stdout)


def main(argv: list[str]) -> int:
    mode = argv[1] if len(argv) > 1 else "static"
    bad = static_findings() if mode == "static" else []
    if mode == "live":
        repo = os.environ.get("REPO", "manaflow-ai/cmux")
        bad += required_findings({b: _gh(f"repos/{repo}/rules/branches/{b}") for b in ("main", "feat-cmux-next")})
        n = int(os.environ.get("HUMAN_PR_SAMPLE", "15"))
        prs = [p for p in _gh(f"repos/{repo}/pulls?state=open&per_page=100")
               if not pr_author.is_agent(p["user"]["login"], p["user"]["type"], p["head"]["ref"])][:n]
        for p in prs:
            bad += head_findings(p, _gh(f"repos/{repo}/commits/{p['head']['sha']}/status").get("statuses") or [])
    for line in bad:
        print(line)
    print(f"human gate detector ({mode}): {len(bad)} finding(s)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
