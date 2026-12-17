#!/usr/bin/env python3
"""pr-labels: label this repository's agent and bot pull requests on the workflow's own GITHUB_TOKEN.

    pr_labels.py run [--repo OWNER/NAME] [--dry-run] [--number N] [--max-writes N] [--config FILE]

Why here: a label written by an App or a person is a `labeled` event, and every label event on a pull request into
feat-cmux-next starts 17 workflow runs (about 180 check runs, most of them skipped). A label written with an Actions
GITHUB_TOKEN starts no workflow run at all (GitHub does not trigger workflows from GITHUB_TOKEN events). Measured on
one agent PR: the 3 area/harness/model labels the outside sweep wrote started 51 runs, 31% of that head's runs.

One pass, idempotent and stateless (pr_labels.json beside this file is the whole config). Only what is missing is
added, never removed:
  - area from the changed paths (the area with the most files first, at most max_areas, each holding a quarter);
  - kind from the title (conventional prefix, else docs-only paths);
  - harness and model from the footer (`Agent session:` link's harness= and model=, Co-Authored-By, "Generated with").
A PR that already carries an area, kind, harness or model label keeps it. Only pull requests by a bot account into a
branch in label_pr_bases are touched: a person's pull request is never labeled by this pass.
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

HERE = Path(__file__).resolve().parent
CONFIG = HERE / "pr_labels.json"
PAGE = 50  # PRs carry their files; 100 a page times out on big PRs


def load_config(path=CONFIG):
    cfg = json.loads(Path(path).read_text())
    cfg["_pr_kinds"] = [(k, re.compile(p, re.I)) for k, p in cfg["pr_kinds"]]
    cfg["_harness"] = {h: [re.compile(p, re.I) for p in s["patterns"]] for h, s in cfg["harnesses"].items()}
    cfg["_model_ok"] = re.compile(cfg["model"]["allowed"])
    cfg["_doc_paths"] = [glob_re(g) for g in cfg["doc_paths"]]
    cfg["_area_paths"] = [(a, [glob_re(g) for g in globs]) for a, globs in cfg["area_paths"]]
    return cfg


def glob_re(glob):
    """A path glob as a regex: ** any depth (also none), * within one segment, ? one character."""
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif glob.startswith("**", i):
            out, i = out + ".*", i + 2
        elif glob[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif glob[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(glob[i]), i + 1
    return re.compile("^" + out + "$")


def harnesses(cfg, body):
    """The harness the footer names. The deeplink's harness= wins over the free-text lines when both are present."""
    body = body or ""
    link = re.search(r"[?&]harness=([a-z]+)", body)
    if link and link.group(1) in cfg["harnesses"]:
        return [link.group(1)]
    return [h for h, pats in cfg["_harness"].items() if any(p.search(body) for p in pats)][:1]


def model_slug(text):
    """'Claude Opus 5.5' -> 'claude-opus-5-5'; 'claude-opus-5-5' -> itself; 'gpt-6.2-astra' -> 'gpt-6-2-astra'."""
    return re.sub(r"[^a-z0-9]+", "-", (text or "").strip().lower()).strip("-")


def models(cfg, body):
    body = body or ""
    cands = re.findall(r"[?&]model=([A-Za-z0-9._-]+)", body)
    cands += re.findall(r"Co-Authored-By:\s*((?:Claude\s+)?(?:Opus|Sonnet|Haiku|Fable)\s+\d+(?:\.\d+)?|GPT-[\d.]+(?:[- ]\w+)?)",
                        body, re.I)
    for c in cands:
        slug = model_slug(c)
        if re.match(r"^(opus|sonnet|haiku|fable)-", slug):
            slug = "claude-" + slug
        if cfg["_model_ok"].match(slug):
            return [slug]
    return []


def pr_areas(cfg, files):
    counts = {}
    for f in files or []:
        for area, pats in cfg["_area_paths"]:
            if any(p.match(f) for p in pats):
                counts[area] = counts.get(area, 0) + 1
                break  # first matching rule owns the file
    if not counts:
        return []
    order = [a for a, _ in cfg["area_paths"]]
    ranked = sorted(counts, key=lambda a: (-counts[a], order.index(a)))
    floor = max(1, len(files) / 4)
    return [a for a in ranked if counts[a] >= floor][:cfg.get("max_areas", 1)] or ranked[:1]


def pr_kind(cfg, title, files):
    for kind, pat in cfg["_pr_kinds"]:
        if pat.search(title or ""):
            return kind
    if files and all(any(p.match(f) for p in cfg["_doc_paths"]) for f in files):
        return "docs"
    return None


def may_touch(cfg, pr):
    """A bot's or a listed agent account's pull request into a listed base. Anyone else's PR, or one whose base is
    unknown, is left alone."""
    bases = cfg.get("label_pr_bases")
    agents = {login.lower() for login in cfg.get("label_pr_authors") or []}
    by_agent = pr.get("author_type") == "Bot" or (pr.get("author") or "").lower() in agents
    return by_agent and (not bases or pr.get("base") in bases)


def plan_pr(cfg, pr):
    """The label names to add to one PR, or None when it is off limits."""
    if not may_touch(cfg, pr):
        return None
    names = set(pr.get("labels") or [])
    body = pr.get("body") or ""
    add = set()
    if not any(n.startswith("harness:") for n in names):
        add |= {f"harness:{h}" for h in harnesses(cfg, body)}
    if not any(n.startswith("model:") for n in names):
        add |= {f"model:{m}" for m in models(cfg, body)}
    fmt = cfg["area_format"]
    prefix = fmt.split("{}")[0]
    if not any(n.startswith(prefix) for n in names):
        add |= {fmt.format(a) for a in pr_areas(cfg, pr.get("files") or [])}
    if not any(n.startswith("kind:") for n in names):
        k = pr_kind(cfg, pr.get("title"), pr.get("files") or [])
        if k:
            add.add(f"kind:{k}")
    return add - names


def wanted_labels(cfg):
    """{name: (color, description)} for the fixed prefixes (model:* are created when first used)."""
    want = {f"kind:{k}": (cfg["colors"]["kind"], d) for k, d in cfg["kinds"].items()}
    want.update({f"harness:{h}": (cfg["colors"]["harness"], s["description"]) for h, s in cfg["harnesses"].items()})
    return want


# ---------------------------------------------------------------- GitHub

# gh's "unexpected end of JSON input" is GitHub's empty body when a GraphQL page times out server-side
# (3 scheduled reds on 12-01: 01:58Z, 03:57Z, 05:54Z); it is as transient as a 502.
TRANSIENT = re.compile(r"50[234]|timeout|timed out|secondary rate|unexpected end of JSON|unexpected EOF|connection reset", re.I)


# The token's hour is spent: GitHub's own "API rate limit exceeded", or the gh shim holding the job token's last calls
# (scripts/ci/api_call_log/gh). The repository GITHUB_TOKEN hour is shared by every workflow, and the open-PR read
# takes ~10 min, so the hour can run out under this pass after its floor step said yes (run 49594676326: 1577 left
# at the floor step, 136 ten minutes later). That is the floor step's own case: this pass stops, the next tick goes on.
HELD = re.compile(r"API rate limit exceeded", re.I)


class Held(RuntimeError):
    """The token's hour has no calls for this pass."""


def gh(args, stdin=None, tries=4):
    for attempt in range(tries):
        r = subprocess.run(["gh", *args], capture_output=True, text=True, input=stdin)
        if r.returncode == 0:
            return r.stdout
        if HELD.search(r.stderr):
            raise Held(f"gh {args[:2]} held: {r.stderr.strip()[:500]}")
        if attempt == tries - 1 or not TRANSIENT.search(r.stderr):
            raise RuntimeError(f"gh {args[:2]} failed: {r.stderr.strip()[:500]}")
        time.sleep(10 * (attempt + 1))
    return ""


PRS = """query($owner:String!,$name:String!,$c:String,$n:Int!){ repository(owner:$owner,name:$name){
  pullRequests(first:$n, after:$c, states:OPEN){ pageInfo{hasNextPage endCursor}
    nodes{ number title body baseRefName author{ login __typename } labels(first:50){ nodes{ name } }
      files(first:100){ nodes{ path } } } } } }"""


def flat(node):
    return {"number": node["number"], "title": node.get("title") or "", "body": node.get("body") or "",
            "author": (node.get("author") or {}).get("login"), "author_type": (node.get("author") or {}).get("__typename"),
            "labels": [l["name"] for l in node["labels"]["nodes"]], "base": node.get("baseRefName"),
            "files": [f["path"] for f in (node.get("files") or {}).get("nodes", [])]}


def fetch_prs(owner, name, page=PAGE):
    """Every open PR. A page that fails twice is asked again at half the size (a heavy page of
    big PRs is what times out), down to 1; only a 1-PR page that fails raises."""
    out, cur, n = [], None, page
    while True:
        args = ["api", "graphql", "-f", "query=" + PRS, "-f", f"owner={owner}", "-f", f"name={name}", "-F", f"n={n}"]
        if cur:
            args += ["-f", f"c={cur}"]
        try:
            d = json.loads(gh(args, tries=2))["data"]["repository"]["pullRequests"]
        except RuntimeError as e:
            if n == 1 or not TRANSIENT.search(str(e)):
                raise
            n = max(1, n // 2)
            print(f"pr-labels: page failed ({str(e)[:120]}); asking again {n} a page", file=sys.stderr)
            continue
        out += [flat(node) for node in d["nodes"]]
        if not d["pageInfo"]["hasNextPage"]:
            return out
        cur = d["pageInfo"]["endCursor"]


def fetch_one(repo, number):
    j = json.loads(gh(["api", f"repos/{repo}/pulls/{number}"]))
    files = [f["filename"] for f in json.loads(gh(["api", f"repos/{repo}/pulls/{number}/files?per_page=100"]))]
    return {"number": number, "title": j.get("title") or "", "body": j.get("body") or "",
            "author": j["user"]["login"], "author_type": j["user"]["type"], "base": j["base"]["ref"],
            "labels": [l["name"] for l in j.get("labels") or []], "files": files}


LABELS = """query($owner:String!,$name:String!,$c:String){ repository(owner:$owner,name:$name){
  labels(first:100, after:$c){ pageInfo{hasNextPage endCursor} nodes{ name } } } }"""


def label_names(repo):
    """The repository's label names, on GraphQL: its points are their own hour, so a dry run sends no call on the
    shared core hour after the floor step (REST GET /labels did, and was refused there in run 49594676326)."""
    owner, name = repo.split("/")
    out, cur = set(), None
    while True:
        args = ["api", "graphql", "-f", "query=" + LABELS, "-f", f"owner={owner}", "-f", f"name={name}"]
        if cur:
            args += ["-f", f"c={cur}"]
        d = json.loads(gh(args))["data"]["repository"]["labels"]
        out |= {l["name"] for l in d["nodes"]}
        if not d["pageInfo"]["hasNextPage"]:
            return out
        cur = d["pageInfo"]["endCursor"]


def create_label(repo, name, color, desc, dry):
    print(f"  create {name}")
    if not dry:
        gh(["api", "-X", "POST", f"repos/{repo}/labels", "--input", "-"],
           json.dumps({"name": name, "color": color, "description": desc[:100]}))


def run(args):
    try:
        return run_pass(args)
    except Held as e:
        print(f"  {e}; the next tick goes on")
        return 0


def run_pass(args):
    cfg = load_config(args.config)
    repo, dry = args.repo, args.dry_run
    owner, name = repo.split("/")
    print(f"pr-labels {repo}{' (dry run)' if dry else ''}")
    prs = [fetch_one(repo, args.number)] if args.number else fetch_prs(owner, name)
    plan = {}
    for pr in prs:
        add = plan_pr(cfg, pr)
        if add:
            plan[pr["number"]] = add
    print(f"  {len(prs)} PRs read, {len(plan)} to label, "
          f"{sum(1 for p in prs if not may_touch(cfg, p))} skipped (a person's PR, or another base)")
    if not plan:
        return 0
    have = label_names(repo)
    want = wanted_labels(cfg)
    for n in sorted({l for a in plan.values() for l in a} - have):
        if n in want:
            create_label(repo, n, *want[n], dry)
        elif n.startswith("model:"):
            create_label(repo, n, cfg["colors"]["model"], cfg["model"]["description"], dry)
        # an area label that does not exist is created by the add with GitHub's default color
    for writes, (number, add) in enumerate(sorted(plan.items())):
        if args.max_writes is not None and writes >= args.max_writes:
            print(f"  stopped at --max-writes {args.max_writes}; the next pass continues")
            break
        print(f"  #{number}: +{sorted(add)}")
        if not dry:
            gh(["api", "-X", "POST", f"repos/{repo}/issues/{number}/labels", "--input", "-"],
               json.dumps({"labels": sorted(add)}))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    r.add_argument("--dry-run", action="store_true")
    r.add_argument("--number", type=int)
    r.add_argument("--max-writes", type=int)
    r.add_argument("--config", default=str(CONFIG))
    return run(ap.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main())
