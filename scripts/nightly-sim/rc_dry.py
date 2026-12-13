#!/usr/bin/env python3
"""rc_dry: the RC Intel dry run's whole chain, simulated in seconds.

Leo, 2026-12-11: "honestly these should probably be able to done in faster than real time too. let's keep applying
these principles to things".

The live chain is rc-intel-dry-run.yml (dispatch: move rc-dry/intel-check, dispatch cmux-tui artifacts) -> cmux-tui
artifacts on rc-dry/intel-check -> rc-intel-dry-run.yml (build: dispatch nightly.yml on the ref) -> nightly.yml as
the publish-nothing RC -> rc-intel-dry-run.yml (verdict). A live pass takes 15 to 40 minutes before its first
signal; on 2026-12-10 and 12-11 fifteen runs in a row failed or were cancelled, each found one break at a time.

This walks the same chain from this tree in seconds:
- routes: every job's `if:` and the workflow_run filter, for each event of the chain (expr.py, GitHub's rules);
- triggers: the workflow_run `workflows:` names are the dispatched workflows' `name:`, and each `gh workflow run`
  names a file with workflow_dispatch and the inputs it passes;
- tokens: each step's commands against the token it hands them (`git push` of a branch whose tree holds
  .github/workflows needs a token minted with workflows: write, which github.token never holds);
- the move step and both dispatch steps run for real under bash, with git, gh and sleep stubbed from recorded GitHub
  answers (scenarios below, each named by the run it replays), on a virtual clock checked against the job's timeout;
- the dispatched cmux-tui artifacts and nightly.yml runs go through sim.py with the ref and inputs the stubs saw.

    python3 scripts/nightly-sim/rc_dry.py            # every check; exit 1 on a break
    python3 scripts/nightly-sim/rc_dry.py -v --json  # the whole report
"""
from __future__ import annotations

import argparse
import base64
import fnmatch
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import expr  # noqa: E402
import sim  # noqa: E402

REPO = HERE.parents[1]
WORKFLOW = Path(".github/workflows/rc-intel-dry-run.yml")
OWNER_REPO = "manaflow-ai/cmux"
BRANCH = "rc-dry/intel-check"
TIP = "4" * 40
OLD = "3" * 40
JOB_TOKEN, APP_TOKEN = "job-token", "app-token"
WORKFLOWS_REJECT = ("! [remote rejected] {sha} -> {branch} (Unable to determine if workflow can be created or updated "
                    "due to timeout; `workflows` scope may be required.)\nerror: failed to push some refs")
RATE_LIMITED = "gh: API rate limit exceeded for installation. (HTTP 403)"
HTTP_500 = "error: RPC failed; HTTP 500 curl 22 The requested URL returned error: 500"

# The move step under recorded GitHub answers. faults: push / fetch / contents answers in order (the last repeats);
# "ok" succeeds. app: whether the App move token was minted (its step is continue-on-error).
MOVE_SCENARIOS: list[dict[str, Any]] = [
    {"name": "tip-new-branch", "replays": "48715017552 (12-11: rc-dry/intel-check absent, both tokens refused)",
     "branch": None, "expect": {"exit": 0, "branch": TIP}},
    {"name": "tip-over-old-ref", "branch": OLD, "expect": {"exit": 0, "branch": TIP}},
    {"name": "push-5xx-then-ok", "replays": "the refs API 5xx of 12-11 (4 failed runs)", "branch": OLD,
     "push": ["http-500", "http-500", "ok"], "expect": {"exit": 0, "branch": TIP}},
    {"name": "push-errors-but-moved", "branch": OLD, "push": ["moved-500"], "expect": {"exit": 0, "branch": TIP}},
    {"name": "push-5xx-always", "branch": OLD, "push": ["http-500"],
     "expect": {"exit": 1, "says": "ref move failed", "branch": OLD}},
    {"name": "contents-rate-limited", "replays": "48714033387 and 48700243436 (12-11: API rate limit, 16 and 40 min)",
     "branch": OLD, "contents": ["rate-limited"],
     "expect": {"exit": 1, "not_says": "does not know rc-dry/", "branch": OLD}},
    {"name": "decide-predates-rc-dry", "replays": "48694946551 (12-11: refused after 4.6 min)", "branch": OLD,
     "files": {"scripts/ci/nightly-steps/decide.cjs": "// no dry run here\n"},
     "expect": {"exit": 1, "says": "does not know rc-dry/", "branch": OLD}},
    {"name": "bad-sha-input", "branch": OLD, "sha_input": "feat-cmux-next",
     "expect": {"exit": 1, "says": "not a commit", "branch": OLD}},
]


# ------------------------------------------------------------------ stubs ----
def stub_main(tool: str, args: list[str]) -> int:
    """git, gh and sleep as the move and dispatch steps call them, answering from $RC_DRY_STATE."""
    path = Path(os.environ["RC_DRY_STATE"])
    st = json.loads(path.read_text())
    st["calls"].append(" ".join([tool] + args))
    st["clock"] += 1

    def take(kind: str) -> str:
        seq = st["faults"].get(kind) or ["ok"]
        i = st["used"].get(kind, 0)
        st["used"][kind] = i + 1
        return seq[min(i, len(seq) - 1)]

    def done(code: int, out: str = "", err: str = "") -> int:
        path.write_text(json.dumps(st))
        if out:
            sys.stdout.write(out)
        if err:
            sys.stderr.write(err + "\n")
        return code

    def write_ref(token: str | None, sha: str, dst: str) -> int:
        """A ref write (git push, or the REST refs API): the recorded answer, then GitHub's token rules."""
        perms = st["tokens"].get(token or "", {})
        answer = take("push")
        if answer == "moved-500":
            st["branch"] = sha
            return done(1, err=HTTP_500)
        if answer != "ok":
            return done(1, err=HTTP_500)
        if perms.get("contents") != "write":
            return done(1, err=f"remote: Permission to {OWNER_REPO}.git denied (contents). (HTTP 403)")
        if st["tree_has_workflows"] and perms.get("workflows") != "write":
            return done(1, err=WORKFLOWS_REJECT.format(sha=sha, branch=BRANCH))
        st["branch"] = sha
        st["pushed"].append({"ref": dst, "sha": sha, "token": token})
        return done(0)
    if tool == "sleep":
        st["clock"] += float(args[0]) if args else 0
        st["slept"] += float(args[0]) if args else 0
        return done(0)
    if tool == "git":
        token = None
        rest = list(args)
        while rest and rest[0] in ("-C", "-c"):
            if rest[0] == "-c" and rest[1].startswith("http.extraheader="):
                raw = rest[1].split("basic ", 1)[-1].strip()
                token = base64.b64decode(raw).decode().split(":", 1)[1]
            rest = rest[2:]
        verb = rest[0] if rest else ""
        if verb == "init":
            Path(rest[-1]).mkdir(parents=True, exist_ok=True)
            return done(0)
        if verb == "ls-remote":
            ref = rest[-1]
            sha = st["tip"] if ref == "refs/heads/feat-cmux-next" else (
                st["branch"] if ref == f"refs/heads/{BRANCH}" else None)
            return done(0, f"{sha}\t{ref}\n" if sha else "")
        if verb == "fetch":
            return done(0) if take("fetch") == "ok" else done(128, err=HTTP_500)
        if verb == "push":
            src, _, dst = rest[-1].partition(":")
            return write_ref(token, src, dst)
        return done(0)

    if tool == "gh":
        token = os.environ.get("GH_TOKEN", "")
        if args[:2] == ["workflow", "run"]:
            if st["tokens"].get(token, {}).get("actions") != "write":
                return done(1, err="HTTP 403: Resource not accessible by integration")
            flags = args[2:]
            ref = flags[flags.index("--ref") + 1] if "--ref" in flags else None
            inputs = dict(flags[i + 1].split("=", 1) for i, f in enumerate(flags) if f == "-f")
            st["dispatched"].append({"workflow": flags[0], "ref": ref, "inputs": inputs, "token": token})
            return done(0)
        if args and args[0] == "api":
            method, url, fields, query, i = "GET", None, {}, None, 1
            while i < len(args):
                a = args[i]
                if a in ("-X", "--method"):
                    method, i = args[i + 1].upper(), i + 2
                elif a in ("-f", "-F", "--field", "--raw-field"):
                    k, _, v = args[i + 1].partition("=")
                    fields[k], i = v, i + 2
                    method = "POST" if method == "GET" else method
                elif a in ("-q", "--jq"):
                    query, i = args[i + 1], i + 2
                elif a.startswith("-"):
                    i += 1 + (a in ("-H", "--header", "--hostname", "--cache"))
                else:
                    url = url or a.lstrip("/")
                    i += 1
            url = url or ""
            m = re.match(r"repos/[^/]+/[^/]+/git/refs?/heads/(.+)$", url)
            if m and method in ("PATCH", "POST"):
                return write_ref(token, fields.get("sha", ""), f"refs/heads/{m.group(1)}")
            if re.match(r"repos/[^/]+/[^/]+/git/refs$", url) and method == "POST":
                return write_ref(token, fields.get("sha", ""), fields.get("ref", ""))
            if m and method == "DELETE":
                if take("push") != "ok":
                    return done(1, err=HTTP_500)
                st["branch"] = None
                return done(0)
            m2 = re.match(r"repos/[^/]+/[^/]+/(?:commits|branches)/(.+)$", url)
            if m2 and method == "GET":
                sha = st["tip"] if m2.group(1) == "feat-cmux-next" else (st["branch"] if m2.group(1) == BRANCH else None)
                if not sha:
                    return done(1, err="gh: Not Found (HTTP 404)")
                return done(0, sha + "\n" if query else json.dumps({"sha": sha, "commit": {"sha": sha}}) + "\n")
            if m and method == "GET":
                sha = st["branch"] if m.group(1) == BRANCH else (st["tip"] if m.group(1) == "feat-cmux-next" else None)
                if not sha:
                    return done(1, err="gh: Not Found (HTTP 404)")
                return done(0, sha + "\n" if query else json.dumps({"object": {"sha": sha, "type": "commit"}}) + "\n")
            m = re.match(r"repos/[^/]+/[^/]+/contents/([^?]+)\?ref=(.+)$", url)
            if m:
                if take("contents") == "rate-limited":
                    return done(1, err=RATE_LIMITED)
                text = st["files"].get(m.group(1))
                if text is None:
                    file = Path(st["root"]) / m.group(1)
                    if not file.is_file():
                        return done(1, err="gh: Not Found (HTTP 404)")
                    text = file.read_text()
                return done(0, base64.b64encode(text.encode()).decode() + "\n")
        return done(1, err=f"rc_dry stub: no answer for gh {' '.join(args)}")
    return done(127, err=f"rc_dry stub: {tool}")


# -------------------------------------------------------------- workflow ----
def on_of(wf: dict) -> dict:
    on = wf.get("on", wf.get(True)) or {}
    return on if isinstance(on, dict) else {k: {} for k in ([on] if isinstance(on, str) else on)}


def workflow_named(root: Path, name: str) -> Path | None:
    for path in sorted((root / ".github/workflows").glob("*.y*ml")):
        try:
            if (sim.load_yaml(path) or {}).get("name") == name:
                return path
        except Exception:  # noqa: BLE001 - a file that does not parse names nothing
            continue
    return None


def app_tokens(job: dict) -> dict[str, dict[str, str]]:
    """{step id: permissions} of each create-github-app-token step."""
    out = {}
    for step in job.get("steps") or []:
        if "create-github-app-token" in str(step.get("uses", "")) and step.get("id"):
            out[step["id"]] = {k[len("permission-"):]: str(v) for k, v in (step.get("with") or {}).items()
                               if k.startswith("permission-")}
    return out


def job_token(job: dict) -> dict[str, str]:
    perms = job.get("permissions")
    if isinstance(perms, dict):
        return {k: str(v) for k, v in perms.items() if k != "workflows"}  # github.token never writes workflows
    return {}


def tokens_in(text: str, apps: dict[str, dict]) -> list[str]:
    """The token names an expression can hand a step: 'job' and the App steps' ids."""
    names = []
    if "github.token" in text or "secrets.GITHUB_TOKEN" in text:
        names.append("job")
    names += [sid for sid in re.findall(r"steps\.([\w-]+)\.outputs\.token", text) if sid in apps]
    return names


def check_tokens(wf: dict) -> list[dict]:
    """Each step's commands against the tokens it hands them."""
    out = []
    for jname, job in (wf.get("jobs") or {}).items():
        apps = app_tokens(job)
        perms = {"job": job_token(job), **apps}
        for step in job.get("steps") or []:
            run = str(step.get("run") or "")
            env = {k: str(v) for k, v in (step.get("env") or {}).items()}
            label = f"{jname} / {step.get('name') or step.get('id')}"
            if re.search(r"\bgit\b[^\n]*\bpush\b", run):
                names = sorted({n for v in env.values() for n in tokens_in(v, apps)})
                if not any(perms[n].get("contents") == "write" and perms[n].get("workflows") == "write" for n in names):
                    out.append({"rule": "push-needs-workflows-write", "where": label,
                                "message": f"git push of a branch whose tree holds .github/workflows needs a token "
                                           f"with contents and workflows write; this step's tokens ({', '.join(names) or 'none'}) "
                                           f"have {[{n: perms[n]} for n in names]} (GitHub: 'workflows scope may be "
                                           f"required', run 48715017552)"})
            if re.search(r"\bgh workflow run\b", run):
                names = tokens_in(env.get("GH_TOKEN", ""), apps)
                short = [n for n in names if perms[n].get("actions") != "write"]
                if not names or short:
                    out.append({"rule": "dispatch-needs-actions-write", "where": label,
                                "message": f"gh workflow run needs actions: write; GH_TOKEN can be "
                                           f"{', '.join(names) or 'nothing'}, short: {', '.join(short) or 'none'}"})
    return out


def check_triggers(wf: dict, root: Path) -> tuple[list[dict], dict[str, str]]:
    """workflow_run names that exist, dispatched files that take a dispatch and its inputs. -> (findings, names)."""
    out, names = [], {}
    wr = on_of(wf).get("workflow_run") or {}
    for name in wr.get("workflows") or []:
        path = workflow_named(root, name)
        if path is None:
            out.append({"rule": "workflow-run-name", "message": f"on.workflow_run names '{name}', which no workflow "
                                                                f"in .github/workflows is called: the chain stops there"})
        else:
            names[path.name] = name
    for jname, job in (wf.get("jobs") or {}).items():
        for step in job.get("steps") or []:
            for m in re.finditer(r"gh workflow run (\S+)([^\n]*)", str(step.get("run") or "")):
                file = root / ".github/workflows" / m.group(1)
                if not file.is_file():
                    out.append({"rule": "dispatch-target", "message": f"{jname} dispatches {m.group(1)}, not in the tree"})
                    continue
                target = sim.load_yaml(file)
                wd = on_of(target).get("workflow_dispatch")
                if wd is None and "workflow_dispatch" not in on_of(target):
                    out.append({"rule": "dispatch-target", "message": f"{m.group(1)} has no workflow_dispatch"})
                    continue
                declared = set(((wd or {}).get("inputs") or {}).keys())
                for key in re.findall(r"-f\s+([\w-]+)=", m.group(2)):
                    if key not in declared:
                        out.append({"rule": "dispatch-input", "message": f"{jname} passes -f {key} to {m.group(1)}, "
                                                                         f"which declares no such input (HTTP 422)"})
                if target.get("name") not in (wr.get("workflows") or []):
                    out.append({"rule": "workflow-run-name", "message": f"{m.group(1)} ('{target.get('name')}') is "
                                                                        f"dispatched but not in on.workflow_run.workflows"})
    return out, names


def preconditions(wf: dict) -> list[tuple[str, str, str]]:
    """(ref var, path, text) of each `knows "$ref" PATH "TEXT"` in the dispatch job."""
    run = "\n".join(str(s.get("run") or "") for job in (wf.get("jobs") or {}).values() for s in job.get("steps") or [])
    return re.findall(r'knows\s+"\$(\w+)"\s+(\S+)\s+"([^"]+)"', run)


def check_preconditions(wf: dict, root: Path) -> list[dict]:
    out = []
    for _, path, text in preconditions(wf):
        file = root / path
        if not file.is_file() or text not in file.read_text():
            out.append({"rule": "precondition", "message": f"{path} in this tree lacks {text!r}: the dispatch job "
                                                           f"refuses every commit from this tree"})
    return out


# ----------------------------------------------------------------- routes ----
def route_events(names: dict[str, str]) -> list[tuple[str, dict, set[str]]]:
    tui = names.get("cmux-tui-artifacts.yml", "cmux-tui artifacts")
    nightly = names.get("nightly.yml", "Nightly macOS build")

    def wr(name, conclusion, event="workflow_dispatch", branch=BRANCH):
        return {"event_name": "workflow_run", "event": {"workflow_run": {
            "name": name, "conclusion": conclusion, "event": event, "head_branch": branch, "head_sha": TIP}}}
    return [
        ("schedule", {"event_name": "schedule", "event": {"schedule": "23 4 * * *"}}, {"dispatch"}),
        ("workflow_dispatch", {"event_name": "workflow_dispatch", "event": {"inputs": {"sha": ""}}}, {"dispatch"}),
        (f"{tui} green on {BRANCH}", wr(tui, "success"), {"build", "verdict"}),
        (f"{tui} red on {BRANCH}", wr(tui, "failure"), {"verdict"}),
        (f"{tui} green from a push to {BRANCH}", wr(tui, "success", event="push"), {"verdict"}),
        (f"{nightly} done on {BRANCH}", wr(nightly, "success"), {"verdict"}),
        (f"{tui} green on feat-cmux-next", wr(tui, "success", branch="feat-cmux-next"), set()),
    ]


def jobs_for(wf: dict, gh: dict) -> set[str]:
    on = on_of(wf)
    if gh["event_name"] not in on:
        return set()
    if gh["event_name"] == "workflow_run":
        run = gh["event"]["workflow_run"]
        spec = on["workflow_run"] or {}
        if run["name"] not in (spec.get("workflows") or []):
            return set()
        globs = spec.get("branches")
        if globs and not any(fnmatch.fnmatch(run["head_branch"], g.replace("**", "*")) for g in globs):
            return set()
    github = {"repository": OWNER_REPO, "repository_owner": "manaflow-ai", "ref": "refs/heads/feat-cmux-next",
              "run_id": "1", "sha": TIP, **gh}
    ctx = {"github": github, "inputs": (gh["event"].get("inputs") or {}), "vars": {}, "secrets": {}, "env": {}}
    ev = expr.Evaluator(ctx, status={"success": lambda: True, "failure": lambda: False, "cancelled": lambda: False})
    return {j for j, job in (wf.get("jobs") or {}).items() if "if" not in job or expr.check_condition(job["if"], ev)}


def check_routes(wf: dict, names: dict[str, str]) -> list[dict]:
    out = []
    for label, gh, want in route_events(names):
        got = jobs_for(wf, gh)
        if got != want:
            out.append({"rule": "route", "message": f"on {label}: jobs {sorted(got) or 'none'} run, the chain needs "
                                                    f"{sorted(want) or 'none'}"})
    return out


# ------------------------------------------------------------------ steps ----
def step_of(job: dict, pattern: str) -> dict | None:
    return next((s for s in job.get("steps") or [] if re.search(pattern, str(s.get("run") or ""))), None)


def run_step(root: Path, wf: dict, jname: str, step: dict, state: dict, extra: dict[str, str]) -> dict:
    """Run STEP's script under bash with the stubs; -> {exit, out, state, seconds}."""
    job = wf["jobs"][jname]
    apps = app_tokens(job)
    tokens = {JOB_TOKEN: job_token(job)}
    app_out = {}
    for sid, perms in apps.items():
        if state.get("app", True):
            tokens[f"{APP_TOKEN}:{sid}"] = perms
            app_out[sid] = {"outputs": {"token": f"{APP_TOKEN}:{sid}"}}
        else:
            app_out[sid] = {"outputs": {"token": ""}}
    steps_ctx = {**app_out, "app-spend": {"outputs": {"low": "false"}}, **extra.get("steps", {})}
    ctx = {"github": {"token": JOB_TOKEN, "repository": OWNER_REPO, "repository_owner": "manaflow-ai",
                      "event": extra.get("event", {}), "sha": TIP, "run_id": "1"},
           "inputs": extra.get("inputs", {}), "vars": {"CMUX_BOT_CLIENT_ID": "1"}, "secrets": {},
           "steps": steps_ctx, "env": {}}
    ev = expr.Evaluator(ctx)
    with tempfile.TemporaryDirectory(prefix="rc-dry-") as tmp:
        tmpd = Path(tmp)
        bindir = tmpd / "bin"
        bindir.mkdir()
        for tool in ("git", "gh", "sleep"):
            (bindir / tool).write_text(f'#!/bin/sh\nexec "{sys.executable}" "{Path(__file__).resolve()}" --stub {tool} "$@"\n')
            (bindir / tool).chmod(0o755)
        st = {"calls": [], "clock": 0.0, "slept": 0.0, "used": {}, "pushed": [], "dispatched": [], "root": str(root),
              "tokens": tokens, "tree_has_workflows": True, **state}
        st.setdefault("files", {})
        st.setdefault("faults", {})
        state_file = tmpd / "state.json"
        state_file.write_text(json.dumps(st))
        out_file = tmpd / "github_output"
        out_file.touch()
        env = {"PATH": f"{bindir}:{os.environ.get('PATH', '/usr/bin:/bin')}", "RC_DRY_STATE": str(state_file),
               "GITHUB_REPOSITORY": OWNER_REPO, "RUNNER_TEMP": str(tmpd), "GITHUB_OUTPUT": str(out_file),
               "GITHUB_STEP_SUMMARY": str(tmpd / "summary"), "HOME": str(tmpd), "LC_ALL": "C"}
        for scope in (job.get("env") or {}, step.get("env") or {}):
            for k, v in scope.items():
                env[k] = str(expr.render(v, ev) if isinstance(v, str) else v)
        env.update(extra.get("env", {}))
        script = tmpd / "step.sh"
        script.write_text(str(step["run"]))
        done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", str(script)], env=env,
                              capture_output=True, text=True, timeout=60, check=False)
        final = json.loads(state_file.read_text())
        outputs = sim.parse_kv(out_file.read_text()) if hasattr(sim, "parse_kv") else {}
    return {"exit": done.returncode, "out": done.stdout + done.stderr, "state": final, "outputs": outputs,
            "seconds": final["clock"]}


def move_scenarios(root: Path, wf: dict, only: set[str] | None = None) -> list[dict]:
    job = wf["jobs"]["dispatch"]
    step = next((s for s in job["steps"] if s.get("id") == "move"), None)
    if step is None:
        return [{"rule": "move-step", "scenario": "-", "message": "the dispatch job has no step with id move"}]
    bound = 60 * float(job.get("timeout-minutes") or 360)
    out = []
    for sc in MOVE_SCENARIOS:
        if only and sc["name"] not in only:
            continue
        state = {"tip": TIP, "branch": sc.get("branch"), "files": sc.get("files", {}), "app": sc.get("app", True),
                 "faults": {k: sc[k] for k in ("push", "fetch", "contents") if k in sc}}
        res = run_step(root, wf, "dispatch", step, state,
                       {"inputs": {"sha": sc.get("sha_input", "")}, "env": {"SHA_INPUT": sc.get("sha_input", "")}})
        want, errs = sc["expect"], []
        if res["exit"] != want["exit"]:
            errs.append(f"exit {res['exit']}, want {want['exit']}")
        if "says" in want and want["says"] not in res["out"]:
            errs.append(f"does not say {want['says']!r}")
        if "not_says" in want and want["not_says"] in res["out"]:
            errs.append(f"says {want['not_says']!r} for a fault that is not that (a false refusal)")
        if "branch" in want and res["state"]["branch"] != want["branch"]:
            errs.append(f"{BRANCH} at {str(res['state']['branch'])[:12]}, want {str(want['branch'])[:12]}")
        if res["seconds"] > bound:
            errs.append(f"{res['seconds']:.0f} s on the virtual clock, past the job's {bound:.0f} s timeout")
        tail = [ln for ln in res["out"].splitlines() if "::error" in ln or "::notice" in ln][-2:]
        out.append({"scenario": sc["name"], "replays": sc.get("replays"), "exit": res["exit"],
                    "virtual_s": res["seconds"], "errors": errs, "said": tail,
                    "rule": "move-step", "message": f"{sc['name']}: " + "; ".join(errs) if errs else ""})
    return out


# ------------------------------------------------------------------ chain ----
def simulate(root: Path, workflow: Path, run_id: str, ref: str, inputs: dict, jobs: dict | None = None) -> dict:
    sc = sim.deep_merge(sim.load_scenario(sim.SCENARIOS / "_baseline.json"),
                        {"runs": [{"id": run_id, "event": "workflow_dispatch", "ref": ref, "sha": TIP, "at": 0,
                                   "inputs": inputs, **({"jobs": jobs} if jobs else {})}]})
    s = sim.Sim(sim.load_yaml(workflow), sc, root.resolve())
    s.simulate()
    return s.report()["runs"][0]


# cmux-tui artifacts' tree-preflight on a dispatch: a fresh tree this run builds (what the live 12-10 dry runs got).
TUI_PREFLIGHT = {"tree-preflight": {"result": "success", "outputs": {
    "run_macos": "true", "owns_key": "true", "tree_ready": "false", "darwin_builder": "mac", "key": "k",
    "daemon_tests": "false"}}}


def check_chain(root: Path, wf: dict, names: dict[str, str]) -> tuple[list[dict], list[str]]:
    out, story = [], []
    job = wf["jobs"]["dispatch"]
    move = next(s for s in job["steps"] if s.get("id") == "move")
    res = run_step(root, wf, "dispatch", move, {"tip": TIP, "branch": OLD}, {"env": {"SHA_INPUT": ""}})
    if res["exit"] != 0:
        # Named, then the rest of the chain runs as if the ref had moved: the tree's own breaks still show.
        last = [ln for ln in res["out"].splitlines() if ln.strip()][-1:] or [""]
        out.append({"rule": "chain", "message": f"dispatch: the move step failed: {last[0][-300:]}"})
        sha = TIP
        story.append(f"dispatch: the move failed; the rest runs as if {BRANCH} were at {sha[:12]}")
    else:
        sha = res["outputs"].get("sha", "")
        story.append(f"dispatch: moved {BRANCH} to {sha[:12]} ({res['seconds']:.0f} s virtual)")
    step = step_of(job, r"gh workflow run")
    res = run_step(root, wf, "dispatch", step, {"tip": TIP, "branch": sha},
                   {"steps": {"move": {"outputs": {"sha": sha}}}})
    sent = res["state"]["dispatched"]
    if res["exit"] != 0 or not sent:
        return out + [{"rule": "chain", "message": f"dispatch: no dispatch ({res['out'].strip()[-300:]})"}], story
    d = sent[0]
    story.append(f"dispatch: {d['workflow']} on {d['ref']} with {d['inputs']}")
    tui_path = root / ".github/workflows" / d["workflow"]
    inputs = {k: (v == "true" if v in ("true", "false") else v) for k, v in d["inputs"].items()}
    tui = simulate(root, tui_path, "tui", f"refs/heads/{d['ref']}", inputs, TUI_PREFLIGHT)
    errors = [a for a in tui["annotations"] if a["level"] == "error"]
    story.append(f"{d['workflow']}: {tui['conclusion']} ({len(errors)} error annotation(s))")
    for a in errors:
        out.append({"rule": "chain", "message": f"{d['workflow']} on {d['ref']}: {a['job']} / {a['step']}: {a['message']}"})
    if tui["conclusion"] != "success":
        return out + [{"rule": "chain", "message": f"{d['workflow']} on {d['ref']} concludes {tui['conclusion']}"}], story
    tui_name = sim.load_yaml(tui_path).get("name")
    gh = {"event_name": "workflow_run", "event": {"workflow_run": {
        "name": tui_name, "conclusion": "success", "event": "workflow_dispatch", "head_branch": d["ref"], "head_sha": sha}}}
    if "build" not in jobs_for(wf, gh):
        return out + [{"rule": "chain", "message": f"the build job does not start on {tui_name} green on {d['ref']}"}], story
    build = wf["jobs"]["build"]
    step = step_of(build, r"gh workflow run")
    res = run_step(root, wf, "build", step, {"tip": TIP, "branch": sha},
                   {"event": gh["event"], "env": {"BRANCH": d["ref"], "SHA": sha}})
    sent = res["state"]["dispatched"]
    if res["exit"] != 0 or not sent:
        return out + [{"rule": "chain", "message": f"build: no dispatch ({res['out'].strip()[-300:]})"}], story
    n = sent[0]
    story.append(f"build: {n['workflow']} on {n['ref']}")
    nightly = simulate(root, root / ".github/workflows" / n["workflow"], "rc", f"refs/heads/{n['ref']}", n["inputs"])
    decide = next((a["message"] for a in nightly["annotations"] if "RC dry run" in a["message"]), None)
    story.append(f"{n['workflow']}: {nightly['conclusion']}, published {nightly['published']}; decide: {decide}")
    for a in nightly["annotations"]:
        if a["level"] == "error":
            out.append({"rule": "chain", "message": f"{n['workflow']} on {n['ref']}: {a['job']} / {a['step']}: {a['message']}"})
    if nightly["published"]:
        out.append({"rule": "chain", "message": f"{n['workflow']} on {n['ref']} publishes: a dry run must publish nothing"})
    if decide is None:
        out.append({"rule": "chain", "message": f"decide does not read {n['ref']} as the RC dry run"})
    if nightly["conclusion"] != "success":
        out.append({"rule": "chain", "message": f"{n['workflow']} on {n['ref']} concludes {nightly['conclusion']}"})
    for job_name in ("build-nightly-app",):
        if (nightly["jobs"].get(job_name) or {}).get("state") != "success":
            out.append({"rule": "chain", "message": f"{n['workflow']} on {n['ref']}: {job_name} does not build "
                                                    f"({(nightly['jobs'].get(job_name) or {}).get('why')})"})
    gh_n = {"event_name": "workflow_run", "event": {"workflow_run": {
        "name": sim.load_yaml(root / ".github/workflows" / n["workflow"]).get("name"), "conclusion": nightly["conclusion"],
        "event": "workflow_dispatch", "head_branch": n["ref"], "head_sha": sha}}}
    if "verdict" not in jobs_for(wf, gh_n):
        out.append({"rule": "chain", "message": "the verdict job does not start when the nightly on the ref completes"})
    else:
        story.append("verdict: starts")
    return out, story


def run_all(root: Path, wf: dict) -> tuple[list[dict], list[dict], list[str]]:
    findings, names = check_triggers(wf, root)
    findings += check_routes(wf, names)
    findings += check_preconditions(wf, root)
    findings += check_tokens(wf)
    moves = move_scenarios(root, wf)
    findings += [m for m in moves if m["errors"]]
    chain, story = check_chain(root, wf, names)
    return findings + chain, moves, story


def key_of(finding: dict) -> str:
    return f"{finding['rule']}|{finding.get('where', '')}|{re.sub(r'[0-9a-f]{12,40}', 'SHA', finding['message'])}"


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["--stub"]:
        return stub_main(argv[1], argv[2:])
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", type=Path, default=REPO, help="the tree a dry run moves to (default: this repo)")
    ap.add_argument("--workflow", type=Path, default=None, help="default: ROOT/.github/workflows/rc-intel-dry-run.yml "
                    "(it lives on main; the chain runs feat-cmux-next's tree)")
    ap.add_argument("--baseline-root", type=Path, default=None,
                    help="fail only on breaks this run adds over the same run on BASELINE_ROOT (a pull request's base)")
    ap.add_argument("--baseline-rev", default=None,
                    help="as --baseline-root, a worktree of this commit of ROOT's repository, made only when this "
                         "run finds a break")
    ap.add_argument("--baseline-workflow", type=Path, default=None,
                    help="the baseline run's rc-intel-dry-run.yml (default: --workflow)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)
    t0 = time.monotonic()
    root = args.root.resolve()
    wf = sim.load_yaml(args.workflow or root / WORKFLOW)
    findings, moves, story = run_all(root, wf)
    known: set[str] = set()
    base_wf = sim.load_yaml(args.baseline_workflow) if args.baseline_workflow else wf
    if findings and args.baseline_root is not None:
        known = {key_of(f) for f in run_all(args.baseline_root.resolve(), base_wf)[0]}
    elif findings and (args.baseline_rev or args.baseline_workflow):
        if args.baseline_rev:
            with tempfile.TemporaryDirectory(prefix="rc-dry-base-") as tmp:
                subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "--detach", tmp, args.baseline_rev],
                               check=True)
                try:
                    known = {key_of(f) for f in run_all(Path(tmp), base_wf)[0]}
                finally:
                    subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", tmp], check=False)
        else:
            known = {key_of(f) for f in run_all(root, base_wf)[0]}
    new = [f for f in findings if key_of(f) not in known]
    took = time.monotonic() - t0
    if args.json:
        print(json.dumps({"findings": findings, "new": new, "moves": moves, "chain": story, "seconds": took}, indent=1))
    else:
        for m in moves:
            mark = "ok  " if not m["errors"] else "FAIL"
            print(f"{mark} move/{m['scenario']}: exit {m['exit']}, {m['virtual_s']:.0f} s virtual"
                  + (f"  [replays {m['replays']}]" if m.get("replays") and args.verbose else ""))
            if args.verbose:
                for line in m["said"]:  # the step's own workflow commands, shown, never run by this job's runner
                    print(f"       {line[:200].replace('::', ': :', 2)}")
        for line in story:
            print(f"chain {line}")
        for f in findings:
            tag = "FAIL" if key_of(f) not in known else "base"
            where = f"{f['where']}: " if f.get("where") else ""
            print(f"{tag} {f['rule']}: {where}{f['message']}")
        if known:
            print(f"({len(findings) - len(new)} break(s) marked base are on the base tree too; only new ones fail)")
        print(f"-- {'ok' if not new else f'{len(new)} new break(s)'}: the RC dry run chain in {took:.1f} s "
              f"(a live pass: 15-40 min to its first signal)")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
