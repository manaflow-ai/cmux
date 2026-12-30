#!/usr/bin/env python3
"""rc_dry: the RC Intel dry run's whole chain, simulated in seconds.

Leo, 2026-12-11: "honestly these should probably be able to done in faster than real time too. let's keep applying
these principles to things".

The live chain is rc-intel-dry-run.yml (dispatch: check tip / move rc-dry/intel-check, dispatch cmux-tui artifacts) ->
cmux-tui artifacts -> rc-intel-dry-run.yml (build: dispatch nightly.yml) -> nightly.yml as the publish-nothing RC ->
rc-intel-dry-run.yml (verdict). A live pass takes 15 to 40 minutes before its first signal; on 2026-12-10 and 12-11
fifteen runs in a row failed or were cancelled, each found one break at a time.

This walks the same chain from this tree in seconds:
- routes: every job's `if:` and the workflow_run filter, for each event of the chain (expr.py, GitHub's rules);
- triggers: the workflow_run `workflows:` names are the dispatched workflows' `name:`, and each `gh workflow run`
  names a file with workflow_dispatch and the inputs it passes;
- tokens: each step's commands against the token it hands them (`git push` of a branch whose tree holds
  .github/workflows needs a token minted with workflows: write, which github.token never holds; a no-ref-move
  dispatch workflow must not hold contents: write);
- the move/check step and both dispatch steps run for real under bash, with git, gh and sleep stubbed from recorded
  GitHub answers (scenarios below, each named by the run it replays), on a virtual clock checked against the job's
  timeout;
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

# The move step under recorded GitHub answers (legacy rc-dry/intel-check ref-move mode).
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

# The check step under recorded GitHub answers (no-ref-move rc_dry=intel dispatch mode).
NO_REF_SCENARIOS: list[dict[str, Any]] = [
    {"name": "tip-ok", "branch": OLD, "expect": {"exit": 0, "pushed": 0, "sha": TIP}},
    {"name": "tip-exact-sha", "branch": OLD, "sha_input": TIP, "expect": {"exit": 0, "pushed": 0, "sha": TIP}},
    {"name": "contents-rate-limited", "replays": "48714033387 and 48700243436 (12-11: API rate limit, 16 and 40 min)",
     "branch": OLD, "contents": ["rate-limited"],
     "expect": {"exit": 1, "not_says": "does not read RC_DRY", "pushed": 0}},
    {"name": "decide-lacks-rc-dry", "branch": OLD,
     "files": {"scripts/ci/nightly-steps/decide.cjs": "// no dry run input here\n"},
     "expect": {"exit": 1, "says": "does not read RC_DRY", "pushed": 0}},
    {"name": "workflows-lack-rc-dry", "branch": OLD,
     "files": {".github/workflows/nightly.yml": "name: Nightly macOS build\n"},
     "expect": {"exit": 1, "says": "takes no rc_dry input", "pushed": 0}},
    {"name": "non-tip-sha-refused", "branch": OLD, "sha_input": OLD,
     "expect": {"exit": 1, "says": "not the feat-cmux-next tip", "pushed": 0}},
    {"name": "bad-sha-input", "branch": OLD, "sha_input": "feat-cmux-next",
     "expect": {"exit": 1, "says": "not the feat-cmux-next tip", "pushed": 0}},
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
            m = _API_REFS_HEADS_RE.match(url)
            if m and method in ("PATCH", "POST"):
                return write_ref(token, fields.get("sha", ""), f"refs/heads/{m.group(1)}")
            if _API_REFS_POST_RE.match(url) and method == "POST":
                return write_ref(token, fields.get("sha", ""), fields.get("ref", ""))
            if m and method == "DELETE":
                if take("push") != "ok":
                    return done(1, err=HTTP_500)
                st["branch"] = None
                return done(0)
            m2 = _API_COMMITS_RE.match(url)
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
            m = _API_CONTENTS_RE.match(url)
            if m:
                if take("contents") == "rate-limited":
                    return done(1, err=RATE_LIMITED)
                rel_path, ref_arg = m.group(1), m.group(2)
                text = st["files"].get(rel_path)
                if text is None:
                    file = None
                    overlay_root = st.get("overlay_root")
                    if overlay_root and ref_arg not in (st["tip"], "feat-cmux-next", BRANCH):
                        cand = Path(overlay_root) / rel_path
                        if cand.is_file():
                            file = cand
                    if file is None:
                        file = Path(st["root"]) / rel_path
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


_API_REFS_HEADS_RE = re.compile(r"repos/[^/]+/[^/]+/git/refs?/heads/(.+)$")
_API_REFS_POST_RE = re.compile(r"repos/[^/]+/[^/]+/git/refs$")
_API_COMMITS_RE = re.compile(r"repos/[^/]+/[^/]+/(?:commits|branches)/(.+)$")
_API_CONTENTS_RE = re.compile(r"repos/[^/]+/[^/]+/contents/([^?]+)\?ref=(.+)$")
_SHA_MASK_RE = re.compile(r"[0-9a-f]{12,40}")
_GIT_PUSH_RE = re.compile(r"\bgit\b[^\n]*\bpush\b")
_GH_WORKFLOW_RUN_RE = re.compile(r"\bgh workflow run\b")
_GH_WORKFLOW_RUN_ARGS_RE = re.compile(r"gh workflow run (\S+)([^\n]*)")
_DISPATCH_F_RE = re.compile(r"-f\s+([\w-]+)=")
_KNOWS_RE = re.compile(r'knows\s+"\$(\w+)"\s+(\S+)\s+"([^"]+)"')
_STEPS_TOKEN_RE = re.compile(r"steps\.([\w-]+)\.outputs\.token")
_YAML_TOP_NAME_RE = re.compile(r"(?m)^name\s*:\s*(.+?)$")


def _fast_workflow_name(path: Path) -> str | None:
    """Read only the head of a workflow YAML via raw fd syscalls (no fstat/ioctl/lseek) to extract top-level `name:`."""
    try:
        fd = os.open(path, os.O_RDONLY)
        try:
            raw = os.read(fd, 4096)
            head = raw.decode("utf-8", errors="replace")
            m = _YAML_TOP_NAME_RE.search(head)
            if (not m or m.end() == len(head)) and len(raw) == 4096:
                # Some workflows carry >4 KiB of header comments before `name:`; keep reading on the open fd.
                chunks = [raw]
                while True:
                    more = os.read(fd, 16384)
                    if not more:
                        break
                    chunks.append(more)
                    head = b"".join(chunks).decode("utf-8", errors="replace")
                    m = _YAML_TOP_NAME_RE.search(head)
                    if m and m.end() < len(head):
                        break
        finally:
            os.close(fd)
    except OSError:
        return None
    if m:
        val = m.group(1).strip()
        if not val or val[0] in ("|", ">", "&", "*", "!", "{", "["):
            pass
        elif val[0] == "'":
            end_q = val.find("'", 1)
            if end_q != -1:
                rest = val[end_q + 1:].strip()
                if not rest or rest.startswith("#"):
                    return val[1:end_q]
        elif val[0] == '"':
            end_q = val.find('"', 1)
            if end_q != -1 and "\\" not in val[1:end_q]:
                rest = val[end_q + 1:].strip()
                if not rest or rest.startswith("#"):
                    return val[1:end_q]
        else:
            # Strip trailing inline comment (` # ...`) if present
            idx = val.find(" #")
            if idx != -1:
                val = val[:idx].rstrip()
            if val and not any(ch in val for ch in (":", "\t")):
                return val
    elif "<<" not in head and '"name"' not in head and "'name'" not in head and "\nname:" not in head and not head.startswith("name:"):
        return None
    try:
        loaded = sim.load_yaml(path) or {}
        got = loaded.get("name")
        return str(got) if got is not None else None
    except Exception:  # noqa: BLE001 - a file that does not parse names nothing
        return None


def _workflow_name_index(root: Path) -> dict[str, Path]:
    wf_dir = root / ".github" / "workflows"
    if not wf_dir.is_dir():
        return {}
    entries: list[str] = []
    with os.scandir(wf_dir) as it:
        for entry in it:
            n = entry.name
            if n.endswith((".yml", ".yaml")) and entry.is_file():
                entries.append(n)
    entries.sort()
    index: dict[str, Path] = {}
    for fname in entries:
        p = wf_dir / fname
        wname = _fast_workflow_name(p)
        if wname is not None and wname not in index:
            index[wname] = p
    return index


def moves_no_ref(wf: dict) -> bool:
    """True when dispatch runs on feat-cmux-next with rc_dry=intel instead of pushing rc-dry/intel-check."""
    job = (wf.get("jobs") or {}).get("dispatch") or {}
    branch = str((job.get("env") or {}).get("BRANCH") or "")
    if branch == "feat-cmux-next":
        return True
    run = "\n".join(str(s.get("run") or "") for s in job.get("steps") or [])
    return "-f rc_dry=intel" in run and not _GIT_PUSH_RE.search(run)


def workflow_named(root: Path, name: str) -> Path | None:
    wf_dir = root / ".github" / "workflows"
    if not wf_dir.is_dir():
        return None
    entries: list[str] = []
    with os.scandir(wf_dir) as it:
        for entry in it:
            n = entry.name
            if n.endswith((".yml", ".yaml")) and entry.is_file():
                entries.append(n)
    entries.sort()
    for fname in entries:
        p = wf_dir / fname
        if _fast_workflow_name(p) == name:
            return p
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
    if "outputs.token" in text:
        names += [sid for sid in _STEPS_TOKEN_RE.findall(text) if sid in apps]
    return names


def check_tokens(wf: dict) -> list[dict]:
    """Each step's commands against the tokens it hands them."""
    out = []
    no_ref = moves_no_ref(wf)
    for jname, job in (wf.get("jobs") or {}).items():
        apps = app_tokens(job)
        perms = {"job": job_token(job), **apps}
        if no_ref and jname == "dispatch":
            if perms["job"].get("contents") == "write":
                out.append({"rule": "no-ref-contents-write", "where": jname,
                            "message": "no-ref-move dispatch job must not hold contents: write"})
            for sid, ap in apps.items():
                if ap.get("contents") == "write":
                    out.append({"rule": "no-ref-contents-write", "where": f"{jname} / {sid}",
                                "message": "no-ref-move dispatch job must not mint a contents: write App token"})
        for step in job.get("steps") or []:
            run = str(step.get("run") or "")
            env = {k: str(v) for k, v in (step.get("env") or {}).items()}
            label = f"{jname} / {step.get('name') or step.get('id')}"
            if "push" in run and _GIT_PUSH_RE.search(run):
                names = sorted({n for v in env.values() for n in tokens_in(v, apps)})
                if not any(perms[n].get("contents") == "write" and perms[n].get("workflows") == "write" for n in names):
                    out.append({"rule": "push-needs-workflows-write", "where": label,
                                "message": f"git push of a branch whose tree holds .github/workflows needs a token "
                                           f"with contents and workflows write; this step's tokens ({', '.join(names) or 'none'}) "
                                           f"have {[{n: perms[n]} for n in names]} (GitHub: 'workflows scope may be "
                                           f"required', run 48715017552)"})
            if "gh workflow run" in run and _GH_WORKFLOW_RUN_RE.search(run):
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
    wr_workflows = wr.get("workflows") or []
    wf_index = _workflow_name_index(root) if wr_workflows else {}
    for name in wr_workflows:
        path = wf_index.get(name)
        if path is None:
            out.append({"rule": "workflow-run-name", "message": f"on.workflow_run names '{name}', which no workflow "
                                                                f"in .github/workflows is called: the chain stops there"})
        else:
            names[path.name] = name
    loaded_targets: dict[Path, dict] = {}
    for jname, job in (wf.get("jobs") or {}).items():
        for step in job.get("steps") or []:
            run_text = str(step.get("run") or "")
            if "gh workflow run" not in run_text:
                continue
            for m in _GH_WORKFLOW_RUN_ARGS_RE.finditer(run_text):
                file = root / ".github/workflows" / m.group(1)
                if not file.is_file():
                    out.append({"rule": "dispatch-target", "message": f"{jname} dispatches {m.group(1)}, not in the tree"})
                    continue
                target = loaded_targets.get(file)
                if target is None:
                    target = sim.load_yaml(file)
                    loaded_targets[file] = target
                on_target = on_of(target)
                wd = on_target.get("workflow_dispatch")
                if wd is None and "workflow_dispatch" not in on_target:
                    out.append({"rule": "dispatch-target", "message": f"{m.group(1)} has no workflow_dispatch"})
                    continue
                declared = set(((wd or {}).get("inputs") or {}).keys())
                for key in _DISPATCH_F_RE.findall(m.group(2)):
                    if key not in declared:
                        out.append({"rule": "dispatch-input", "message": f"{jname} passes -f {key} to {m.group(1)}, "
                                                                         f"which declares no such input (HTTP 422)"})
                if target.get("name") not in wr_workflows:
                    out.append({"rule": "workflow-run-name", "message": f"{m.group(1)} ('{target.get('name')}') is "
                                                                        f"dispatched but not in on.workflow_run.workflows"})
    return out, names


def preconditions(wf: dict) -> list[tuple[str, str, str]]:
    """(ref var, path, text) of each `knows "$ref" PATH "TEXT"` in the dispatch job."""
    run = "\n".join(str(s.get("run") or "") for job in (wf.get("jobs") or {}).values() for s in job.get("steps") or [])
    return _KNOWS_RE.findall(run)


def check_preconditions(wf: dict, root: Path, overlay_root: Path | None = None) -> list[dict]:
    out = []
    file_cache: dict[Path, str | None] = {}
    for ref_var, path, text in preconditions(wf):
        file = (overlay_root / path) if (overlay_root is not None and ref_var == "overlay" and (overlay_root / path).is_file()) else (root / path)
        if file not in file_cache:
            file_cache[file] = file.read_text() if file.is_file() else None
        content = file_cache[file]
        if content is None or text not in content:
            out.append({"rule": "precondition", "message": f"{path} in this tree lacks {text!r}: the dispatch job "
                                                           f"refuses every commit from this tree"})
    return out


# ----------------------------------------------------------------- routes ----
def render_display_title(wf: dict, ref: str, inputs: dict[str, Any]) -> str:
    """Render a dispatched workflow's run-name (GitHub's workflow_run.display_title), falling back to name."""
    run_name = wf.get("run-name")
    fallback = str(wf.get("name") or "")
    if not run_name:
        return fallback
    ctx = {
        "github": {
            "event_name": "workflow_dispatch", "ref": ref, "ref_name": ref.rsplit("/", 1)[-1],
            "sha": TIP, "run_id": "1", "repository": OWNER_REPO, "repository_owner": "manaflow-ai",
            "event": {"inputs": inputs},
        },
        "inputs": inputs, "vars": {}, "secrets": {}, "env": {},
    }
    ev = expr.Evaluator(ctx)
    try:
        rendered = expr.to_string(expr.render(run_name, ev)).strip()
    except expr.ExprError:
        return fallback
    return rendered or fallback


# The source workflow's `name:`, what on.workflow_run.workflows filters on; not part of the github context.
WORKFLOW_KEY = "_source_workflow_name"


def workflow_run_event(workflow_name: str, file: str, conclusion: str, *, event: str = "workflow_dispatch",
                       branch: str = BRANCH, sha: str = TIP, title: str = "") -> dict:
    """A workflow_run event as GitHub sends it. workflow_run.name is the source run's name, its run-name when the
    source workflow has one (it equals display_title: run 49110159784 arrived as 'cmux-tui artifacts (RC Intel dry
    run)'), never the workflow's `name:`. Only the on.workflow_run.workflows filter matches the workflow's `name:`
    (WORKFLOW_KEY), and workflow_run.path is fixed by the file. A sim that sent the `name:` passed a job `if:`
    comparing workflow_run.name to it; live, that job was skipped (run 49114865697)."""
    title = title or workflow_name
    return {"event_name": "workflow_run", WORKFLOW_KEY: workflow_name, "event": {"workflow_run": {
        "name": title, "display_title": title, "path": f".github/workflows/{file}", "conclusion": conclusion,
        "event": event, "head_branch": branch, "head_sha": sha}}}


def route_events(names: dict[str, str], *, no_ref: bool = False) -> list[tuple[str, dict, set[str]]]:
    tui = names.get("cmux-tui-artifacts.yml", "cmux-tui artifacts")
    nightly = names.get("nightly.yml", "Nightly macOS build")
    files = {tui: "cmux-tui-artifacts.yml", nightly: "nightly.yml"}

    def wr(name, conclusion, event="workflow_dispatch", branch=BRANCH, title=""):
        return workflow_run_event(name, files[name], conclusion, event=event, branch=branch, title=title)

    if no_ref:
        tui_dry = f"{tui} (RC Intel dry run)"
        nightly_dry = "RC Intel dry run (rc_dry=intel)"
        return [
            ("schedule", {"event_name": "schedule", "event": {"schedule": "23 4 * * *"}}, {"dispatch"}),
            ("workflow_dispatch", {"event_name": "workflow_dispatch", "event": {"inputs": {"sha": ""}}}, {"dispatch"}),
            (f"{tui} green on feat-cmux-next (RC Intel dry run)",
             wr(tui, "success", branch="feat-cmux-next", title=tui_dry), {"build", "verdict"}),
            (f"{tui} red on feat-cmux-next (RC Intel dry run)",
             wr(tui, "failure", branch="feat-cmux-next", title=tui_dry), {"verdict"}),
            (f"{tui} green from a push to feat-cmux-next (RC Intel dry run)",
             wr(tui, "success", event="push", branch="feat-cmux-next", title=tui_dry), {"verdict"}),
            (f"{nightly} done on feat-cmux-next (RC Intel dry run)",
             wr(nightly, "success", branch="feat-cmux-next", title=nightly_dry), {"verdict"}),
            (f"{tui} green on feat-cmux-next (ordinary)",
             wr(tui, "success", branch="feat-cmux-next", title=tui), set()),
            (f"{nightly} done on feat-cmux-next (ordinary)",
             wr(nightly, "success", branch="feat-cmux-next", title=nightly), set()),
            (f"{tui} green on {BRANCH} (manual)", wr(tui, "success", branch=BRANCH), {"build", "verdict"}),
            (f"{nightly} done on {BRANCH} (manual)", wr(nightly, "success", branch=BRANCH), {"verdict"}),
        ]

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
        if gh.get(WORKFLOW_KEY, run["name"]) not in (spec.get("workflows") or []):
            return set()
        globs = spec.get("branches")
        if globs and not any(fnmatch.fnmatch(run["head_branch"], g.replace("**", "*")) for g in globs):
            return set()
    github = {"repository": OWNER_REPO, "repository_owner": "manaflow-ai", "ref": "refs/heads/feat-cmux-next",
              "run_id": "1", "sha": TIP, **{k: v for k, v in gh.items() if k != WORKFLOW_KEY}}
    ctx = {"github": github, "inputs": (gh["event"].get("inputs") or {}), "vars": {}, "secrets": {}, "env": {}}
    ev = expr.Evaluator(ctx, status={"success": lambda: True, "failure": lambda: False, "cancelled": lambda: False})
    return {j for j, job in (wf.get("jobs") or {}).items() if "if" not in job or expr.check_condition(job["if"], ev)}


def check_routes(wf: dict, names: dict[str, str]) -> list[dict]:
    out = []
    for label, gh, want in route_events(names, no_ref=moves_no_ref(wf)):
        got = jobs_for(wf, gh)
        if got != want:
            out.append({"rule": "route", "message": f"on {label}: jobs {sorted(got) or 'none'} run, the chain needs "
                                                    f"{sorted(want) or 'none'}"})
    return out


# ------------------------------------------------------------------ steps ----
def step_of(job: dict, pattern: str) -> dict | None:
    return next((s for s in job.get("steps") or [] if re.search(pattern, str(s.get("run") or ""))), None)


def run_step(root: Path, wf: dict, jname: str, step: dict, state: dict, extra: dict[str, str],
             overlay_root: Path | None = None) -> dict:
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
              "overlay_root": str(overlay_root) if overlay_root is not None else None,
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


def move_scenarios(root: Path, wf: dict, only: set[str] | None = None,
                   overlay_root: Path | None = None) -> list[dict]:
    job = wf["jobs"]["dispatch"]
    step = next((s for s in job["steps"] if s.get("id") == "move"), None)
    if step is None:
        return [{"rule": "move-step", "scenario": "-", "message": "the dispatch job has no step with id move"}]
    bound = 60 * float(job.get("timeout-minutes") or 360)
    scenarios = NO_REF_SCENARIOS if moves_no_ref(wf) else MOVE_SCENARIOS
    out = []
    for sc in scenarios:
        if only and sc["name"] not in only:
            continue
        state = {"tip": TIP, "branch": sc.get("branch"), "files": sc.get("files", {}), "app": sc.get("app", True),
                 "faults": {k: sc[k] for k in ("push", "fetch", "contents") if k in sc}}
        res = run_step(root, wf, "dispatch", step, state,
                       {"inputs": {"sha": sc.get("sha_input", "")}, "env": {"SHA_INPUT": sc.get("sha_input", "")}},
                       overlay_root=overlay_root)
        want, errs = sc["expect"], []
        if res["exit"] != want["exit"]:
            errs.append(f"exit {res['exit']}, want {want['exit']}")
        if "says" in want and want["says"] not in res["out"]:
            errs.append(f"does not say {want['says']!r}")
        if "not_says" in want and want["not_says"] in res["out"]:
            errs.append(f"says {want['not_says']!r} for a fault that is not that (a false refusal)")
        if "branch" in want and res["state"]["branch"] != want["branch"]:
            errs.append(f"{BRANCH} at {str(res['state']['branch'])[:12]}, want {str(want['branch'])[:12]}")
        if "pushed" in want and len(res["state"]["pushed"]) != want["pushed"]:
            errs.append(f"pushed {len(res['state']['pushed'])} ref(s), want {want['pushed']}")
        if "sha" in want and res["outputs"].get("sha") != want["sha"]:
            errs.append(f"output sha {str(res['outputs'].get('sha'))[:12]}, want {want['sha'][:12]}")
        if res["seconds"] > bound:
            errs.append(f"{res['seconds']:.0f} s on the virtual clock, past the job's {bound:.0f} s timeout")
        tail = [ln for ln in res["out"].splitlines() if "::error" in ln or "::notice" in ln][-2:]
        out.append({"scenario": sc["name"], "replays": sc.get("replays"), "exit": res["exit"],
                    "virtual_s": res["seconds"], "errors": errs, "said": tail,
                    "rule": "move-step", "message": f"{sc['name']}: " + "; ".join(errs) if errs else ""})
    return out


# ------------------------------------------------------------------ chain ----
def simulate(root: Path, workflow: Path, run_id: str, ref: str, inputs: dict, jobs: dict | None = None,
             overlay_root: Path | None = None) -> dict:
    sc = sim.deep_merge(sim.load_scenario(sim.SCENARIOS / "_baseline.json"),
                        {"runs": [{"id": run_id, "event": "workflow_dispatch", "ref": ref, "sha": TIP, "at": 0,
                                   "inputs": inputs, **({"jobs": jobs} if jobs else {})}]})
    decide_path = None
    if overlay_root is not None:
        cand = overlay_root.resolve() / "scripts/ci/nightly-steps/decide.cjs"
        if cand.is_file():
            decide_path = cand
    s = sim.Sim(sim.load_yaml(workflow), sc, root.resolve(), decide_path=decide_path)
    s.simulate()
    return s.report()["runs"][0]


# cmux-tui artifacts' tree-preflight on a dispatch: a fresh tree this run builds (what the live 12-10 dry runs got).
TUI_PREFLIGHT = {"tree-preflight": {"result": "success", "outputs": {
    "run_macos": "true", "owns_key": "true", "tree_ready": "false", "darwin_builder": "mac", "key": "k",
    "daemon_tests": "false"}}}


def check_chain(root: Path, wf: dict, names: dict[str, str],
                overlay_root: Path | None = None) -> tuple[list[dict], list[str]]:
    out, story = [], []
    no_ref = moves_no_ref(wf)
    job = wf["jobs"]["dispatch"]
    move = next(s for s in job["steps"] if s.get("id") == "move")
    res = run_step(root, wf, "dispatch", move, {"tip": TIP, "branch": OLD}, {"env": {"SHA_INPUT": ""}},
                   overlay_root=overlay_root)
    if res["exit"] != 0:
        # Named, then the rest of the chain runs as if the check/move succeeded: the tree's own breaks still show.
        last = [ln for ln in res["out"].splitlines() if ln.strip()][-1:] or [""]
        out.append({"rule": "chain", "message": f"dispatch: the move step failed: {last[0][-300:]}"})
        sha = TIP
        story.append(f"dispatch: the move failed; the rest runs as if target were at {sha[:12]}")
    else:
        sha = res["outputs"].get("sha", "")
        if no_ref and res["state"]["pushed"]:
            out.append({"rule": "chain", "message": f"dispatch: no-ref-move workflow pushed {res['state']['pushed']}"})
        verb = "checked feat-cmux-next tip" if no_ref else f"moved {BRANCH} to"
        story.append(f"dispatch: {verb} {sha[:12]} ({res['seconds']:.0f} s virtual)")
    step = step_of(job, r"gh workflow run")
    res = run_step(root, wf, "dispatch", step, {"tip": TIP, "branch": sha},
                   {"steps": {"move": {"outputs": {"sha": sha}}}}, overlay_root=overlay_root)
    sent = res["state"]["dispatched"]
    if res["exit"] != 0 or not sent:
        return out + [{"rule": "chain", "message": f"dispatch: no dispatch ({res['out'].strip()[-300:]})"}], story
    d = sent[0]
    story.append(f"dispatch: {d['workflow']} on {d['ref']} with {d['inputs']}")
    tui_path = root / ".github/workflows" / d["workflow"]
    tui_wf = sim.load_yaml(tui_path)
    inputs = {k: (v == "true" if v in ("true", "false") else v) for k, v in d["inputs"].items()}
    tui_ref = f"refs/heads/{d['ref']}"
    tui = simulate(root, tui_path, "tui", tui_ref, inputs, TUI_PREFLIGHT, overlay_root=overlay_root)
    errors = [a for a in tui["annotations"] if a["level"] == "error"]
    story.append(f"{d['workflow']}: {tui['conclusion']} ({len(errors)} error annotation(s))")
    for a in errors:
        out.append({"rule": "chain", "message": f"{d['workflow']} on {d['ref']}: {a['job']} / {a['step']}: {a['message']}"})
    if tui["conclusion"] != "success":
        return out + [{"rule": "chain", "message": f"{d['workflow']} on {d['ref']} concludes {tui['conclusion']}"}], story
    tui_name = tui_wf.get("name")
    tui_title = render_display_title(tui_wf, tui_ref, inputs)
    gh = workflow_run_event(tui_name, d["workflow"], "success", branch=d["ref"], sha=sha, title=tui_title)
    if "build" not in jobs_for(wf, gh):
        return out + [{"rule": "chain", "message": f"the build job does not start on {tui_name} green on {d['ref']} (title {tui_title!r})"}], story
    build = wf["jobs"]["build"]
    step = step_of(build, r"gh workflow run")
    res = run_step(root, wf, "build", step, {"tip": TIP, "branch": sha},
                   {"event": gh["event"], "env": {"BRANCH": d["ref"], "SHA": sha}}, overlay_root=overlay_root)
    sent = res["state"]["dispatched"]
    if res["exit"] != 0 or not sent:
        return out + [{"rule": "chain", "message": f"build: no dispatch ({res['out'].strip()[-300:]})"}], story
    n = sent[0]
    story.append(f"build: {n['workflow']} on {n['ref']} with {n['inputs']}" if n["inputs"] else f"build: {n['workflow']} on {n['ref']}")
    nightly_path = root / ".github/workflows" / n["workflow"]
    nightly_wf = sim.load_yaml(nightly_path)
    nightly_ref = f"refs/heads/{n['ref']}"
    nightly = simulate(root, nightly_path, "rc", nightly_ref, n["inputs"], overlay_root=overlay_root)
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
    nightly_title = render_display_title(nightly_wf, nightly_ref, n["inputs"])
    gh_n = workflow_run_event(nightly_wf.get("name"), n["workflow"], nightly["conclusion"], branch=n["ref"], sha=sha,
                              title=nightly_title)
    if "verdict" not in jobs_for(wf, gh_n):
        out.append({"rule": "chain", "message": f"the verdict job does not start when the nightly on {n['ref']} completes (title {nightly_title!r})"})
    else:
        story.append("verdict: starts")
    return out, story


def run_all(root: Path, wf: dict, overlay_root: Path | None = None) -> tuple[list[dict], list[dict], list[str]]:
    findings, names = check_triggers(wf, root)
    findings += check_routes(wf, names)
    findings += check_preconditions(wf, root, overlay_root=overlay_root)
    findings += check_tokens(wf)
    moves = move_scenarios(root, wf, overlay_root=overlay_root)
    findings += [m for m in moves if m["errors"]]
    chain, story = check_chain(root, wf, names, overlay_root=overlay_root)
    return findings + chain, moves, story


def key_of(finding: dict) -> str:
    return f"{finding['rule']}|{finding.get('where', '')}|{_SHA_MASK_RE.sub('SHA', finding['message'])}"


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["--stub"]:
        return stub_main(argv[1], argv[2:])
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", type=Path, default=REPO, help="the tree a dry run targets (default: this repo)")
    ap.add_argument("--overlay-root", type=Path, default=None,
                    help="optional ci-infra/stable overlay tree for $overlay reads and decide.cjs")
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
    overlay_root = args.overlay_root.resolve() if args.overlay_root is not None else None
    wf = sim.load_yaml(args.workflow or root / WORKFLOW)
    findings, moves, story = run_all(root, wf, overlay_root=overlay_root)
    known: set[str] = set()
    base_wf = sim.load_yaml(args.baseline_workflow) if args.baseline_workflow else wf
    if findings and args.baseline_root is not None:
        known = {key_of(f) for f in run_all(args.baseline_root.resolve(), base_wf, overlay_root=overlay_root)[0]}
    elif findings and (args.baseline_rev or args.baseline_workflow):
        if args.baseline_rev:
            with tempfile.TemporaryDirectory(prefix="rc-dry-base-") as tmp:
                subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "--detach", tmp, args.baseline_rev],
                               check=True)
                try:
                    known = {key_of(f) for f in run_all(Path(tmp), base_wf, overlay_root=overlay_root)[0]}
                finally:
                    subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", tmp], check=False)
        else:
            known = {key_of(f) for f in run_all(root, base_wf, overlay_root=overlay_root)[0]}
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
