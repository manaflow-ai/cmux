#!/usr/bin/env python3
"""Every scripts/ci file a workflow runs comes from the ci-stable overlay, now that cmux carries no copy.

RFD 0284 step 3. Leo, 2026-12-08: "we should have better solutions which dont require this sync ceremony". cmux
no longer tracks cmux-infra's scripts/ci (only the files in TRACKED below); every job gets it at run time from the
ci-infra-overlay artifact ("Lay ci-stable scripts/ci (RFD 0284)") or, in nightly.yml, from its own
"Run cmux-infra's CI scripts at ci-stable" step. Before the deletion a job with no overlay quietly ran cmux's copy;
after it, that job dies on a missing file. This guard is the detector for that class across every workflow and the
composite actions they call (tests/test_nightly_sparse_checkout_scripts.py, which found seven such nightly steps in
#79972, covers the sparse checkouts inside nightly.yml). It refuses:

- a step that runs scripts/ci after a cmux checkout with no overlay since that checkout that covers the step: an
  unconditional lay, or one with the step's own condition, at the checkout the step reads from;
- a nightly.yml checkout the overlay step cannot find: its sparse list must include scripts/ci/language_boundaries.py,
  the one scripts/ci file cmux still tracks, which the step needs to find and accept the directory
  (`find -path '*/scripts/ci'`, then a file name both trees share);
- a step that reads a scripts/ci file out of a cmux commit (git show/archive/cat-file, `git checkout SHA --`, the
  contents API): commits no longer carry it (an archive of the whole directory only brings the marker below, and the
  overlay after it does the rest);
- a tracked file under scripts/ci other than TRACKED;
- a scripts/ci path a workflow or action names that the overlay does not have (checked when the overlay is laid,
  as in CI; locally `scripts/ci-infra-overlay` lays it).
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import yaml  # noqa: E402

from test_ci_infra_overlay_steps import LAY, cmux_tree  # noqa: E402

GUARD = "[deterministic guard]"
WORKFLOWS = ROOT / ".github" / "workflows"
ACTIONS = ROOT / ".github" / "actions"
ANCHOR = "Run cmux-infra's CI scripts at ci-stable"
# nightly.yml's zero-network early gates (#80391): the host's cmux-infra copy (install, tool cache or git mirror at
# ci-infra/stable) laid over each checkout whose scripts/ci exists, so like ANCHOR its checkout must carry the marker.
# NIGHTLY 48818665228 (2026-12-11): "local tool-cache, zero network: laid over 1 checkout(s)" on the fleet runners.
LOCAL = "Use local cmux-infra scripts/ci"
# The step after each lay: an artifact keeps no file modes, so every laid script is 0644 until it runs.
RUNNABLE = "Make the laid scripts/ci runnable (RFD 0284)"
# The public action can run from a nested checkout. Its path input selects the destination.
PUBLIC_LAY = re.compile(r"\./(?:[\w.-]+/)*\.github/actions/ci-infra-stable")
# Reads of a commit's scripts/ci that are moot now, each with why (file, job) -> reason.
ALLOW = {
    ("cmux-tui-artifacts.yml", "darwin-fallback-plan"): "compares the head's scripts/ci/macos-stubs with the base's; "
    "with neither carrying it, no retry takes the base's stubs (both builds lay the same ci-stable ones)",
    ("cmux-tui-artifacts.yml", "darwin-fallback-plan-intel"): "the same steps as darwin-fallback-plan "
    "(steps: *darwin-fallback-steps, #80405), so the same compare with the same result",
    ("cmux-tui-build-package.yml", "build"): "merges the base's macos-stubs only when MACOS_STUBS_REF is set, which "
    "darwin-fallback-plan no longer does",
    ("nightly-pr-build.yml", "helpers"): (
        "the merge-ref Nightly driver is intentionally restored with "
        'git checkout "$RECIPE_SHA" -- scripts/ci/nightly_pr_build.py'
    ),
}
# language-boundaries.yml runs the checker from the base commit. It also marks a cmux checkout's scripts/ci
# for nightly.yml's overlay step (cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md).
MARKER = "scripts/ci/language_boundaries.py"
# #75861's Claude Code PreToolUse hook (.claude/settings.json) runs in a developer's checkout, where no overlay
# is laid, so it stays tracked here: self-contained, it imports no other scripts/ci module.
TRACKED = {
    MARKER,
    "scripts/ci/apfs_clone.py",
    "scripts/ci/app_ffi_pin.py",
    "scripts/ci/base-red-fix-hook.sh",
    "scripts/ci/base_red_fix_dedup.py",
    # ci.yml reads these from the base commit until cmux#75720 removes the delta CI job path.
    "scripts/ci/deadline_http.py",
    "scripts/ci/delta_since_green.py",
    "scripts/ci/fresh_home_launch_smoke.py",
    "scripts/ci/stable-next-smoke.sh",
}
# billing.yml is a base-owned workflow that this deletion PR deliberately leaves byte-for-byte unchanged. Its
# scripts/ci steps are validated by the base workflow's own guard path; only skip this full-tree scan when the live
# PR base proves the file is unchanged, so a future billing edit still has to add the overlay here.
BASE_WORKFLOW_EXCEPTIONS = {"billing.yml"}
# A read of scripts/ci in a run body: a path, or the directory on sys.path.
READ = re.compile(r"(?<![\w.$-])(?:\./)?scripts/ci(?:/[\w./-]*)?")
NAMED = re.compile(r"(?<![\w.$/-])(?:\./)?(scripts/ci/[\w-]+(?:/[\w-]+)*\.(?:sh|py|cjs|mjs|js|ts|json|txt|toml))\b")
FROM_COMMIT = re.compile(
    # A file under it: the directory itself stays in every commit (scripts/ci/language_boundaries.py), so nightly.yml's
    # `cat-file -e HEAD:scripts/ci` corrupt-workspace check still reads true.
    r"git\b[^\n|;&]*\b(?:show|cat-file(?: blob| -e| -p)?)\s+\"?\$?[\w{}.^:\"-]*:\"?(?:\./)?(?P<git_object_path>scripts/ci/[\w./$-]+)"
    r"|git\b[^\n|;&]*\barchive\b[^\n|;&]*\sscripts/ci/[\w.-]"
    r"|git\b[^\n|;&]*\bcheckout\s+\"?\$?[\w{}.\"-]+\"?\s+--\s[^\n|;&]*scripts/ci/"
    r"|git\b[^\n|;&]*\brestore\b[^\n|;&]*--source[= ]\"?\$?[\w{}.\"-]+\"?[^\n|;&]*\sscripts/ci\b"
    r"|contents/scripts/ci\b"
    # ci-pr-superseded-cancel.yml fetched raw.githubusercontent.com/$GITHUB_REPOSITORY/$GITHUB_SHA/scripts/ci/X: a 404
    # on #80161's first run. refs/heads/ci-infra/stable is the one ref that still carries it.
    r"|raw\.githubusercontent\.com/(?![^\s\"']*refs/heads/ci-infra/stable/)[^\s\"']*/scripts/ci/")


def norm(path) -> str:
    p = str(path or "").strip().strip('"')
    # ${{ format('{0}/Packages/macOS/CmuxNext', ROOT) }} is ROOT/Packages/macOS/CmuxNext (cmux-next.yml generated-files).
    m = re.fullmatch(r"\$\{\{\s*format\('\{0\}/([^']*)',\s*(.*?)\s*\)\s*\}\}", p)
    if m:
        p = "${{ " + m.group(2) + " }}/" + m.group(1)
    for prefix in ("${{ github.workspace }}", "$GITHUB_WORKSPACE", "${GITHUB_WORKSPACE}"):
        p = p.removeprefix(prefix)
    p = p.strip("/").removeprefix("./")
    return p or "."


def cond(obj) -> str | None:
    c = obj.get("if") if isinstance(obj, dict) else None
    if c is None or c == "" or c is True:
        return None
    c = str(c).strip()
    if c.startswith("${{") and c.endswith("}}"):
        c = c[3:-2].strip()
    return c


def sparse_list(step):
    w = step.get("with") or {}
    spec = w.get("sparse-checkout") if isinstance(w, dict) else None
    if not spec:
        return None
    cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
    return [line.strip() for line in str(spec).splitlines() if line.strip()], cone


def covers_marker(spec) -> bool:
    if spec is None:
        return True
    patterns, cone = spec
    for pat in patterns:
        if pat.startswith("!"):
            continue
        if cone:
            d = pat.strip("/")
            # Cone mode takes every file of each listed directory's parents: scripts/ci's own files, the marker too.
            if MARKER.startswith(d + "/") or d == "scripts/ci" or d.startswith("scripts/ci/"):
                return True
        else:
            p, pat = "/" + MARKER, "/" + pat.lstrip("/")
            if p == pat or (pat.endswith("/") and p.startswith(pat)) or pat in ("/scripts/ci", "scripts/ci/", "/*"):
                return True
    return False


def body(step) -> str:
    w = step.get("with") if isinstance(step.get("with"), dict) else {}
    return str(step.get("run", "")) + "\n" + str(w.get("script", ""))


def local_action(uses: str) -> tuple[Path, str] | None:
    """Return a local composite action's definition and the checkout that owns it.

    A workflow can check out the action into a secondary tree and invoke it as
    ``./.fleet-client-src/.github/actions/fleet-client``.  The definition in
    this checkout is the same file, while ``GITHUB_ACTION_PATH`` at runtime is
    rooted in that secondary tree.
    """
    path = uses.split("@", 1)[0]
    if not path.startswith("./"):
        return None
    rel = path.removeprefix("./")
    d = ROOT / rel
    owner = "."
    if "/.github/actions/" in rel and not d.is_dir():
        owner, action = rel.split("/.github/actions/", 1)
        d = ROOT / ".github" / "actions" / action
    elif rel.startswith(".github/actions/"):
        owner = "."
    else:
        return None
    return d, norm(owner)


def composite_steps(d: Path | None) -> list[dict]:
    if d is None:
        return []
    for name in ("action.yml", "action.yaml"):
        if (d / name).exists():
            doc = yaml.safe_load((d / name).read_text()) or {}
            return [s for s in ((doc.get("runs") or {}).get("steps") or []) if isinstance(s, dict)]
    return []


WORKSPACE = re.compile(r"(?:\$\{\{\s*github\.workspace\s*\}\}|\$\{?GITHUB_WORKSPACE\}?|"
                       r"\$\{?GITHUB_ACTION_PATH\}?/\.\./\.\./\.\.|\$\{\{\s*github\.action_path\s*\}\}/\.\./\.\./\.\.)$")


def join(cwd: str, rel: str) -> str | None:
    parts = [] if cwd == "." else cwd.split("/")
    for piece in rel.split("/"):
        if piece in ("", "."):
            continue
        if piece == "..":
            if not parts:
                return None
            parts.pop()
        else:
            parts.append(piece)
    return "/".join(parts) or "."


RUNS_FILE = re.compile(r"(?<![\w./-])(?:\./)?((?:tests|scripts|tools)/[\w./-]+\.(?:py|sh|cjs|mjs|js|ts))\b")
LOADS_CI = re.compile(r"scripts/ci\b|[\"']scripts[\"']\s*[,/)]\s*(?:/\s*)?[\"']ci[\"']")
_INDIRECT: set[str] | None = None


LOAD_VERB = re.compile(r"spec_from_file_location|exec_module|run_path|import_module|\bmodule\(|sys\.path|"
                       r"(?<![.\w-])(?:python3?|bash|sh|source|node|exec)\b|^\s*\.\s|subprocess|check_output|\brun\(")


def runs_it(text: str, m: re.Match) -> bool:
    """The line naming the file loads or runs it (a mention in prose or a comment does not)."""
    line = text[text.rfind("\n", 0, m.start()) + 1:text.find("\n", m.end()) % (len(text) + 1)]
    return not line.lstrip().startswith(("#", "//", "*")) and bool(LOAD_VERB.search(line))


def loads_ci(text: str) -> bool:
    """A code line (not a comment) that loads or runs a scripts/ci file."""
    return any(runs_it(text, m) for m in LOADS_CI.finditer(text))


def indirect_readers() -> set[str]:
    """Tracked files outside scripts/ci, named by a workflow or composite action, whose text loads scripts/ci."""
    global _INDIRECT
    if _INDIRECT is None:
        named = set()
        for p in list(WORKFLOWS.glob("*.y*ml")) + list(ACTIONS.rglob("*.y*ml")):
            named |= {m.group(1) for m in RUNS_FILE.finditer(p.read_text())}
        _INDIRECT = set()
        texts: dict[str, str] = {}

        def text(rel):
            if rel not in texts:
                f = ROOT / rel
                try:
                    texts[rel] = "" if rel.startswith("scripts/ci/") or not f.is_file() else f.read_text(errors="replace")
                except OSError:
                    texts[rel] = ""
            return texts[rel]

        for rel in named:
            body = text(rel)
            # Two levels: tests/test_rfd0135_gates.py loads scripts/cmux-next/rfd0135_gates.py, which imports
            # scripts/ci/job_deadline.py (rfd0135-gates.yml unit: ModuleNotFoundError on #80161's first run).
            if body and (LOADS_CI.search(body) or any(loads_ci(text(m.group(1)))
                                                      for m in RUNS_FILE.finditer(body) if runs_it(body, m))):
                _INDIRECT.add(rel)
    return _INDIRECT


# A scripts/ci file in command position: run as a program, so it needs the execute bit an artifact drops. Through an
# interpreter (python3 X, bash X, source X) it does not.
DIRECT = re.compile(r"(?:^|[;&|(`]|\$\(|\b(?:then|do|else|exec|time|nice(?: -n \d+)?|timeout \S+)\s)\s*"
                    r"(?:\./|\$\{?\w+\}?/|\"\$\{?\w+\}?/)?(?:[\w.-]+/)*scripts/ci/[\w./-]+", re.M)


def executes_directly(steps) -> bool:
    """A step of the job runs a scripts/ci file as a program (`scripts/ci/x.sh`, `./scripts/ci/x.sh`)."""
    for s in steps:
        run = str(s.get("run", "")) if isinstance(s, dict) else ""
        text = "\n".join(l for l in run.splitlines() if not l.lstrip().startswith("#") and "chmod" not in l)
        if DIRECT.search(text):
            return True
    return False


def guarded(text: str, m: re.Match) -> bool:
    """A read behind its own existence check ([ -f X ], or VAR=X and [ -f $VAR ]) skips when the file is missing."""
    before = text[max(0, m.start() - 8):m.start()]
    if any(f"-{c} " in before for c in "fedx"):
        return True
    path = m.group(0)
    if any(f"-{c} {q}{path}" in text for c in "fedx" for q in ("", '"')):
        return True
    var = re.search(r"(\w+)=[\"']?[\w./-]*$", text[max(0, m.start() - 60):m.start()])
    return bool(var and re.search(rf"-[fedx] \"?\$\{{?{var.group(1)}\b", text))


def reads(step, cwd: str = ".", action_root: str = ".") -> set[str]:
    """The directories (workspace-relative) whose scripts/ci this step runs: '.' for the workspace root."""
    # Comment lines name scripts for the reader; they run nothing.
    # Comment lines, and echo lines (a message naming cmux-infra's cmux/scripts/ci, changed-tests.yml), run nothing.
    text = "\n".join(line for line in body(step).splitlines()
                     if not line.lstrip().startswith("#") and not re.match(r"\s*echo\s", line))
    # A URL's scripts/ci is a fetch (FROM_COMMIT judges which ref), not a read of a workspace tree.
    text = re.sub(r"https?://[^\s\"']+", "URL", text)
    out = set()
    hits = [m for m in READ.finditer(text) if m.group(0).removeprefix("./") not in TRACKED and not guarded(text, m)]
    # A tracked script or test that itself loads scripts/ci (a test importing scripts/ci modules, nightly-sim's lint
    # reading the scripts nightly.yml starts) needs the overlay as much as a direct call.
    hits += [m for m in RUNS_FILE.finditer(text) if m.group(1) in indirect_readers()]
    for m in hits:
        # The token in front of scripts/ci: a workspace variable, a relative directory, or another variable (a
        # temp dir, a mirror tree: not a checkout this guard follows).
        k = m.start()
        head = text[max(0, k - 60):k]
        ws = re.search(r"\$\{\{\s*github\.(?:workspace|action_path)\s*\}\}(?:/\.\.)*/$", head)
        if ws:
            k -= len(ws.group(0))
        while k > 0 and (text[k - 1].isalnum() or text[k - 1] in "_./${}-"):
            k -= 1
        if k > 0 and text[k - 1] == ")":
            # $(git rev-parse --show-toplevel)/scripts/ci is the root's; another command substitution is not followed.
            if "--show-toplevel" in text[max(0, k - 40):k]:
                out.add("@top")
            continue
        token = text[k:m.start()]
        workspace = re.match(r"\$\{?GITHUB_WORKSPACE\}?/|\$\{\{\s*github\.workspace\s*\}\}/", token)
        if workspace:
            at = join(".", token[workspace.end():])
            if at is not None:
                out.add(at)
        elif WORKSPACE.search(token.rstrip("/")):
            out.add(action_root)
        elif "$" in token:
            continue
        else:
            at = join(cwd, token)
            if at is not None:
                out.add(at)
    return out


def read_files(step, cwd: str = ".", action_root: str = ".") -> set[str]:
    """Concrete scripts/ci files a step names, relative to the checkout it reads."""
    text = "\n".join(line for line in body(step).splitlines()
                     if not line.lstrip().startswith("#") and not re.match(r"\s*echo\s", line))
    text = re.sub(r"https?://[^\s\"']+", "URL", text)
    out = set()
    for match in re.finditer(r"(?<![\w./-])((?:[\w.-]+/)*scripts/ci/[\w./-]+)", text):
        raw = match.group(1)
        if raw.startswith("scripts/ci/"):
            path = join(cwd, raw)
        else:
            path = norm(raw)
        if path:
            out.add(path)
    return out


def older_tree_scripts(step) -> bool:
    """nightly.yml's "Add the workflow commit's new step scripts to an older build tree" checks out added
    scripts/ci/nightly-steps files only (none, once commits carry no scripts/ci): not a new tree."""
    run = str(step.get("run", ""))
    return "git checkout FETCH_HEAD --" in run and "-- scripts/ci/nightly-steps" in run and "uses" not in step


def tree_record(**overrides) -> dict:
    record = {"all": False, "base": False, "uncovered": set(), "lays": set(), "spec": None,
              "providers": []}
    record.update(overrides)
    return record


def lay(trees: dict, at: str, c: str | None, *, provider: str | None = None,
        files: set[str] | None = None) -> None:
    """A lay over the tree at AT: unconditional covers every checkout so far; a conditional one covers the checkouts
    that ran under that same condition, and readers under it."""
    tree = trees.setdefault(at, tree_record())
    if provider is not None:
        tree["providers"].append({"kind": provider, "condition": c, "files": set(files or ())})
        return
    if c is None:
        tree.update({"all": True, "uncovered": set()})
    else:
        # Conditional checkouts (a retry after a failed checkout, a pool mirror or a hosted checkout) are each
        # followed by a lay under the condition of the readers they serve: any lay after them covers them.
        tree["uncovered"] = set()
        tree["lays"].add(c)


def provider_covers(tree: dict, reader: str | None, files: set[str]) -> bool:
    """Check the nightly provider chain, including mutually exclusive fallback branches."""
    providers = tree.get("providers", [])
    if not providers:
        return False
    full = []
    for provider in providers:
        offered = provider["files"]
        if offered and (not files or not files <= offered):
            continue
        if offered:
            return True
        full.append(provider)
        condition = provider["condition"]
        if condition is None or implied(reader, {condition}):
            return True
    # Artifact, mirror, and publication-tooling checkout are one fallback chain. One branch succeeding is enough
    # because each later branch is gated on every earlier branch failing.
    return len(full) > 1


def nightly_scripts_provider(step):
    """Return (kind, destination, files) for nightly's scripts/ci provider steps."""
    name = str(step.get("name", ""))
    run = str(step.get("run", ""))
    env = step.get("env") or {}
    destination = norm(env.get("SCRIPTS_DIR"))
    if name.startswith("Unpack this run's scripts/ci") and re.search(r"\btar\s+-x(?:f\b|\s)", run):
        return "chain", destination, set()
    if name.startswith("Read scripts/ci from the host's git mirror"):
        return "chain", destination, set()
    if name.startswith("Checkout publication tooling at the workflow commit"):
        path = norm((step.get("with") or {}).get("path"))
        return "chain", path, set()
    if name.startswith((
        "Checkout the CI scripts",
        "Checkout the scripts at the build commit",
        "Checkout the build's CI scripts",
        "Checkout the scripts and the media action at the workflow commit",
        "Checkout pick tooling at the workflow commit",
        "Checkout the build commit",
        "Checkout the gh token wrapper at the workflow commit",
    )):
        path = norm((step.get("with") or {}).get("path"))
        return "chain", path, set()
    if name.startswith("Use local cmux-infra scripts/ci") and "cd .publish-tooling" in run:
        return "chain", ".publish-tooling", set()
    if name.startswith("Lay ci-infra/stable's scripts"):
        return "partial", destination, {
            join(destination, "scripts/ci/nightly_speed.py"),
            join(destination, "scripts/ci/ci_process_tree.py"),
        }
    return None


def source_bootstrap_allowed(name: str, step) -> bool:
    return (name == "nightly.yml" and step.get("name") == "Check out the build source from the host's git mirror"
            and "scripts/ci/nightly-source.sh" in str(step.get("run", "")))


EXPR_TOKEN = re.compile(r"'(?:''|[^'])*'|\|\||&&|[()]")


def expression_parts(expr: str) -> tuple[str, list[str]]:
    """Split only top-level boolean operations, leaving comparisons and function calls as atoms."""
    depth = start = 0
    groups: list[list[str]] = [[]]
    for match in EXPR_TOKEN.finditer(expr):
        token = match.group()
        if token == "(":
            depth += 1
        elif token == ")":
            depth -= 1
            if depth == 0 and expr.startswith("(") and match.end() == len(expr) and not start:
                return expression_parts(expr[1:-1].strip())
        elif not depth and token in ("&&", "||"):
            groups[-1].append(expr[start:match.start()].strip())
            start = match.end()
            if token == "||":
                groups.append([])
    groups[-1].append(expr[start:].strip())
    if len(groups) > 1:
        return "||", [" && ".join(group) for group in groups]
    if len(groups[0]) > 1:
        return "&&", groups[0]
    return "", [expr]


def covers_condition(reader: str, lay_condition: str) -> bool:
    reader_op, reader_parts = expression_parts(reader)
    lay_op, lay_parts = expression_parts(lay_condition)
    if reader_op == "||":
        return all(covers_condition(part, lay_condition) for part in reader_parts)
    if lay_op == "&&":
        return all(covers_condition(reader, part) for part in lay_parts)
    if reader_op == "&&" and any(covers_condition(part, lay_condition) for part in reader_parts):
        return True
    if lay_op == "||":
        return any(covers_condition(reader, part) for part in lay_parts)
    return reader_parts == lay_parts or (reader_parts == ["success()"] and lay_parts == ["!cancelled()"])


STATUS = re.compile(r"\b(?:always|cancelled|failure|success)\(\s*\)")


def implied(c: str | None, lays: set) -> bool:
    """GitHub applies success() implicitly unless a condition already includes a status function."""
    reader = "success()" if c is None else c if STATUS.search(c) else f"success() && ({c})"
    return any(lay_c and covers_condition(reader, lay_c) for lay_c in lays)


def under(path: str, root: str) -> bool:
    return root == "." or path == root or path.startswith(root + "/")


def findings(name: str, text: str) -> list[str]:
    doc = yaml.safe_load(text) or {}
    out = []
    wf_cwd = ((doc.get("defaults") or {}).get("run") or {}).get("working-directory")
    for job_name, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        job_cwd = ((job.get("defaults") or {}).get("run") or {}).get("working-directory") or wf_cwd
        trees: dict[str, dict] = {}   # a directory whose scripts/ci a step runs -> what lays cover it
        checkouts: dict[str, object] = {}  # checkout path -> its sparse list
        other_checkouts: set[str] = set()
        steps = [s for s in (job.get("steps") or []) if isinstance(s, dict)]
        for i, step in enumerate(steps):
            label = step.get("name") or step.get("id") or step.get("uses") or str(i)
            text_ = body(step)
            if not ("origin main" in text_ or "ci-infra/stable" in text_ or (name, job_name) in ALLOW
                    or source_bootstrap_allowed(name, step)):
                for m in FROM_COMMIT.finditer(text_):
                    object_path = m.group("git_object_path")
                    tracked = object_path in TRACKED if object_path else any(t in m.group(0) for t in TRACKED)
                    if not tracked:
                        out.append(f"{name}:{job_name} step {label!r} reads scripts/ci from a commit "
                                   f"({m.group(0).strip()[:60]!r}); commits no longer carry it: read the laid "
                                   "overlay (or fetch ci-infra/stable)")
                        break
            uses = str(step.get("uses", ""))
            if uses.split("@", 1)[0].endswith("/.github/actions/ci-infra-lay"):
                inputs = step.get("with") or {}
                if inputs.get("what", "scripts") == "scripts":
                    dest = norm(inputs.get("path"))
                    lay(trees, norm(dest.removesuffix("scripts/ci")), cond(step))
                continue
            if step.get("name") == LAY:
                nxt = steps[i + 1] if i + 1 < len(steps) else {}
                if executes_directly(steps) and (nxt.get("name") != RUNNABLE or nxt.get("if") != step.get("if")):
                    out.append(f"{name}:{job_name} lay {label!r} is not followed by \"{RUNNABLE}\" under its own if: "
                               "an artifact keeps no file modes, so ./scripts/ci/x.sh exits 126")
                if "scripts/ci" in str(step.get("if", "")):
                    out.append(f"{name}:{job_name} lays scripts/ci only if {cond(step)!r}: that file is what the lay "
                               "brings, so it never runs; drop the condition")
                dest = norm(str((step.get("with") or {}).get("path", "scripts/ci")))
                lay(trees, norm(dest.removesuffix("scripts/ci")), cond(step))
                continue
            if step.get("name") == RUNNABLE:
                continue  # marks the lay just before it runnable; reads nothing
            if PUBLIC_LAY.fullmatch(uses):
                lay(trees, norm(str((step.get("with") or {}).get("path", "."))), cond(step))
                continue
            if str(step.get("name", "")).startswith((ANCHOR, LOCAL)):
                if str(step.get("name", "")).startswith(LOCAL) and "cd .publish-tooling" in text_:
                    checkouts.setdefault(".publish-tooling", None)
                    trees.setdefault(".publish-tooling", tree_record(base=True))
                    lay(trees, ".publish-tooling", cond(step), provider="chain")
                for at, spec in checkouts.items():
                    if covers_marker(spec):
                        lay(trees, at, cond(step), provider="chain")
                continue
            provider = nightly_scripts_provider(step)
            if provider is not None:
                kind, at, files = provider
                checkouts.setdefault(at, None)
                tree = trees.setdefault(at, tree_record(base=True))
                tree["base"] = True
                lay(trees, at, cond(step), provider=kind, files=files)
                continue
            unpack = ("scripts/ci" in str(step.get("name", "")) and "tar -x" in str(step.get("run", ""))
                      and "GITHUB_WORKSPACE" in str(step.get("run", "")))
            if uses.startswith("actions/checkout@") and not cmux_tree(step) and cond(step) is None:
                other_checkouts.add(norm((step.get("with") or {}).get("path")))
            if (cmux_tree(step) and not older_tree_scripts(step)) or unpack:
                at = norm((step.get("with") or {}).get("path") if isinstance(step.get("with"), dict) else None)
                if unpack:
                    at = norm((step.get("env") or {}).get("SCRIPTS_DIR"))
                ref = str((step.get("with") or {}).get("ref", "")) if isinstance(step.get("with"), dict) else ""
                # ci-infra/stable is the overlay's own source: a checkout of it carries the ci-stable scripts/ci.
                if ref in ("main", "refs/heads/main", "ci-infra/stable", "refs/heads/ci-infra/stable") \
                        or re.fullmatch(r"[0-9a-f]{40}", ref):
                    # main, or a fixed older commit: that tree still carries its own scripts/ci.
                    checkouts[at] = None
                    trees[at] = tree_record(all=True)
                    continue
                c = cond(step)
                if c is None:
                    other_checkouts = {p for p in other_checkouts if not under(p, at)}
                checkouts[at] = None if unpack else sparse_list(step)
                trees.setdefault(at, tree_record())
                for p, tree in trees.items():
                    if not under(p, at):
                        continue
                    if c is None:
                        tree.update({"all": False, "base": True, "uncovered": set(), "lays": set(), "providers": []})
                    else:
                        tree["uncovered"].add(c)
                if name == "nightly.yml" and at == "." and not covers_marker(checkouts[at]):
                    if any("." in reads(s) for s in steps[i + 1:]):
                        out.append(f"{name}:{job_name} checkout {label!r} leaves out {MARKER}: the overlay "
                                   f"step cannot find it; add /{MARKER} to its sparse list")
                continue
            cwd = norm(step.get("working-directory") or job_cwd)
            parts = [(step, cwd, ".")]
            uses = str(step.get("uses", ""))
            action = local_action(uses)
            if action is not None:
                # A composite action's run steps start in the workspace root,
                # but GITHUB_ACTION_PATH points at the checkout that owns it.
                action_dir, action_root = action
                parts += [(s, norm(s.get("working-directory")), action_root)
                          for s in composite_steps(action_dir) if s.get("run")]
            c = cond(step)
            bad = None
            for part, part_cwd, action_root in parts:
                for at in sorted(reads(part, part_cwd, action_root)):
                    if at == "@top":  # the checkout the step's working directory sits in
                        at = max((t for t in checkouts if under(part_cwd, t)), key=len, default=".")
                    owner = max((t for t in checkouts.keys() | other_checkouts if under(at, t)),
                                key=len, default=None)
                    if owner is None or owner in other_checkouts:
                        continue  # no cmux checkout holds it (yet)
                    tree = trees.get(at) or tree_record(base=True)
                    files = read_files(part, part_cwd, action_root)
                    if provider_covers(tree, c, files):
                        continue
                    if not tree["uncovered"] and (tree["all"] or not tree["base"] or implied(c, tree["lays"])):
                        continue
                    why = sorted(map(str, tree["uncovered"])) or sorted(map(str, tree["lays"])) or "none"
                    named = f" (named files: {', '.join(sorted(files))})" if files else ""
                    bad = (f"{name}:{job_name} step {label!r} runs {at}/scripts/ci with no overlay there that covers "
                           f"it since its checkout (uncovered, or laid only when: {why}){named}")
                    break
                if bad:
                    break
            if bad:
                out.append(bad)
    return out


def unchanged_from_base(rel: str) -> bool:
    """Return true only when a resolvable PR base has the same file as HEAD."""
    refs = [os.environ.get("GITHUB_BASE_SHA", ""), os.environ.get("GITHUB_BASE_REF", ""),
            "origin/feat-cmux-next", "feat-cmux-next"]
    for ref in dict.fromkeys(r for r in refs if r):
        resolved = subprocess.run(["git", "rev-parse", "--verify", f"{ref}^{{commit}}"], cwd=ROOT,
                                  capture_output=True, text=True)
        if resolved.returncode:
            continue
        compared = subprocess.run(["git", "diff", "--quiet", ref, "HEAD", "--", rel], cwd=ROOT)
        return compared.returncode == 0

    # cmux-ci sends a self-contained commit bundle, so its checkout may not carry the remote base ref. A
    # merge head still records the base as a parent, and an ordinary PR head's parent is the base itself.
    parents = subprocess.run(["git", "rev-list", "--parents", "-n", "1", "HEAD"], cwd=ROOT,
                             capture_output=True, text=True)
    if parents.returncode == 0:
        for parent in parents.stdout.split()[1:]:
            compared = subprocess.run(["git", "diff", "--quiet", parent, "HEAD", "--", rel], cwd=ROOT)
            if compared.returncode == 0:
                return True
    return False


def named_paths() -> set[str]:
    found = set()
    for p in list(WORKFLOWS.glob("*.y*ml")) + list(ACTIONS.rglob("*.y*ml")) + list(ACTIONS.rglob("*.sh")):
        for m in NAMED.finditer(p.read_text()):
            found.add(m.group(1))
    return found


# Named by a workflow and in neither cmux's last copy nor ci-stable (2026-12-11): a main checkout's file
# (delivery_workflows.py), a placeholder (STEP), or a call that was already broken before step 3. These three
# are also absent from the current cmux-infra ci-stable tree, so workflows may name them only in overlay-only
# compatibility or documentation paths. New missing paths are refused.
KNOWN_MISSING = {
    "scripts/ci/billing_nightly.py", "scripts/ci/delivery_workflows.py", "scripts/ci/display-suites.txt",
    "scripts/ci/gh_budget_wait.cjs", "scripts/ci/ios_internal_runner.py", "scripts/ci/job_token_floor.py",
    "scripts/ci/receipt-inputs/static-checks-STEP.txt",
    "scripts/ci/mac_fallback_row.py", "scripts/ci/nightly-steps/decide.cjs", "scripts/ci/owned_spm_scratch.py",
    # ci-stable 15b4b8c8a41 (cmux-infra ac2639b4) deleted it. ci.yml's delta step copies it under `if ! cp` and
    # routes the pull request diff when it is gone.
    "scripts/ci/delta_since_green.py",
}


def overlay_laid() -> bool:
    return (ROOT / "scripts" / "ci" / "_vendor").is_dir()


class ScriptsFromOverlay(unittest.TestCase):
    def test_a_lay_covers_readers_whose_condition_adds_conjuncts(self):
        self.assertTrue(implied("a && b && c", {"a && b"}))
        self.assertTrue(implied("a && b", {"a && b"}))
        self.assertFalse(implied("a && c", {"a && b"}))
        self.assertFalse(implied("a || b && c", {"a"}))
        self.assertTrue(implied("(a && b)", {"a"}))
        self.assertTrue(implied("a && (b || c)", {"a && (b || c || d)"}))
        self.assertTrue(implied("matrix.language == 'cpp'", {"matrix.language == 'typescript' || matrix.language == 'cpp'"}))
        self.assertTrue(implied("contains(x, 'a||b')", {"!cancelled()"}))
        self.assertFalse(implied("always()", {"!cancelled()"}))
        self.assertFalse(implied("a || b", {"a"}))
        self.assertFalse(implied(None, {"a"}))

    def test_every_scripts_ci_read_has_an_overlay(self) -> None:
        bad = []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name in ("ci-infra-overlay.yml",):
                continue
            if p.name in BASE_WORKFLOW_EXCEPTIONS and unchanged_from_base(f".github/workflows/{p.name}"):
                continue
            bad += findings(p.name, p.read_text())
        self.assertEqual(bad, [], f"{GUARD} RFD 0284 step 3: cmux carries no scripts/ci; each of these runs without "
                         "the ci-stable overlay. Lay it first (cmux-infra cmux/artifact_overlay_steps.py, or a "
                         f"\"{LAY}\" step with no if):\n  " + "\n  ".join(bad))

    def test_only_the_base_checker_is_tracked(self) -> None:
        tracked = subprocess.run(["git", "ls-files", "scripts/ci"], cwd=ROOT, capture_output=True, text=True,
                                 check=True).stdout.split()
        if not tracked:
            self.skipTest("not a git checkout")
        self.assertEqual(sorted(set(tracked) - TRACKED), [],
                         f"{GUARD} RFD 0284: scripts/ci is cmux-infra's (cmux/scripts/ci there); edit it in "
                         "manaflow-ai/cmux-infra. ci-stable reaches cmux CI with no cmux PR.")

    def test_every_named_scripts_ci_path_is_in_the_overlay(self) -> None:
        if not overlay_laid():
            self.skipTest("overlay not laid (scripts/ci-infra-overlay lays it)")
        missing = sorted(p for p in named_paths() if not (ROOT / p).exists() and p not in KNOWN_MISSING)
        self.assertEqual(missing, [], f"{GUARD} workflows name scripts/ci files ci-stable does not have")

    def test_the_detector_catches_each_shape(self) -> None:
        wf = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@x
      - name: "Lay ci-stable scripts/ci (RFD 0284)"
        if: github.event_name == 'push'
        uses: actions/download-artifact@x
      - name: "Make the laid scripts/ci runnable (RFD 0284)"
        if: github.event_name == 'push'
        run: chmod -R +x scripts/ci
      - name: Tier
        run: python3 scripts/ci/head_tier.py
"""
        self.assertIn("no overlay there that covers", findings("w.yml", wf)[0])
        self.assertEqual(findings("w.yml", wf.replace("        if: github.event_name == 'push'\n", "")), [])
        same = wf.replace("        run: python3", "        if: github.event_name == 'push'\n        run: python3")
        self.assertEqual(findings("w.yml", same), [])
        sys_path = wf.replace("run: python3 scripts/ci/head_tier.py", 'run: python3 -c "sys.path.insert(0, \'scripts/ci\')"')
        self.assertTrue(findings("w.yml", sys_path))
        guarded = wf.replace("python3 scripts/ci/head_tier.py", "test -n x && [ -f scripts/ci/x.py ] && python3 x.py")
        self.assertEqual(findings("w.yml", guarded), [])
        show = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@x
      - name: "Lay ci-stable scripts/ci (RFD 0284)"
        uses: actions/download-artifact@x
      - name: "Make the laid scripts/ci runnable (RFD 0284)"
        run: chmod -R +x scripts/ci
      - run: git show "$BASE:scripts/ci/ci_receipt.py" > v.py
"""
        self.assertIn("from a commit", findings("w.yml", show)[0])
        for line in ('git --git-dir="$m" archive "$SHA" scripts/ci/x.py | tar -x',
                     'git checkout "$RECIPE_SHA" -- scripts/ci/nightly_pr_build.py',
                     'gh api "repos/$R/contents/scripts/ci/x.py?ref=$SHA"',
                     'git --work-tree="$T" restore --source="$BASE_SHA" --worktree -- scripts/ci',
                     'curl -o x.py "https://raw.githubusercontent.com/$GITHUB_REPOSITORY/$GITHUB_SHA/scripts/ci/x.py"'):
            self.assertTrue(findings("w.yml", show.replace('git show "$BASE:scripts/ci/ci_receipt.py" > v.py', line)),
                            line)
        nightly = """on: push
jobs:
  decide:
    steps:
      - uses: actions/checkout@x
        with:
          sparse-checkout: |
            /scripts/ci/nightly-steps/decide.cjs
          sparse-checkout-cone-mode: false
      - name: Run cmux-infra's CI scripts at ci-stable (vars.CI_INFRA_PIN freezes it)
        run: true
      - run: node scripts/ci/nightly-steps/decide.cjs
"""
        self.assertTrue(findings("nightly.yml", nightly))
        public = wf.replace("""      - name: "Lay ci-stable scripts/ci (RFD 0284)"
        if: github.event_name == 'push'
        uses: actions/download-artifact@x
      - name: "Make the laid scripts/ci runnable (RFD 0284)"
        if: github.event_name == 'push'
        run: chmod -R +x scripts/ci""", """      - uses: ./.github/actions/ci-infra-stable""")
        self.assertEqual(public.count("download-artifact"), 0)
        self.assertEqual(findings("w.yml", public), [])
        gated = wf.replace("if: github.event_name == 'push'", "if: hashFiles('scripts/ci/job-own-home.sh') != ''")
        self.assertTrue(any("never runs" in f for f in findings("w.yml", gated)))
        bare = wf.replace("""      - name: "Make the laid scripts/ci runnable (RFD 0284)"
        if: github.event_name == 'push'
        run: chmod -R +x scripts/ci
""", "")
        self.assertFalse(any("exits 126" in f for f in findings("w.yml", bare)), "python3 X needs no execute bit")
        direct = bare.replace("run: python3 scripts/ci/head_tier.py", "run: scripts/ci/head_tier.py")
        self.assertTrue(any("exits 126" in f for f in findings("w.yml", direct)))
        for line in ("bash scripts/ci/x.sh", "python3 -I scripts/ci/x.py", "echo scripts/ci/x.sh"):
            self.assertFalse(executes_directly([{"run": line}]), line)
        for line in ("./scripts/ci/x.sh", "set -e; scripts/ci/x.sh a", 'if true; then "$GITHUB_WORKSPACE/scripts/ci/x.sh"; fi'):
            self.assertTrue(executes_directly([{"run": line}]), line)
        fixed = nightly.replace("/scripts/ci/nightly-steps/decide.cjs", "/scripts/ci/language_boundaries.py")
        self.assertEqual(findings("nightly.yml", fixed), [])

    def test_nightly_provider_chain_and_partial_overlay(self) -> None:
        chain = """on: push
jobs:
  publish:
    steps:
      - uses: actions/checkout@x
      - name: Unpack this run's scripts/ci
        id: run-scripts
        if: steps.download.outcome == 'success'
        env:
          SCRIPTS_DIR: .publish-tooling
        run: tar -xf scripts-ci.tar -C "$GITHUB_WORKSPACE/${SCRIPTS_DIR}"
      - name: Read scripts/ci from the host's git mirror
        id: mirror-scripts
        if: steps.run-scripts.outputs.ok != 'true'
        env:
          SCRIPTS_DIR: .publish-tooling
        run: git archive "$SHA" scripts/ci | tar -x -C "$GITHUB_WORKSPACE/${SCRIPTS_DIR}"
      - name: Checkout publication tooling at the workflow commit
        if: steps.run-scripts.outputs.ok != 'true' && steps.mirror-scripts.outputs.ok != 'true'
        uses: actions/checkout@x
        with:
          path: .publish-tooling
      - run: python3 scripts/ci/release.py
        working-directory: .publish-tooling
"""
        self.assertEqual(findings("nightly.yml", chain), [])

        checkout_chain = """on: push
jobs:
  publish:
    steps:
      - uses: actions/checkout@x
      - name: Checkout the CI scripts (host git mirror)
        if: steps.mirror.outputs.served == 'true'
        uses: ./.github/actions/mirror-checkout
        with:
          path: .publish-tooling
      - name: Checkout the CI scripts
        if: steps.mirror.outputs.served != 'true'
        uses: actions/checkout@x
        with:
          path: .publish-tooling
      - run: python3 scripts/ci/release.py
        working-directory: .publish-tooling
"""
        self.assertEqual(findings("nightly.yml", checkout_chain), [])

        local = """on: push
jobs:
  publish:
    steps:
      - uses: actions/checkout@x
      - uses: actions/checkout@x
        with:
          path: .publish-tooling
      - name: Use local cmux-infra scripts/ci (zero network)
        run: |
          case "$GITHUB_JOB:$GITHUB_REF" in
            publish:*) cd .publish-tooling ;;
          esac
          bash -e scripts/ci-infra-local-overlay
      - run: python3 scripts/ci/release.py
        working-directory: .publish-tooling
"""
        self.assertEqual(findings("nightly.yml", local), [])

        partial = """on: push
jobs:
  speed:
    steps:
      - uses: actions/checkout@x
      - name: Lay ci-infra/stable's scripts
        env:
          SCRIPTS_DIR: .
        run: |
          curl -fsSL -o nightly_speed.py https://example/scripts/ci/nightly_speed.py
          curl -fsSL -o ci_process_tree.py https://example/scripts/ci/ci_process_tree.py
      - run: python3 scripts/ci/nightly_speed.py
      - run: python3 scripts/ci/release.py
"""
        self.assertEqual(len(findings("nightly-speed.yml", partial)), 1)
        self.assertIn("release.py", findings("nightly-speed.yml", partial)[0])

        allowed = """on: push
jobs:
  helpers:
    steps:
      - uses: actions/checkout@x
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@x
      - name: Use the merge ref's Nightly driver for the source checkout
        env:
          RECIPE_SHA: ${{ github.sha }}
        run: git checkout "$RECIPE_SHA" -- scripts/ci/nightly_pr_build.py
"""
        self.assertEqual(findings("nightly-pr-build.yml", allowed), [])

    def test_nested_local_action_reads_its_checkout(self) -> None:
        nested_lay = """      - name: Lay the fleet client's ci-stable scripts/ci
        uses: manaflow-ai/cmux/.github/actions/ci-infra-lay@x
        with:
          path: .fleet-client-src/scripts/ci
"""
        wf = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@x
      - uses: actions/checkout@x
        with:
          ref: ${{ github.workflow_sha }}
          path: .fleet-client-src
""" + nested_lay + """      - uses: ./.fleet-client-src/.github/actions/fleet-client
        with:
          controller: https://controller.example
"""
        self.assertEqual(findings("w.yml", wf), [])
        without_nested_lay = wf.replace(nested_lay, "")
        self.assertTrue(any(".fleet-client-src/scripts/ci" in finding
                            for finding in findings("w.yml", without_nested_lay)))
        public_lay = "      - uses: ./.fleet-client-src/.github/actions/ci-infra-stable\n"
        public_lay_in_checkout = public_lay + """        with:
          path: .fleet-client-src
"""
        self.assertEqual(findings("w.yml", wf.replace(nested_lay, public_lay_in_checkout)), [])
        self.assertTrue(any(".fleet-client-src/scripts/ci" in finding
                            for finding in findings("w.yml", wf.replace(nested_lay, public_lay))))


if __name__ == "__main__":
    unittest.main()
