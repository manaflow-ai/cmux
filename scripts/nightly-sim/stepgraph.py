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
import functools
import json
import random
import re
import subprocess
import sys
import tempfile
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

_ORIG_SUBPROCESS_RUN = subprocess.run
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


_YAML_MOD = None
_YAML_LOADER = None
_TRAILING_COMMENT_RE = re.compile(r"\s+#\s.*$")
_VAR_SCRIPT_RE = re.compile(r"\b(\w+)=\"?([\w./$-]+\.(?:sh|py))\"?")
_BIN_SCRIPT_RE = re.compile(r"\$\{?BIN\}?/([\w.-]+\.(?:sh|py))")
_PUBLISH_TOOLING_RE = re.compile(r"\"?\$\{?PUBLISH_TOOLING\}?/")
_SCRIPT_REF_RE = re.compile(
    r"((?:scripts/ci/nightly-steps/[\w.-]+\.sh|scripts/cmux-next/start-nightly-helpers\.sh))\"?"
    r"(?:\s+\"?([\w-]+))?"
)
_CASE_BRANCH_RE = re.compile(r"(?ms)^\s*([\w|-]+)\)\s*(.*?);;")
_LINE_END_RE = re.compile(r"(?<!\\)\n")
_IF_WITHOUT_THEN_RE = re.compile(r"\bif\b(?:(?!\bthen\b|\bfi\b).)*$", re.S)
_ENV_VAR_RE = re.compile(r"\$\{?(\w+)\}?")
_INDEX_BRACKET_RE = re.compile(r"\[\d+\]")


@functools.lru_cache(maxsize=256)
def _var_ref_re(var: str) -> re.Pattern[str]:
    return re.compile(rf"\"?\$\{{?{var}\}}?\"?(?=\s)")


@functools.lru_cache(maxsize=512)
def _word_token_re(tok: str) -> re.Pattern[str]:
    return re.compile(rf"(?<![\w-]){re.escape(tok)}(?![\w-])")


def _get_yaml():
    global _YAML_MOD, _YAML_LOADER
    if _YAML_MOD is None:
        vendor = str(REPO / "scripts" / "ci" / "_vendor")
        if vendor not in sys.path:
            sys.path.insert(0, vendor)
        import yaml  # noqa: PLC0415
        _YAML_MOD = yaml
        _YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    return _YAML_MOD, _YAML_LOADER


def load_yaml_text(text: str) -> dict:
    yaml_mod, loader = _get_yaml()
    return yaml_mod.load(text, Loader=loader)


def load_yaml(path: Path) -> dict:
    return load_yaml_text(path.read_text())


def code(text: str) -> str:
    """TEXT without shell comments, with `VAR=path.sh` script variables put in where "$VAR" runs them."""
    if not text:
        return ""
    lines = []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        lines.append(_TRAILING_COMMENT_RE.sub("", line) if "#" in line else line)
    text = "\n".join(lines)
    if ".sh" in text or ".py" in text:
        for var, path in _VAR_SCRIPT_RE.findall(text):
            text = _var_ref_re(var).sub(path, text)
    return text


def bin_text(run: str, bin_dir: Path | None = None,
             _cache: dict[Path, str | None] | None = None) -> str:
    """The code of the one-Mac runner's own scripts an overlay runs ("$BIN/x.sh"), when --overlay-bin names them."""
    if bin_dir is None or "BIN" not in run:
        return ""
    out = []
    for name in dict.fromkeys(_BIN_SCRIPT_RE.findall(run)):
        path = bin_dir / name
        if _cache is not None and path in _cache:
            cached = _cache[path]
        else:
            if path.is_file():
                cached = code("\n".join(ln for ln in path.read_text(errors="replace").splitlines()
                                         if "usage" not in ln.lower()))
            else:
                cached = None
            if _cache is not None:
                _cache[path] = cached
        if cached is not None:
            out.append(cached)
    return "\n".join(out)


def script_text(root: Path, run: str, depth: int = 0,
                *, read_file: Callable[[str], str | None] | None = None,
                _cache: dict[str, tuple[str, list[tuple[str, str]]] | None] | None = None) -> str:
    """The code of the one-purpose scripts RUN starts (scripts/ci/nightly-steps/*.sh wrappers, the one-job.sh
    branches it names), and the wrappers those start (a step body moved into a wrapper keeps its joins' restart
    branches), up to three levels: what the step does, not every command a shared dispatcher holds."""
    if depth >= 3 or not run:
        return ""
    if "nightly-steps/" not in run and "start-nightly-helpers.sh" not in run and "PUBLISH_TOOLING" not in run and ".publish-tooling/scripts/" not in run:
        return ""
    out = []
    # $PUBLISH_TOOLING and .publish-tooling/scripts are this tree's scripts/ (the publish tooling is checked out at
    # the workflow commit).
    if "PUBLISH_TOOLING" in run:
        run = _PUBLISH_TOOLING_RE.sub("scripts/", run)
    if ".publish-tooling/scripts/" in run:
        run = run.replace(".publish-tooling/scripts/", "scripts/")
    for rel, _arg in dict.fromkeys(_SCRIPT_REF_RE.findall(run)):
        if _cache is not None and rel in _cache:
            entry = _cache[rel]
        else:
            if read_file is not None:
                raw_text = read_file(rel)
            else:
                path = root / rel
                raw_text = path.read_text(errors="replace") if path.is_file() else None
            if raw_text is None:
                entry = None
            else:
                filtered = "\n".join(ln for ln in raw_text.splitlines() if "usage" not in ln.lower())
                entry = (filtered, _CASE_BRANCH_RE.findall(filtered))
            if _cache is not None:
                _cache[rel] = entry
        if entry is None:
            continue
        text, branches = entry
        fname = rel.rsplit("/", 1)[-1]
        # A dispatcher (`case "$mode" in start) ... ;; join) ...`): only the branches this step names.
        if len(branches) >= 2:
            named = [body for subs, body in branches
                     if any(_word_token_re(x).search(run) for x in subs.split("|"))]
            if named:
                prelude = text[:text.find(branches[0][0] + ")")] if fname != "one-job.sh" else ""
                part = prelude + "\n" + "\n".join(named)
                out.append(code(part))
                if fname != "one-job.sh":
                    out.append(script_text(root, part, depth + 1, read_file=read_file, _cache=_cache))
                continue
            if fname == "one-job.sh":
                continue
        out.append(code(text))
        out.append(script_text(root, text, depth + 1, read_file=read_file, _cache=_cache))
    return "\n".join(x for x in out if x)


def _compile_overlay(overlay: dict) -> tuple[
    list[tuple[re.Pattern[str], str]],
    list[tuple[re.Pattern[str], str]],
    list[tuple[re.Pattern[str], str]],
    list[tuple[re.Pattern[str], dict]],
]:
    def comp(table: dict | None) -> list[tuple[re.Pattern[str], Any]]:
        return [(re.compile(k), v) for k, v in (table or {}).items()]
    hooks = overlay.get("step_hooks") or {}
    return (
        comp(overlay.get("step_overrides")),
        comp(overlay.get("step_before")) + comp(hooks.get("before")),
        comp(hooks.get("after")),
        comp(overlay.get("step_env_overrides")),
    )


def overlay_for(overlay: dict, name: str, _compiled=None) -> tuple[str | None, str, str, dict]:
    """(override, before, after, env) the one-Mac runner's config gives step NAME."""
    if _compiled is None:
        _compiled = _compile_overlay(overlay)
    over_tbl, before_tbl, after_tbl, env_tbl = _compiled
    over = [v for pat, v in over_tbl if pat.search(name)]
    before = [v for pat, v in before_tbl if pat.search(name)]
    after = [v for pat, v in after_tbl if pat.search(name)]
    env: dict = {}
    for pat, v in env_tbl:
        if pat.search(name):
            env.update(v)
    return (over[0] if over else None), "\n".join(before), "\n".join(after), env


def steps_of(wf: dict, job: str, root: Path, overlay: dict | None = None,
             overlay_bin: Path | None = None,
             *, read_file: Callable[[str], str | None] | None = None) -> list[Step]:
    jdef = wf["jobs"][job]
    job_env = {k: str(v) for k, v in (jdef.get("env") or {}).items()}
    base_env = {k: str(v) for k, v in ((overlay or {}).get("base_env") or {}).items()}
    skip = [re.compile(p) for p in ((overlay or {}).get("skip_steps") or [])]
    compiled_overlay = _compile_overlay(overlay) if overlay else None
    bin_cache: dict[Path, str | None] = {}
    script_cache: dict[str, tuple[str, list[tuple[str, str]]] | None] = {}
    out = []
    for idx, s in enumerate(jdef.get("steps") or []):
        name = str(s.get("name") or s.get("id") or s.get("uses") or "")
        if any(p.search(name) for p in skip):
            continue
        run = str(s.get("run") or "")
        env = {**base_env, **job_env, **{k: str(v) for k, v in (s.get("env") or {}).items()}}
        before = after = ""
        if overlay:
            over, before, after, oenv = overlay_for(overlay, name, _compiled=compiled_overlay)
            run = over if over is not None else run
            env.update(oenv)
        run, before, after = code(run), code(before), code(after)
        before = before + "\n" + bin_text(before, overlay_bin, _cache=bin_cache)
        after = after + "\n" + bin_text(after, overlay_bin, _cache=bin_cache)
        run = run + "\n" + bin_text(run, overlay_bin, _cache=bin_cache)
        env.setdefault("PUBLISH_TOOLING", "scripts")
        body = run + "\n" + script_text(root, run, read_file=read_file, _cache=script_cache)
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
                line_end = _LINE_END_RE.search(text, m.end())
                tail = text[m.end():line_end.start() if line_end else m.end() + 400]
                head = text[max(0, m.start() - 240):m.start()]
                # a join whose failure the step handles ("|| stop", "if [ -d state ] && join; then") survives a resume
                tolerant.append("||" in tail or bool(_IF_WITHOUT_THEN_RE.search(head)))
        st.restarts = bool(JOIN_RESTARTS.search(text)) or (bool(tolerant) and all(tolerant))
        st.res = resources(text, env)
        out.append(st)
    return out


def norm(path: str, env: dict) -> str:
    path = path.strip("\"'")
    if "$" in path:
        def _sub(m: re.Match[str]) -> str:
            k = m.group(1)
            return env[k] if k in env else m.group(0)
        for _ in range(3):
            nxt = _ENV_VAR_RE.sub(_sub, path)
            if nxt == path:
                break
            path = nxt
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


def _prep_dist(d: dict | None) -> tuple[int, Any, float, float]:
    """Pre-parse a step/background duration entry for fast sampling with identical RNG draws."""
    if not d:
        return (0, None, 0.0, 0.0)
    samples = d.get("samples")
    if samples:
        return (1, tuple(float(x) for x in samples), 0.0, 0.0)
    p50 = float(d.get("p50", 0))
    p90 = float(d.get("p90", p50))
    return (2, None, p50, p90)


def simulate(steps: list[Step], wins: list[Window], table: dict, trials: int = 2000, seed: int = 7) -> dict:
    """Wall time and time to the first publish step. A step with history costs its sampled time; background work
    whose join step has history is already measured in it; a window with no history at its join costs what its
    start step's work took as a foreground step (named in table['background'][key]) less the foreground it covers."""
    rng = random.Random(seed)
    rng_choice = rng.choice
    rng_random = rng.random
    bg_cost = table.get("background") or {}
    walls, to_pub = [], []
    missing = sorted({s.name for s in steps if s.name not in table})

    # Pre-index per-step starts, joins, and pre-parsed duration distributions so the Monte Carlo
    # inner loop is O(trials * steps) instead of O(trials * steps * wins) while preserving exact RNG draws.
    starts_by_idx: dict[int, list[tuple[str, bool, tuple[int, Any, float, float]]]] = {}
    joins_by_idx: dict[int, list[str]] = {}
    for w in wins:
        has_bg = w.key in bg_cost
        starts_by_idx.setdefault(w.start, []).append(
            (w.key, has_bg, _prep_dist(bg_cost.get(w.key)) if has_bg else (0, None, 0.0, 0.0))
        )
        if w.join is not None:
            joins_by_idx.setdefault(w.join, []).append(w.key)

    plan = []
    for s in steps:
        in_table = s.name in table
        plan.append((
            starts_by_idx.get(s.idx),
            _prep_dist(table.get(s.name)),
            joins_by_idx.get(s.idx) if not in_table else None,
            s.publish,
        ))

    for _ in range(trials):
        t, first_pub = 0.0, None
        started: dict[str, float | None] = {}
        for s_starts, (kind, samples, p50, p90), s_joins, is_pub in plan:
            if s_starts:
                for wkey, has_bg, (bkind, bsamples, bp50, bp90) in s_starts:
                    if has_bg:
                        if bkind == 1:
                            bd = rng_choice(bsamples)
                        elif bkind == 2:
                            u = rng_random()
                            if u < 0.5:
                                bd = bp50 * (0.6 + 0.8 * u)
                            elif u < 0.9:
                                bd = bp50 + (bp90 - bp50) * (u - 0.5) / 0.4
                            else:
                                bd = bp90 * (1 + (u - 0.9))
                        else:
                            bd = 0.0
                        started[wkey] = t + bd
                    else:
                        started[wkey] = None
            if kind == 1:
                d = rng_choice(samples)
            elif kind == 2:
                u = rng_random()
                if u < 0.5:
                    d = p50 * (0.6 + 0.8 * u)
                elif u < 0.9:
                    d = p50 + (p90 - p50) * (u - 0.5) / 0.4
                else:
                    d = p90 * (1 + (u - 0.9))
            else:
                d = 0.0
            if s_joins:
                for wkey in s_joins:
                    end_t = started.get(wkey)
                    if end_t is not None:
                        wait = end_t - t
                        if wait > d:
                            d = wait
            t += d
            if is_pub and first_pub is None:
                first_pub = t
        walls.append(t)
        to_pub.append(first_pub if first_pub is not None else t)

    walls.sort()
    to_pub.sort()
    n_w = len(walls)
    n_p = len(to_pub)
    return {
        "wall_p50": round(walls[min(n_w - 1, int(0.5 * n_w))], 1),
        "wall_p90": round(walls[min(n_w - 1, int(0.9 * n_w))], 1),
        "publish_p50": round(to_pub[min(n_p - 1, int(0.5 * n_p))], 1),
        "publish_p90": round(to_pub[min(n_p - 1, int(0.9 * n_p))], 1),
        "steps_without_history": missing,
    }


# -------------------------------------------------------------------------------------------------------- cli --
def load(root: Path, workflow: Path | None, job: str, overlay_path: Path | None,
         overlay_bin: Path | None = None):
    wf = load_yaml(workflow or root / WORKFLOW)
    overlay = json.loads(overlay_path.read_text()) if overlay_path else None
    steps = steps_of(wf, job, root, overlay, overlay_bin)
    return steps, *check(steps)


def key_of(f: dict) -> str:
    where = _INDEX_BRACKET_RE.sub("[]", f["where"])
    message = _INDEX_BRACKET_RE.sub("[]", f["message"])
    return f"{f['rule']}|{where}|{message}"


class _GitBlobReader:
    """Zero-checkout reader for blobs at a git revision via a single `git cat-file --batch` session."""

    def __init__(self, root: Path, rev: str) -> None:
        self.root = root
        self.rev = rev
        self._proc: subprocess.Popen[bytes] | None = None
        self._cache: dict[str, str | None] = {}

    def __enter__(self) -> "_GitBlobReader":
        subprocess.run(
            ["git", "-C", str(self.root), "rev-parse", "--verify", f"{self.rev}^{{commit}}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        self._proc = subprocess.Popen(
            ["git", "-C", str(self.root), "cat-file", "--batch"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        return self

    def read_text(self, rel: str | Path) -> str | None:
        rel = (rel.as_posix() if isinstance(rel, Path) else str(rel)).lstrip("/")
        if rel in self._cache:
            return self._cache[rel]
        assert self._proc is not None and self._proc.stdin is not None and self._proc.stdout is not None
        spec = f"{self.rev}:{rel}\n".encode("utf-8")
        self._proc.stdin.write(spec)
        self._proc.stdin.flush()
        header = self._proc.stdout.readline()
        if not header:
            self._cache[rel] = None
            return None
        parts = header.decode("utf-8", errors="replace").strip().split()
        if len(parts) < 3 or parts[1] != "blob":
            if len(parts) >= 3 and parts[1] in ("tree", "commit", "tag"):
                size = int(parts[2])
                self._proc.stdout.read(size + 1)
            self._cache[rel] = None
            return None
        size = int(parts[2])
        raw = self._proc.stdout.read(size)
        self._proc.stdout.read(1)  # trailing LF
        text = raw.decode("utf-8", errors="replace")
        self._cache[rel] = text
        return text

    def __exit__(self, *exc) -> None:
        if self._proc is not None:
            try:
                if self._proc.stdin:
                    self._proc.stdin.close()
            except OSError:
                pass
            try:
                if self._proc.stdout:
                    self._proc.stdout.close()
            except OSError:
                pass
            try:
                self._proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self._proc.kill()
                self._proc.wait()
            self._proc = None


def baseline(root: Path, rev: str, job: str, overlay: Path | None,
             overlay_bin: Path | None = None) -> list[dict]:
    if subprocess.run is _ORIG_SUBPROCESS_RUN:
        with _GitBlobReader(root, rev) as reader:
            wf_text = reader.read_text(WORKFLOW)
            if wf_text is None:
                raise FileNotFoundError(f"{WORKFLOW} not found at {rev}")
            wf = load_yaml_text(wf_text)
            overlay_doc = json.loads(overlay.read_text()) if overlay else None
            steps = steps_of(wf, job, root, overlay_doc, overlay_bin, read_file=reader.read_text)
            return check(steps)[0]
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
