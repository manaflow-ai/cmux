#!/usr/bin/env python3
"""stepgraph: one job's step graph, with its background work, checked for correctness and timed, in seconds.

Leo, 2026-12-11: "we should keep investigating these/be able to rapidly simulate and test correctness for these. in
fact, almost all of our ci should continue to pursue these".

A NIGHTLY job is a line of steps plus background work. A step starts the work (background_build.py start,
signed-app-checks.sh start, a `*-start` subcommand) and a later step joins it. Moving work off the critical path
(async notarization, overlap, preempt and resume) changes which steps run at the same time. This reads the job from
the workflow, optionally with the one-Mac runner's overlay (its step_overrides, step_before and step_hooks), and
checks these invariants:

- publish-before-staple: no step that publishes (R2, the feed, a GitHub release) runs before the notarized DMG is
  stapled. When notarization is background work, that means after its join.
- shared-resource: no two pieces of work that run at once share a write resource: a Cargo target dir, DerivedData, a
  lock file, a keychain, or a $RUNNER_TEMP / volume directory. The ultra2 drill shared the publisher's host build
  root; two cargo builds deadlocked on one lock.
- never-joined: background work that no later step joins can outlive the job, or the publish.
- resume-unsafe: a resume (nom_runner --resume) at a step inside a background window starts with that work gone, so
  a strict join fails or hangs. A join that starts the work again when it is missing is safe.

With --durations (per-step p50/p90 from real runs; the data lives in private repos), it models the job's wall time
and its time to the first publish step. Background work costs only what the foreground does not cover. Runs are
Monte Carlo; `compare` fails a head whose p90 grows past max(10 %, 120 s).

    python3 scripts/nightly-sim/stepgraph.py check                        # nightly.yml nightly-next-one
    python3 scripts/nightly-sim/stepgraph.py check --baseline-rev HEAD^1   # only new violations fail
    python3 scripts/nightly-sim/stepgraph.py show -v                       # the graph: windows, resources
    python3 scripts/nightly-sim/stepgraph.py time --durations FILE [--overlay FILE]
"""
from __future__ import annotations

import argparse
import json
import random
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
WORKFLOW = Path(".github/workflows/nightly.yml")
JOB = "nightly-next-one"
P90_REL, P90_ABS_S = 0.10, 120.0
MOVED_START_S = 2.0  # what starting background work costs the foreground

# ------------------------------------------------------------------------------------------------ classification --
PUBLISH_NAME = re.compile(r"(?i)^(publish|upload)\b.*\b(r2|release|feed|appcast|download|rolling)\b")
PUBLISH_TEXT = re.compile(r"publish-nightly-next-r2\.py|write-feed|upload-r2-object\.py|gh release (upload|create)|"
                          r"publish-upload-next-appcasts|publish-early\.py\"? start")
NOT_PUBLISH = re.compile(r"(?i)artifact|recovery|unnotarized|dsym|for the (github release|verify) job|"
                         r"handoff|notes fetch|refused|^fail |^generate|^prepare|^select|^take ")
NOTARIZE_NAME = re.compile(r"(?i)\bnotariz\w* (app|the|ticket)|staple")
STAPLE_TEXT = re.compile(r"stapler staple|notarize-nightly-dmg|notarize-two-path")
# background work: (start pattern, join pattern) -> the key is the named group
BG_START = [
    re.compile(r"background_build\.py\"?\s+start\s+--state\s+\"?(?P<state>[^\s\"]+)\"?\s+(?P<key>[\w.-]+)"),
    re.compile(r"(?P<key>signed-app-checks)\.sh\"?\s+start\b"),
    re.compile(r"(?P<key>sign-fetch-published-chromium)\.sh\"?\s+start\b"),
    re.compile(r"(?P<key>publish-early)\.py\"?\s+start\b"),
    re.compile(r"(?P<key>[\w-]+?)-start(?:-beside)?\.sh\b"),
    re.compile(r"(?P<key>notariz\w*)[\w-]*\.(?:sh|py)\"?\s+(?:start|submit)\b"),
]
BG_JOIN = [
    re.compile(r"background_build\.py\"?\s+(?:join|wait)\s+--state\s+\"?(?P<state>[^\s\"]+)\"?\s+(?P<key>[\w.-]+)"),
    re.compile(r"(?P<key>signed-app-checks)\.sh\"?\s+finish\b"),
    re.compile(r"(?P<key>sign-fetch-published-chromium)\.sh\"?\s+(?:join|finish|wait)\b"),
    re.compile(r"(?P<key>publish-early)\.py\"?\s+(?:join|wait)\b"),
    re.compile(r"(?P<key>[\w-]+?)-(?:wait|join)(?:-[\w]+)?\.sh\b"),
    re.compile(r"(?P<key>notariz\w*)[\w-]*\.(?:sh|py)\"?\s+(?:join|wait|finish|staple)\b"),
]
BG_STOP = re.compile(r"background_build\.py\"?\s+stop\s+--state\s+\"?(?P<state>[^\s\"]+)\"?(?:[ \t]+(?P<key>[\w.-]+))?")
# A join that starts the work when it is missing (resume-safe): "if [ -f ...pid ] ... else ... start".
JOIN_RESTARTS = re.compile(r"else[^\n]*\bstart\b|\|\| *[^\n]*\bstart\b|--start-if-missing|"
                           r"\[\[? +-[def] +[^\]\n]+\]\]? *\|\| *exit 0")
# write resources
RES = [
    ("cargo-target", re.compile(r"CARGO_TARGET_DIR[\"']?\s*[:=]\s*[\"']?([^\s\"';]+)")),
    ("derived-data", re.compile(r"(?:-derivedDataPath|CMUX_DERIVED_DATA_SLOT[\"']?\s*[:=])\s*[\"']?([^\s\"';]+)")),
    ("lock", re.compile(r"(?:flock\s+(?:-\w+\s+)*|lockf\s+(?:-\w+\s+)*)\"?([^\s\"]+)")),
    ("lock", re.compile(r"([\w$/{}.\"-]*\w\.lock)\b")),
    ("keychain", re.compile(r"([\w$/{}.-]+\.keychain(?:-db)?)\b")),
    ("host-build-root", re.compile(r"(Library/Caches/cmux-n\w*[\w/-]*|host-build-root|app-host-build-root)")),
]
CARGO_RUN = re.compile(r"\bcargo\s+(build|test|run|check|clippy|install)\b")
DERIVED_DATA_SLOT_REF = re.compile(r"\$\{?CMUX_DERIVED_DATA_SLOT\b")
XCODEBUILD = re.compile(r"\bxcodebuild\b")


@dataclass
class Step:
    idx: int
    name: str
    text: str
    env: dict = field(default_factory=dict)
    publish: bool = False
    staple: bool = False
    starts: list = field(default_factory=list)   # [(key, state dir, command text)]
    stops: list = field(default_factory=list)    # [(state dir, key or None)]: an always() cleanup, never a join
    joins: list = field(default_factory=list)    # [key]
    restarts: bool = False
    res: set = field(default_factory=set)


@dataclass
class Window:
    key: str
    start: int
    join: int | None
    state: str
    res: set
    notarize: bool
    restarts: bool


def load_yaml(path: Path) -> dict:
    sys.path.insert(0, str(REPO / "scripts" / "ci" / "_vendor"))
    import yaml  # noqa: PLC0415
    text = path.read_text()
    if path.name == "nightly.yml":  # its called jobs in place (scripts/ci/nightly_called_jobs.py)
        sys.path.insert(0, str(REPO / "scripts" / "ci"))
        from nightly_called_jobs import inline_moved_jobs  # noqa: PLC0415
        text = inline_moved_jobs(text, path.parent)
    return yaml.safe_load(text)


def code(text: str) -> str:
    """TEXT without shell comments, with `VAR=path.sh` script variables put in where "$VAR" runs them."""
    lines = []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        lines.append(re.sub(r"\s+#\s.*$", "", line))
    text = "\n".join(lines)
    for var, path in re.findall(r"\b(\w+)=\"?([\w./$-]+\.(?:sh|py))\"?", text):
        text = re.sub(rf"\"?\$\{{?{var}\}}?\"?(?=\s)", path, text)
    return text


def bin_text(run: str, bin_dir: Path | None = None) -> str:
    """The code of the one-Mac runner's own scripts an overlay runs ("$BIN/x.sh"), when --overlay-bin names them."""
    if bin_dir is None:
        return ""
    out = []
    for name in dict.fromkeys(re.findall(r"\$\{?BIN\}?/([\w.-]+\.(?:sh|py))", run)):
        path = bin_dir / name
        if path.is_file():
            out.append(code("\n".join(ln for ln in path.read_text(errors="replace").splitlines()
                                       if "usage" not in ln.lower())))
    return "\n".join(out)


def script_text(root: Path, run: str, depth: int = 0) -> str:
    """The code of the one-purpose scripts RUN starts (scripts/ci/nightly-steps/*.sh wrappers, the one-job.sh
    branches it names), and the wrappers those start (a step body moved into a wrapper keeps its joins' restart
    branches), up to three levels: what the step does, not every command a shared dispatcher holds."""
    if depth >= 3:
        return ""
    out = []
    # $PUBLISH_TOOLING and .publish-tooling/scripts are this tree's scripts/ (the publish tooling is checked out at
    # the workflow commit).
    run = re.sub(r"\"?\$\{?PUBLISH_TOOLING\}?/", "scripts/", run).replace(".publish-tooling/scripts/", "scripts/")
    for rel, _arg in dict.fromkeys(re.findall(r"((?:scripts/ci/nightly-steps/[\w.-]+\.sh|scripts/cmux-next/start-nightly-helpers\.sh))\"?(?:\s+\"?([\w-]+))?", run)):
        path = root / rel
        if not path.is_file():
            continue
        text = "\n".join(ln for ln in path.read_text(errors="replace").splitlines() if "usage" not in ln.lower())
        # A dispatcher (`case "$mode" in start) ... ;; join) ...`): only the branches this step names.
        branches = re.findall(r"(?ms)^\s*([\w|-]+)\)\s*(.*?);;", text)
        if len(branches) >= 2:
            named = [body for subs, body in branches
                     if any(re.search(rf"(?<![\w-]){re.escape(x)}(?![\w-])", run) for x in subs.split("|"))]
            if named:
                prelude = text[:text.find(branches[0][0] + ")")] if path.name != "one-job.sh" else ""
                part = prelude + "\n" + "\n".join(named)
                out.append(code(part))
                if path.name != "one-job.sh":
                    out.append(script_text(root, part, depth + 1))
                continue
            if path.name == "one-job.sh":
                continue
        out.append(code(text))
        out.append(script_text(root, text, depth + 1))
    return "\n".join(x for x in out if x)


def overlay_for(overlay: dict, name: str) -> tuple[str | None, str, str, dict]:
    """(override, before, after, env) the one-Mac runner's config gives step NAME."""
    def pick(table: dict) -> list[str]:
        return [v for k, v in (table or {}).items() if re.search(k, name)]
    over = pick(overlay.get("step_overrides"))
    hooks = overlay.get("step_hooks") or {}
    before = pick(overlay.get("step_before")) + pick(hooks.get("before"))
    after = pick(hooks.get("after"))
    env: dict = {}
    for k, v in (overlay.get("step_env_overrides") or {}).items():
        if re.search(k, name):
            env.update(v)
    return (over[0] if over else None), "\n".join(before), "\n".join(after), env


def steps_of(wf: dict, job: str, root: Path, overlay: dict | None = None,
             overlay_bin: Path | None = None) -> list[Step]:
    jdef = wf["jobs"][job]
    job_env = {k: str(v) for k, v in (jdef.get("env") or {}).items()}
    base_env = {k: str(v) for k, v in ((overlay or {}).get("base_env") or {}).items()}
    skip = [re.compile(p) for p in ((overlay or {}).get("skip_steps") or [])]
    out = []
    for idx, s in enumerate(jdef.get("steps") or []):
        name = str(s.get("name") or s.get("id") or s.get("uses") or "")
        if any(p.search(name) for p in skip):
            continue
        run = str(s.get("run") or "")
        env = {**base_env, **job_env, **{k: str(v) for k, v in (s.get("env") or {}).items()}}
        before = after = ""
        if overlay:
            over, before, after, oenv = overlay_for(overlay, name)
            run = over if over is not None else run
            env.update(oenv)
        run, before, after = code(run), code(before), code(after)
        before, after = before + "\n" + bin_text(before, overlay_bin), after + "\n" + bin_text(after, overlay_bin)
        run = run + "\n" + bin_text(run, overlay_bin)
        env.setdefault("PUBLISH_TOOLING", "scripts")
        body = run + "\n" + script_text(root, run)
        text = "\n".join(x for x in (before, body, after) if x)
        st = Step(idx, name, text, env)
        st.publish = (bool(PUBLISH_NAME.search(name)) or bool(PUBLISH_TEXT.search(body))) and \
            not NOT_PUBLISH.search(name) and "actions/upload-artifact" not in str(s.get("uses") or "")
        st.staple = bool(NOTARIZE_NAME.search(name)) and bool(STAPLE_TEXT.search(text) or "notariz" in name.lower())
        for pat in BG_START:
            for m in pat.finditer(text):
                cmd = text[m.end():].split("\n", 1)[0]
                key = m.group("key")
                if all(key != k for k, _, _ in st.starts):
                    st.starts.append((key, norm(m.groupdict().get("state") or "", env), cmd))
        st.stops = [(norm(m.group("state"), env), m.group("key")) for m in BG_STOP.finditer(text)]
        tolerant = []
        for pat in BG_JOIN:
            for m in pat.finditer(text):
                st.joins.append(m.group("key"))
                line_end = re.search(r"(?<!\\)\n", text[m.end():])
                tail = text[m.end():m.end() + (line_end.start() if line_end else 400)]
                head = text[max(0, m.start() - 240):m.start()]
                # a join whose failure the step handles ("|| stop", "if [ -d state ] && join; then") survives a resume
                tolerant.append("||" in tail or bool(re.search(r"\bif\b(?:(?!\bthen\b|\bfi\b).)*$", head, re.S)))
        st.restarts = bool(JOIN_RESTARTS.search(text)) or (bool(tolerant) and all(tolerant))
        st.res = resources(text, env)
        out.append(st)
    return out


def norm(path: str, env: dict) -> str:
    path = path.strip("\"'")
    for _ in range(3):
        path = re.sub(r"\$\{?(\w+)\}?", lambda m: env.get(m.group(1), m.group(0)) if m.group(1) in env else m.group(0),
                      path)
    return path.rstrip("/")


def resources(text: str, env: dict) -> set:
    found = set()
    for kind, pat in RES:
        for m in pat.finditer(text):
            found.add((kind, norm(m.group(1), env)))
    if "CARGO_TARGET_DIR" in env:
        found.add(("cargo-target", norm(env["CARGO_TARGET_DIR"], env)))
    uses_slot = DERIVED_DATA_SLOT_REF.search(text) or (
        XCODEBUILD.search(text) and not any(kind == "derived-data" for kind, _ in found)
    )
    # The runner exports the slot to the whole job, including steps that never touch it.
    if uses_slot and "CMUX_DERIVED_DATA_SLOT" in env:
        found.add(("derived-data", norm(env["CMUX_DERIVED_DATA_SLOT"], env)))
    if CARGO_RUN.search(text) and not any(k == "cargo-target" for k, _ in found):
        found.add(("cargo-target", "<workspace>/target (no CARGO_TARGET_DIR)"))
    return found


def key_match(a: str, b: str) -> bool:
    a, b = a.lower(), b.lower()
    return a == b or a.startswith(b) or b.startswith(a)


def windows(steps: list[Step]) -> list[Window]:
    out: list[Window] = []
    open_: list[Window] = []
    for st in steps:
        for key in st.joins:
            w = next((w for w in open_ if key_match(w.key, key)), None)
            if w is not None:
                w.join, w.restarts = st.idx, st.restarts
                open_.remove(w)
        for key, state, cmd in st.starts:
            if any(key_match(w.key, key) for w in open_):
                continue
            # what the work touches: the started command and the step's own resources
            w = Window(key, st.idx, None, state, resources(cmd, st.env) | st.res, "notar" in key.lower(), False)
            out.append(w)
            open_.append(w)
        for state, key in st.stops:
            # A stop ends the work without waiting for it: the window closes, and a missing process is no failure.
            for w in list(open_):
                if w.state and w.state == state and (key is None or key_match(w.key, key)):
                    w.join, w.restarts = st.idx, True
                    open_.remove(w)
    return out


# ------------------------------------------------------------------------------------------------- invariants --
def check(steps: list[Step]) -> tuple[list[dict], list[Window]]:
    wins = windows(steps)
    by_idx = {s.idx: s for s in steps}
    findings = []
    # publish-before-staple
    stapled_at = None
    for s in steps:
        notar_bg = [w for w in wins if w.notarize and w.start == s.idx]
        if s.staple and not notar_bg:
            stapled_at = s.idx if stapled_at is None else stapled_at
        for w in wins:
            if w.notarize and w.join == s.idx and stapled_at is None:
                stapled_at = s.idx
        if s.publish:
            if stapled_at is None or stapled_at > s.idx:
                inside = [w.key for w in wins if w.notarize and w.start < s.idx and (w.join is None or w.join > s.idx)]
                why = (f"inside the notarization window {inside[0]!r} (it joins later)" if inside
                       else "before any step that staples the notarized DMG")
                findings.append({"rule": "publish-before-staple", "where": f"[{s.idx}] {s.name}",
                                 "message": f"publishes {why}"})
    # never-joined
    last = steps[-1].idx if steps else 0
    for w in wins:
        if w.join is None:
            findings.append({"rule": "never-joined", "where": f"[{w.start}] {by_idx[w.start].name}",
                             "message": f"starts background work {w.key!r} that no later step joins: it can outlive "
                                        f"the job's last step [{last}] and every publish"})
    # shared-resource
    for w in wins:
        end = w.join if w.join is not None else last + 1
        for s in steps:
            if not (w.start < s.idx < end):
                continue
            shared = {r for r in (w.res & s.res) if r[0] != "lock" or True}
            shared = {r for r in shared if not (w.key in r[1])}
            if shared:
                findings.append({"rule": "shared-resource", "where": f"[{s.idx}] {s.name}",
                                 "message": f"runs while background {w.key!r} (started at [{w.start}]) holds "
                                            + ", ".join(f"{k} {v}" for k, v in sorted(shared))})
        for o in wins:
            if o is w or o.start <= w.start or o.start >= end:
                continue
            shared = w.res & o.res
            if shared:
                findings.append({"rule": "shared-resource", "where": f"[{o.start}] {by_idx[o.start].name}",
                                 "message": f"background {o.key!r} overlaps background {w.key!r} on "
                                            + ", ".join(f"{k} {v}" for k, v in sorted(shared))})
    # resume-unsafe
    for w in wins:
        if w.join is None or w.restarts:
            continue
        inside = [s for s in steps if w.start < s.idx <= w.join]
        if inside:
            findings.append({"rule": "resume-unsafe", "where": f"[{w.join}] {by_idx[w.join].name}",
                             "message": f"joins {w.key!r} strictly; a resume at any of steps "
                                        f"[{inside[0].idx}]..[{w.join}] starts without that work and this join fails "
                                        f"(start it again when missing, as the one-Mac Chromium fetch does)"})
    return findings, wins


# --------------------------------------------------------------------------------------------------- timing --
def durations_for(table: dict, job: str) -> dict:
    return (table.get("jobs") or {}).get(job, table)


def sample(d: dict | None, rng: random.Random) -> float:
    if not d:
        return 0.0
    if d.get("samples"):
        return float(rng.choice(d["samples"]))  # the step's own recorded times, drawn as they came
    p50, p90 = float(d.get("p50", 0)), float(d.get("p90", d.get("p50", 0)))
    # a two-piece fit: half the runs at or under p50, the tail out to p90 and a little past
    u = rng.random()
    if u < 0.5:
        return p50 * (0.6 + 0.8 * u)
    return p50 + (p90 - p50) * (u - 0.5) / 0.4 if u < 0.9 else p90 * (1 + (u - 0.9))


def simulate_runs(steps: list[Step], wins: list[Window], runs: list[dict], table: dict,
                  moved: dict[str, float] | None = None) -> dict:
    """Each recorded run replayed through this graph: a step costs what it took in that run (a step the run skipped
    costs nothing). Step times within a run are correlated (a slow Mac is slow everywhere), so whole runs, not
    independent draws, keep the tail honest.

    moved: {step name: start cost s} for steps that were foreground in the base and start background work here. The
    work takes the step's recorded time; the start costs the given seconds, and the window's join waits for what the
    foreground between them did not cover."""
    moved = moved or {}
    start_of = {w.start: w for w in wins}
    join_of: dict[int, list[Window]] = {}
    for w in wins:
        if w.join is not None:
            join_of.setdefault(w.join, []).append(w)
    walls, to_pub = [], []
    for r in runs:
        rec = r["steps"]
        t, first_pub = 0.0, None
        done_at: dict[int, float] = {}
        for s in steps:
            own = float(rec.get(s.name, 0.0))
            w = start_of.get(s.idx)
            if s.name in moved and w is not None:
                done_at[id(w)] = t + own
                own = moved[s.name]
            t += own
            for jw in join_of.get(s.idx, []):
                if id(jw) in done_at:
                    t = max(t, done_at[id(jw)])
            if s.publish and first_pub is None:
                first_pub = t
        walls.append(t)
        to_pub.append(first_pub if first_pub is not None else t)

    def q(v, p):
        v = sorted(v)
        return round(v[min(len(v) - 1, int(p * (len(v) - 1)))], 1)
    return {"runs": len(runs), "wall_p50": q(walls, .5), "wall_p90": q(walls, .9), "publish_p50": q(to_pub, .5),
            "publish_p90": q(to_pub, .9),
            "steps_without_history": sorted({s.name for s in steps if s.name not in table})}


def simulate(steps: list[Step], wins: list[Window], table: dict, trials: int = 2000, seed: int = 7) -> dict:
    """Wall time and time to the first publish step. A step with history costs its sampled time; background work
    whose join step has history is already measured in it; a window with no history at its join costs what its
    start step's work took as a foreground step (named in table['background'][key]) less the foreground it covers."""
    rng = random.Random(seed)
    bg_cost = table.get("background") or {}
    walls, to_pub = [], []
    missing = sorted({s.name for s in steps if s.name not in table})
    for _ in range(trials):
        t, first_pub = 0.0, None
        started: dict[str, float] = {}
        for s in steps:
            for w in wins:
                if w.start == s.idx:
                    started[w.key] = t + sample(bg_cost.get(w.key), rng) if w.key in bg_cost else None
            d = sample(table.get(s.name), rng)
            for w in wins:
                if w.join == s.idx and s.name not in table and started.get(w.key) is not None:
                    d = max(d, started[w.key] - t)
            t += d
            if s.publish and first_pub is None:
                first_pub = t
        walls.append(t)
        to_pub.append(first_pub if first_pub is not None else t)

    def q(v, p):
        v = sorted(v)
        return round(v[min(len(v) - 1, int(p * len(v)))], 1)
    return {"wall_p50": q(walls, .5), "wall_p90": q(walls, .9), "publish_p50": q(to_pub, .5),
            "publish_p90": q(to_pub, .9), "steps_without_history": missing}


# -------------------------------------------------------------------------------------------------------- cli --
def load(root: Path, workflow: Path | None, job: str, overlay_path: Path | None,
         overlay_bin: Path | None = None):
    wf = load_yaml(workflow or root / WORKFLOW)
    overlay = json.loads(overlay_path.read_text()) if overlay_path else None
    steps = steps_of(wf, job, root, overlay, overlay_bin)
    return steps, *check(steps)


def key_of(f: dict) -> str:
    where = re.sub(r'\[\d+\]', '[]', f["where"])
    message = re.sub(r'\[\d+\]', '[]', f["message"])
    return f"{f['rule']}|{where}|{message}"


def baseline(root: Path, rev: str, job: str, overlay: Path | None,
             overlay_bin: Path | None = None) -> list[dict]:
    with tempfile.TemporaryDirectory(prefix="stepgraph-base-") as tmp:
        subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "--detach", tmp, rev], check=True)
        try:
            return load(Path(tmp), None, job, overlay, overlay_bin)[1]
        finally:
            subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", tmp], check=False)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("cmd", choices=["check", "show", "time", "compare"])
    ap.add_argument("--root", type=Path, default=REPO)
    ap.add_argument("--workflow", type=Path)
    ap.add_argument("--job", default=JOB)
    ap.add_argument("--overlay", type=Path, help="the one-Mac runner's config (step_overrides, step_before, "
                                                 "step_hooks, step_env_overrides, skip_steps, base_env) as JSON")
    ap.add_argument("--overlay-bin", type=Path, help="the one-Mac runner's directory, for its \"$BIN/x.sh\" scripts")
    ap.add_argument("--base-overlay-bin", type=Path,
                    help="compare: the base tree's directory for its \"$BIN/x.sh\" scripts")
    ap.add_argument("--baseline-rev", help="check: fail only on violations new over this commit of ROOT")
    ap.add_argument("--known", type=Path, help="check: a JSON list of violation keys already accepted")
    ap.add_argument("--durations", type=Path, help="time/compare: per-step {name: {p50, p90}} (private data)")
    ap.add_argument("--base-root", type=Path, help="compare: the base tree")
    ap.add_argument("--base-overlay", type=Path)
    ap.add_argument("--base-workflow", type=Path, help="compare: the base's workflow file (default: BASE_ROOT's)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args(argv)
    root = a.root.resolve()
    overlay_bin = a.overlay_bin.resolve() if a.overlay_bin else None
    steps, findings, wins = load(root, a.workflow, a.job, a.overlay, overlay_bin)

    if a.cmd == "show":
        for s in steps:
            tags = "".join(c for c, on in (("P", s.publish), ("S", s.staple)) if on)
            bg = [f"start {k}" for k, _, _ in s.starts] + [f"join {k}" for k in s.joins]
            print(f"[{s.idx:3d}] {tags:2s} {s.name[:80]}" + (f"  <{'; '.join(bg)}>" if bg else ""))
            if a.verbose and s.res:
                print("        " + ", ".join(f"{k}={v}" for k, v in sorted(s.res)))
        for w in wins:
            print(f"window {w.key}: [{w.start}]..[{w.join}]{' notarize' if w.notarize else ''}"
                  f"{' restarts-on-resume' if w.restarts else ''}")
        return 0

    if a.cmd in ("time", "compare"):
        if not a.durations:
            print("::error::--durations is required (per-step p50/p90 from real runs)")
            return 2
        data = json.loads(a.durations.read_text())
        table = durations_for(data, a.job)
        recorded = (data.get("runs") or {}).get(a.job) or []

        def model(st, ws, moved=None):
            return simulate_runs(st, ws, recorded, table, moved) if recorded else simulate(st, ws, table)
        if a.cmd == "time":
            head = model(steps, wins)
            print(json.dumps(head, indent=1))
            return 0
        base_overlay_bin = a.base_overlay_bin.resolve() if a.base_overlay_bin else overlay_bin
        bsteps, _, bwins = load((a.base_root or root).resolve(), a.base_workflow, a.job,
                                a.base_overlay or a.overlay, base_overlay_bin)
        base = model(bsteps, bwins)
        base_starts = {bsteps_i.name for bsteps_i in bsteps if any(w.start == bsteps_i.idx for w in bwins)}
        moved = {s.name: MOVED_START_S for s in steps
                 if s.name not in base_starts and any(w.start == s.idx for w in wins) and s.name in table}
        head = model(steps, wins, moved)
        head["moved_to_background"] = sorted(moved)
        bad = []
        for k in ("wall_p90", "publish_p90"):
            bound = max(base[k] * (1 + P90_REL), base[k] + P90_ABS_S)
            if head[k] > bound:
                bad.append(f"{k} {base[k]:.0f} -> {head[k]:.0f} s (bound {bound:.0f} s)")
        print(json.dumps({"base": base, "head": head, "regressions": bad}, indent=1))
        return 1 if bad else 0

    known: set[str] = set()
    if a.known and a.known.exists():
        known |= set(json.loads(a.known.read_text()))
    if a.baseline_rev and findings:
        known |= {key_of(f) for f in baseline(root, a.baseline_rev, a.job, a.overlay, overlay_bin)}
    new = [f for f in findings if key_of(f) not in known]
    if a.json:
        print(json.dumps({"findings": findings, "new": new, "keys": [key_of(f) for f in findings]}, indent=1))
    else:
        print(f"{a.job}: {len(steps)} steps, {len(wins)} background windows "
              f"({', '.join(f'{w.key} [{w.start}]..[{w.join}]' for w in wins)})")
        for f in findings:
            print(f"{'FAIL' if key_of(f) not in known else 'base'} {f['rule']}: {f['where']}: {f['message']}")
        print(f"-- {'ok' if not new else f'{len(new)} new violation(s)'}")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
