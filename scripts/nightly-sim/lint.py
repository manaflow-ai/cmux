#!/usr/bin/env python3
"""nightly-sim lint: the structural mistakes that make a nightly skip or fail with no error in the workflow file.

Rules (each one a class of break the expression evaluator in expr.py makes precise):
- needs-missing: `needs:` names a job the workflow does not have (GitHub refuses the whole file).
- needs-not-direct: an expression reads `needs.X...` in a job that does not list X in its own `needs:`. GitHub's
  needs context holds direct needs only, so the read is null and the condition silently goes one way.
- output-undefined: `needs.X.outputs.Y` where job X declares no output Y: always null.
- step-undefined: `steps.S...` where S is no earlier step id of the same job (or, in job outputs, of the job): null.
- script-missing: a step starts a script (bash X, python3 X, ./X) that is not in the tree, with no `[ -f ]` guard:
  the runner exits 127 (bash) or 2 (python), as "Claim the whole Mac for signing" did.
- script-before-checkout: in a job whose root checkout is skipped on self-hosted runners
  (`runner.environment != 'self-hosted'`), a step starts a workspace-relative script (scripts/X, ./scripts/X) before
  the self-hosted root checkout puts the tree there. The file is in the tree, but not yet in that runner's workspace:
  exit 127, as "Adopt the Nightly build source reservation" did. Start it from
  .publish-tooling/ or $PUBLISH_TOOLING/ instead, or guard it with `[ -f ]`.
- script-not-checked-out: a step starts a workspace-relative script (scripts/X) that is in the tree, but a root
  checkout the step can follow is sparse and its list leaves X out: exit 127, as decide's "Read the Node pins"
  (inline-01) did on nightly-next on 2026-12-11 (run 48679416459). Add X to that checkout's sparse-checkout list.
- action-missing: a `uses: ./...` local action or reusable workflow that is not in the tree.
- Every other .github/workflows/nightly*.yml or nightly*.yaml is read for script-missing and action-missing too (sibling_findings):
  a PR that removes or moves a script any nightly workflow starts fails here, not at the next nightly.
- label-not-live (with --runners or --runners-gh): a literal runs-on label no live runner carries.
- cms-default-keychain, git-net-unbounded (hazards.py): host-environment breaks in the text the steps run (a profile
  decode that needs a default keychain; a git network read with no time bound in a step with no timeout-minutes).
- actionlint (with --actionlint BIN): actionlint's findings for this file, reported; they fail the lint only with
  --actionlint-strict (workflow-file-lint.yml already gates new actionlint findings).

Usage: lint.py [--workflow .github/workflows/nightly.yml] [--root REPO] [--runners FILE|--runners-gh]
       [--actionlint BIN] [--json]. Exit 1 on any finding of the rules above.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import posixpath
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import expr  # noqa: E402
import hazards  # noqa: E402
import sim  # noqa: E402

NEEDS_REF = re.compile(r"\bneeds\.([A-Za-z0-9_-]+)(?:\.outputs\.([A-Za-z0-9_-]+))?")
STEPS_REF = re.compile(r"\bsteps\.([A-Za-z0-9_-]+)\.")


def expressions(value, where=""):
    """(where, expression text) for every expression under value: `if:` values whole, `${{ }}` pieces elsewhere."""
    if isinstance(value, dict):
        for k, v in value.items():
            if k == "if" and isinstance(v, (str, bool)):
                text = expr.condition_text(v)
                if text:
                    yield f"{where}.if", text
            else:
                yield from expressions(v, f"{where}.{k}")
    elif isinstance(value, list):
        for i, v in enumerate(value):
            yield from expressions(v, f"{where}[{i}]")
    elif isinstance(value, str) and "${{" in value:
        for is_expr, text in expr._pieces(value):
            if is_expr:
                yield where, text


def literal_labels(runs_on) -> set[str]:
    out = set()
    if isinstance(runs_on, list):
        for v in runs_on:
            out |= literal_labels(v)
    elif isinstance(runs_on, dict):
        out |= literal_labels(runs_on.get("labels", []))
    elif isinstance(runs_on, str):
        if "${{" not in runs_on:
            out.add(runs_on)
        else:
            for is_expr, text in expr._pieces(runs_on):
                if not is_expr:
                    continue
                for kind, value in expr.tokenize(text):
                    if kind == "str" and re.fullmatch(r"[a-z0-9][a-z0-9._-]*", value or "") and "-" in value \
                            and value not in ("manaflow-ai",) and not value.startswith(("refs", "nightly-next")):
                        out.add(value)
    return out


SELF_HOSTED_SKIP = re.compile(r"runner\.environment\s*!=\s*'self-hosted'")
SELF_HOSTED_ONLY = re.compile(r"runner\.environment\s*==\s*'self-hosted'")


def _root_checkout(step: dict) -> bool:
    """A step that checks this repository out at the workspace root (no `path:`)."""
    if (step.get("with") or {}).get("path"):
        return False
    uses = step.get("uses") or ""
    if uses:
        return "checkout" in uses
    # A run: step checks the tree out only as the warm checkout of a self-hosted runner ("Checkout build ref (warm
    # nightly-next builder)"); "Bring the mirror-checkout action" and the like put no tree at the root.
    return ("checkout" in (step.get("name") or "").lower() and bool(step.get("run"))
            and bool(SELF_HOSTED_ONLY.search(str(step.get("if") or ""))))


def before_self_hosted_checkout(job: dict):
    """(index, step, path) for each workspace-relative script a step starts on a self-hosted runner before any
    root checkout has run there. Only jobs with a root checkout gated off self-hosted runners are read: there the
    tree reaches the workspace root later (a warm checkout), so every bare scripts/ path before it is missing."""
    steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
    gated = False
    for i, step in enumerate(steps):
        cond = str(step.get("if") or "")
        if _root_checkout(step):
            if SELF_HOSTED_SKIP.search(cond):
                gated = True
                continue
            return  # a root checkout that runs on self-hosted runners too (or only there): the tree is in place
        if not gated:
            continue
        for path, _code, guarded in sim.scripts_invoked(step.get("run") or ""):
            bare = path[2:] if path.startswith("./") else path
            if bare.startswith("scripts/") and not guarded:
                yield i, step, path



def _sparse_cover(step: dict):
    """What a root checkout step puts in the workspace: None for the whole tree, else (patterns, cone)."""
    w = step.get("with") or {}
    raw = w.get("sparse-checkout")
    if not raw:
        return None
    if isinstance(raw, str) and "${{" in raw:
        # A runtime expression can select a sparse list or the empty string (a full checkout). Treating
        # the expression itself as a pattern makes every later script look absent. Keep literal path
        # alternatives when there is no full-checkout branch. An unknown expression is safest as full.
        if re.search(r"\|\|\s*['\"]{2}", raw):
            return None
        paths = [value for value in re.findall(r"['\"]([^'\"]+)['\"]", raw)
                 if "/" in value or value.startswith(".")]
        if not paths:
            return None
        raw = "\n".join(paths)
    pats = [p.strip() for p in str(raw).splitlines() if p.strip() and not p.strip().startswith("#")]
    cone = str(w.get("sparse-checkout-cone-mode", "true")).strip().lower() != "false"
    return (tuple(pats), cone)


def _inherit_run_defaults(wf: dict, job: dict) -> dict:
    """GitHub resolves a run step's directory step, then job defaults.run, then workflow defaults.run."""
    wd = ((wf.get("defaults") or {}).get("run") or {}).get("working-directory")
    if wd is None or ((job.get("defaults") or {}).get("run") or {}).get("working-directory") is not None:
        return job
    defaults = dict(job.get("defaults") or {})
    defaults["run"] = {**(defaults.get("run") or {}), "working-directory": wd}
    return {**job, "defaults": defaults}


def _working_directory(job: dict, step: dict) -> str | None:
    """Return a literal workspace-relative working directory ("" for the workspace root), or None
    when it is decided at run time (another expression or variable), which this lint cannot read."""
    raw = step.get("working-directory")
    if raw is None:
        raw = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
    if not isinstance(raw, str) or not raw.strip():
        return ""
    raw = raw.strip()
    # `${{ github.workspace }}/webviews` and `$GITHUB_WORKSPACE/webviews` are the workspace plus a
    # stable suffix. Any other expression or variable is decided at run time: no claim either way.
    for ws in ("$GITHUB_WORKSPACE", "${GITHUB_WORKSPACE}"):
        if raw == ws or raw.startswith(ws + "/"):
            raw = raw[len(ws):]
    if raw.startswith("${{"):
        expr, _, suffix = raw[3:].partition("}}")
        if expr.strip() != "github.workspace":
            return None
        raw = suffix.strip()
    if "$" in raw:
        return None
    return raw.strip("/")


def _script_repo_path(job: dict, step: dict, path: str) -> str | None:
    """Resolve a workspace-relative script against the step's working directory."""
    rel = sim.repo_path(path)
    if not rel:
        return None
    absolute = path.startswith(("$GITHUB_WORKSPACE/", "${GITHUB_WORKSPACE}/", ".publish-tooling/",
                                ".nightly-next-deltas/", ".nightly-signing-control/", "$PUBLISH_TOOLING/",
                                "${PUBLISH_TOOLING}/"))
    directory = "" if absolute else _working_directory(job, step)
    if directory is None:
        return None
    # A step that runs inside a checkout of this repository (actions/checkout `path:` with no `repository:`, as
    # pr-router's route job does in .ci-sparse/pr-router-route) resolves from the repository root.
    for co in sorted(_checkout_dirs(job), key=len, reverse=True):
        if directory == co or directory.startswith(co + "/"):
            directory = directory[len(co) + 1:]
            break
    else:
        # ci-infra and red-checks scripts are laid into these workspace-local checkouts by an artifact step.
        # They are intentionally absent from the repository tree, so the repository-path lint cannot judge them.
        if directory in (".nightly-next-deltas", ".red-checks-src") or directory.startswith((
                ".ci-sparse/", ".nightly-next-deltas/", ".red-checks-src/", ".ui-shells-scenes")):
            return None
    return posixpath.normpath(posixpath.join(directory, rel)) if directory else rel



def _covered(rel: str, cover) -> bool:
    if cover is None:
        return True
    pats, cone = cover
    if cone:
        if "/" not in rel:
            return True  # cone mode always has the root's files
        if any(rel == p.strip("/") for p in pats):
            return True  # actions/checkout accepts an exact file alongside cone directories
        return any(rel.startswith(p.strip("/") + "/") for p in pats)
    hit = False
    for p in pats:
        neg = p.startswith("!")
        q = p[1:] if neg else p
        q = q.lstrip("/")
        if q.endswith("/"):
            m = rel.startswith(q) or (q.endswith("*/") and False)
        else:
            m = fnmatch.fnmatch(rel, q) or rel.startswith(q + "/") or ("/" not in q and fnmatch.fnmatch(rel.rsplit("/", 1)[-1], q))
        if m:
            hit = not neg
    return hit


def _laid_scripts_ci(step: dict) -> str | None:
    """The workspace directory where this step lays cmux-infra's ci-stable scripts (RFD 0284)."""
    uses, w = str(step.get("uses") or ""), step.get("with") or {}
    path = _working_directory({}, {"working-directory": str(w.get("path") or ".")})
    if path is None:
        return None
    path = posixpath.normpath(path)
    if uses.startswith("actions/download-artifact@") and str(w.get("pattern", "")).startswith("ci-infra-overlay-"):
        return path if path == "scripts/ci" or path.endswith("/scripts/ci") else None
    action = uses.split("@", 1)[0]
    if not action.startswith(("./", "manaflow-ai/cmux/")):
        return None
    if action.endswith("/.github/actions/ci-infra-stable"):
        return posixpath.normpath(posixpath.join(path, "scripts/ci"))
    if action.endswith("/.github/actions/ci-infra-lay") and w.get("what", "scripts") == "scripts":
        return path if path == "scripts/ci" or path.endswith("/scripts/ci") else None
    return None


_PREFETCH_LIST = re.compile(r"prefetch-sparse-checkout\.sh\s*<\s*(\S+)")


def _widen(cover, dirs):
    """cover after a step lays more of the tree: None stays the whole tree."""
    if cover is None or not dirs:
        return cover
    pats, cone = cover
    extra = tuple(d.strip("/") if cone else "/" + d.strip("/") + ("/" if not d.endswith("*") and "." not in d.rsplit("/", 1)[-1] else "")
                  for d in dirs)
    return (pats + extra, cone)


def _laid_paths(step: dict, root: Path | None) -> list[str]:
    """Workspace paths a non-checkout step puts in place after a sparse checkout.

    actions/download-artifact with a repo-relative `path:` lays that directory (RFD 0284's "Lay ci-stable
    scripts/ci" step); `prefetch-sparse-checkout.sh < LIST` widens the sparse checkout by LIST's patterns.
    """
    uses = step.get("uses") or ""
    w = step.get("with") or {}
    if "download-artifact" in uses:
        path = str(w.get("path") or "").strip()
        if path and "${{" not in path and not path.startswith(("/", "~", "..")):
            return [path.removeprefix("./")]
        return []
    out: list[str] = []
    if root is not None:
        for listed in _PREFETCH_LIST.findall(step.get("run") or ""):
            f = root / listed.removeprefix("./")
            if f.is_file():
                out += [ln.strip() for ln in f.read_text().splitlines()
                        if ln.strip() and not ln.strip().startswith(("#", "!"))]
    return out


def not_checked_out(job: dict, root: Path | None = None):
    """(index, step, path, checkout name) for each scripts/ path a step starts that some sparse root checkout the
    step can follow leaves out. A conditional checkout is one alternative next to the state before it; an
    unconditional one replaces every alternative. Before any root checkout nothing is judged here
    (script-before-checkout reads that)."""
    alts: list = []  # each: (cover, checkout step name)
    for i, step in enumerate(s for s in job.get("steps") or [] if isinstance(s, dict)):
        if _root_checkout(step):
            new = (_sparse_cover(step) if step.get("uses") else None, step.get("name") or f"step {i}")
            alts = [new] if not step.get("if") else alts + [new]
            continue
        if not alts:
            continue
        # The base's lays (download-artifact path, prefetch list) and the PR's ci-infra-stable action (RFD 0284 step 3).
        laid = _laid_paths(step, root) + [d for d in (_laid_scripts_ci(step),) if d]
        if laid:
            alts = [(_widen(cover, laid), who) for cover, who in alts]
        for path, _code, guarded in sim.scripts_invoked(step.get("run") or ""):
            rel = _script_repo_path(job, step, path)
            if guarded or not rel:
                continue
            for cover, who in alts:
                if not _covered(rel, cover):
                    yield i, step, path, who
                    break


def _declared_outputs(job: dict, root: Path, cache: dict[str, set[str]]) -> set[str]:
    """Outputs declared on a job itself, or on on.workflow_call.outputs for a local reusable workflow call."""
    outputs = set((job.get("outputs") or {}).keys())
    uses = job.get("uses")
    if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
        if uses not in cache:
            called = root / uses[2:]
            wf_outputs: set[str] = set()
            if called.exists():
                try:
                    called_wf = sim.load_yaml(called)
                except Exception:  # noqa: BLE001
                    called_wf = None
                if isinstance(called_wf, dict):
                    on = called_wf.get("on", called_wf.get(True))
                    if isinstance(on, dict):
                        wc = on.get("workflow_call")
                        if isinstance(wc, dict):
                            wf_outputs = set((wc.get("outputs") or {}).keys())
            cache[uses] = wf_outputs
        outputs |= cache[uses]
    return outputs


def _checkout_dirs(job: dict | None) -> set[str]:
    """Workspace directories a job checks this repository out into (`actions/checkout` with `path:`)."""
    out = set()
    for st in (job or {}).get("steps") or []:
        if isinstance(st, dict) and "checkout" in str(st.get("uses") or ""):
            w = st.get("with") or {}
            if w.get("path") and not w.get("repository"):
                out.add(str(w["path"]).removeprefix("./").strip("/"))
    return out

def _from_ci_overlay(job: dict, step: dict, i: int, path: str) -> bool:
    rel = sim.repo_path(path)
    if rel is None or not rel.startswith("scripts/ci/"):
        return False
    directory = "" if path.startswith(("$GITHUB_WORKSPACE/", "${GITHUB_WORKSPACE}/")) else _working_directory(job, step)
    if directory is None:
        return False
    workspace_path = posixpath.normpath(posixpath.join(directory, rel))
    for earlier in reversed((job.get("steps") or [])[:i]):
        if not isinstance(earlier, dict):
            continue
        laid = _laid_scripts_ci(earlier)
        if laid and workspace_path.startswith(laid + "/"):
            return True
        if _root_checkout(earlier):
            break
        if str(earlier.get("uses") or "").startswith("actions/checkout@"):
            checkout = str((earlier.get("with") or {}).get("path") or "").removeprefix("./").rstrip("/")
            if checkout and workspace_path.startswith(checkout + "/"):
                break
    return False


def missing_scripts(job: dict, step: dict, i: int, root: Path, missing: set[str] = frozenset()):
    """Find literal script invocations that fail because the repository file is absent."""
    for path, code, guarded in sim.scripts_invoked(step.get("run") or ""):
        rel = _script_repo_path(job, step, path)
        if rel and not guarded and (rel in missing or
                (not (root / rel).exists() and not _from_ci_overlay(job, step, i, path))):
            yield f"step {step.get('name') or i!r} runs {path}, not in the tree: exit {code} at run time"


def lint(wf: dict, root: Path, live: list[str] | None, missing: set[str] = frozenset()) -> list[dict]:
    findings = []
    jobs = {k: _inherit_run_defaults(wf, v) for k, v in wf["jobs"].items() if isinstance(v, dict)}
    reusable_outputs: dict[str, set[str]] = {}

    def add(rule, job, message):
        findings.append({"rule": rule, "job": job, "message": message})

    for name, job in jobs.items():
        needs = sim.Sim._needs_of(job)
        for n in needs:
            if n not in jobs:
                add("needs-missing", name, f"needs {n!r}, which is not a job of this workflow")
        step_ids = [s.get("id") for s in job.get("steps") or [] if isinstance(s, dict)]
        # job-level expressions (if, runs-on, outputs, env, concurrency, with) and step expressions
        for where, text in expressions({k: v for k, v in job.items() if k != "steps"}, name):
            for m in NEEDS_REF.finditer(text):
                x, y = m.group(1), m.group(2)
                if x == "*" or x not in jobs and x in ("result", "outputs"):
                    continue
                if x not in needs:
                    add("needs-not-direct", name, f"{where}: reads needs.{x} but {name} does not need {x} "
                                                  "(GitHub's needs context has direct needs only: always null)")
                elif y and y not in _declared_outputs(jobs[x], root, reusable_outputs):
                    add("output-undefined", name, f"{where}: needs.{x}.outputs.{y}: {x} declares no output {y}")
            if where.startswith(f"{name}.outputs"):
                for m in STEPS_REF.finditer(text):
                    if m.group(1) not in step_ids:
                        add("step-undefined", name, f"{where}: steps.{m.group(1)} is no step id of {name}")
        seen: list[str] = []
        for i, step in enumerate(job.get("steps") or []):
            if not isinstance(step, dict):
                continue
            for where, text in expressions(step, f"{name}.steps[{i}]"):
                for m in NEEDS_REF.finditer(text):
                    x, y = m.group(1), m.group(2)
                    if x not in needs:
                        add("needs-not-direct", name, f"{where}: reads needs.{x} but {name} does not need {x}")
                    elif y and y not in _declared_outputs(jobs[x], root, reusable_outputs):
                        add("output-undefined", name, f"{where}: needs.{x}.outputs.{y}: {x} declares no output {y}")
                for m in STEPS_REF.finditer(text):
                    if m.group(1) not in seen:
                        later = m.group(1) in step_ids
                        add("step-undefined", name, f"{where}: steps.{m.group(1)} is "
                                                    f"{'a later step' if later else 'no step id of ' + name}: null here")
            for msg in missing_scripts(job, step, i, root, missing):
                add("script-missing", name, msg)
            if step.get("id"):
                seen.append(step["id"])
        for i, step, path, who in not_checked_out(job, root):
            add("script-not-checked-out", name, f"step {step.get('name') or i!r} runs {path}, which the sparse "
                                                f"checkout {who!r} leaves out: exit 127 at run time; add "
                                                f"/{path.removeprefix('./')} to its sparse-checkout list")
        for i, step, path in before_self_hosted_checkout(job):
            add("script-before-checkout", name, f"step {step.get('name') or i!r} runs {path} before the self-hosted "
                                                "root checkout: a self-hosted runner's workspace has no such file yet "
                                                "(exit 127); start it from .publish-tooling/ or $PUBLISH_TOOLING/")
        if live is not None:
            for label in sorted(literal_labels(job.get("runs-on"))):
                if re.fullmatch(r"(ubuntu|macos|windows)-[\w.-]+", label):
                    continue  # GitHub-hosted: the fork branch of a runs-on, never a self-hosted label
                if not any(fnmatch.fnmatch(label, pat) for pat in live):
                    add("label-not-live", name, f"runs-on can name {label!r}; no live runner carries it")
    return findings


def action_missing(wf: dict, root: Path):
    """(job, message) for each `uses: ./path` (a step's local action, a job's reusable workflow) not in the tree."""
    for name, job in (wf.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        refs = [job.get("uses")] + [s.get("uses") for s in job.get("steps") or [] if isinstance(s, dict)]
        for uses in refs:
            if not isinstance(uses, str) or not uses.startswith("./") or "${{" in uses:
                continue
            target = root / uses[2:]
            ok = target.exists() if uses.startswith("./.github/workflows/") else \
                any((target / n).exists() for n in ("action.yml", "action.yaml"))
            if not ok:
                yield name, f"uses {uses}, not in the tree: the job fails to start"


def sibling_findings(root: Path, skip: Path, live=None) -> list[dict]:
    """Every other .github/workflows/nightly*.yml, read for the rules that need no job graph of nightly.yml: a script
    its steps start, or a local action it uses, that a PR removed or moved (the runner exits 127 / refuses the job).
    Leo, 2026-12-11: "the nightly reads scripts that aren't guaranteed to be on the build host": the lint read
    nightly.yml only, so a script only nightly-sign.yml or nightly-next-*.yml starts could vanish unseen."""
    out = []
    workflows = root / ".github" / "workflows"
    for f in sorted(p for p in workflows.glob("nightly*") if p.suffix in (".yml", ".yaml")):
        if f.resolve() == skip.resolve():
            continue
        try:
            w = sim.load_yaml(f)
        except Exception as e:  # noqa: BLE001
            out.append({"rule": "workflow-unreadable", "job": f.name, "message": f"{f.name}: {e}"})
            continue
        if not isinstance(w, dict) or not isinstance(w.get("jobs"), dict):
            continue
        # These checks do not need expressions, reusable output loading, or checkout graph analysis.
        for name, job in w["jobs"].items():
            if not isinstance(job, dict):
                continue
            for i, step in enumerate(job.get("steps") or []):
                if isinstance(step, dict):
                    for msg in missing_scripts(_inherit_run_defaults(w, job), step, i, root):
                        out.append({"rule": "script-missing", "job": f"{f.name}:{name}", "message": msg})
        for job, msg in action_missing(w, root):
            out.append({"rule": "action-missing", "job": f"{f.name}:{job}", "message": msg})
    return out


def live_labels_from_gh() -> list[str] | None:
    # One bounded page per call through scripts/ci/gh_pages.py, never gh's paginate flag (tests/test_gh_pages.py).
    try:
        out = subprocess.run([sys.executable, str(HERE.parent / "ci" / "gh_pages.py"),
                              "repos/manaflow-ai/cmux/actions/runners"],
                             capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0:
        return None
    try:
        runners = json.loads(out.stdout)
    except ValueError:
        return None
    return sorted({label["name"] for r in runners if isinstance(r, dict) and r.get("status") == "online"
                   for label in r.get("labels") or [] if isinstance(label, dict) and label.get("name")})


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--workflow", type=Path, default=sim.DEFAULT_WORKFLOW)
    ap.add_argument("--root", type=Path, default=sim.REPO)
    ap.add_argument("--runners", type=Path, help="live runner labels: JSON list or one per line (globs allowed)")
    ap.add_argument("--runners-gh", action="store_true", help="read online runners' labels with gh (needs admin)")
    ap.add_argument("--actionlint", help="actionlint binary")
    ap.add_argument("--actionlint-strict", action="store_true")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    wf = sim.load_yaml(args.workflow)
    live = None
    if args.runners:
        text = args.runners.read_text()
        live = json.loads(text) if text.lstrip().startswith("[") else text.split()
    elif args.runners_gh:
        live = live_labels_from_gh()
        if live is None:
            print("label-not-live: not checked (gh could not list the repository's runners)", file=sys.stderr)
    findings = lint(wf, args.root.resolve(), live)
    findings += hazards.hazards(wf, args.root.resolve())
    # The reusable workflows it calls, each read the same way.
    for job_name, job in wf["jobs"].items():
        uses = job.get("uses") if isinstance(job, dict) else None
        if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
            called = args.root.resolve() / uses[2:]
            if not called.exists():
                findings.append({"rule": "needs-missing", "job": job_name, "message": f"calls {uses}, not in the tree"})
                continue
            for f in lint(sim.load_yaml(called), args.root.resolve(), live):
                f["job"] = f"{called.name}:{f['job']}"
                findings.append(f)
    for job, msg in action_missing(wf, args.root.resolve()):
        findings.append({"rule": "action-missing", "job": job, "message": msg})
    findings += sibling_findings(args.root.resolve(), args.workflow)
    notes = []
    if args.actionlint:
        proc = subprocess.run([args.actionlint, "-no-color", "-oneline", str(args.workflow)], capture_output=True,
                              text=True)
        for line in proc.stdout.splitlines():
            notes.append(line)
            if args.actionlint_strict:
                findings.append({"rule": "actionlint", "job": "", "message": line})
    if args.json:
        print(json.dumps({"findings": findings, "actionlint": notes}, indent=1))
    else:
        for f in findings:
            print(f"{f['rule']}: [{f['job']}] {f['message']}")
        for n in notes:
            print(f"actionlint (info): {n}")
        print(f"nightly-sim lint: {len(findings)} finding(s) in {args.workflow}")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
