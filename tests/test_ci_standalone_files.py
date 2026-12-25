#!/usr/bin/env python3
"""A script that is fetched or checked out with a few files runs with just those files.

cmux#62040 made cmux-tui/crates/acpmux/tests/fake_agent.py read a sibling guidance_sources.json at
import. The fleet's notify-banner-click probe (cmuxterm-hq, `.github/actions/cmux-files`) fetches
fake_agent.py alone, so the stub died with FileNotFoundError and the probe read a bare
`agent_session.refused` for about 17 h, which looked like a product regression (fixed by #63419).
tests/test_ci_sparse_checkout_imports.py follows imports under scripts/ and the reads of test files;
neither saw a non-test file outside scripts/ reading a data file beside itself at import.

This test runs each such script as its consumer does: for every file set below it builds an empty
temporary tree holding exactly that set at its repository paths, runs each set member with a
`__main__` guard there (module-level code only: imports, constants, files read at import; never
main()), and runs it the same way in the full tree. A script that loads in the full tree and dies
alone reads or imports something its set does not ship. It also follows each run script's static
imports (Python, `source` of a sibling shell file, relative JS/TS imports) and names any repository
file they reach outside the set, so a lazy import inside a function is caught too.

The sets:
- every actions/checkout step in this repository's workflows with a non-cone `sparse-checkout`
  (git decides what the list holds: `git sparse-checkout check-rules`);
- every set in .github/standalone-files.json: consumers outside this repository (cmuxterm-hq
  probes, fleet tools) that fetch single files by contents API, raw URL, `git show REF:path` or a
  sparse checkout of manaflow-ai/cmux at the branch tip. A consumer pinned to an older commit is
  left out until its pin moves (the pin's files are fixed). On the hq side,
  tools/fleet-reconcilers/test_sparse_checkout_imports.py checks hq's own sparse sets.

Fix a miss at the cause: make the script carry what it needs (fake_agent.py carries GUIDANCE_SOURCES
inline), or widen the consumer's list and this file's set to exactly what it runs. For this repository's
workflows, `--fix` writes every static miss into its sparse list in place (a script under scripts/ci that
gains an import reaches every sparse list that runs it at once, so the lists are generated, not hand kept).

Run: python3 tests/test_ci_standalone_files.py
Fix: python3 tests/test_ci_standalone_files.py --fix
"""

from __future__ import annotations

import ast
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
MANIFEST = ".github/standalone-files.json"
# One run of a script's module-level code; a script that blocks at import (a server at module level)
# counts as loaded, in both trees alike.
RUN_SECONDS = 20
# A sparse list that holds more files than this is a directory checkout: its run scripts get the
# static checks only (copying thousands of files per set would cost minutes, and a whole folder ships
# its siblings anyway).
MAX_COPY_FILES = 1500
# What a set runs, unless it says: each file it names by exact path with one of these suffixes.
RUN_SUFFIXES = (".py", ".sh", ".js", ".mjs", ".cjs", ".ts")

sys.path.insert(0, os.path.dirname(str(Path(__file__).resolve().parent / "test_ci_sparse_checkout_imports.py")))
import test_ci_sparse_checkout_imports as sparse_imports  # by name: one module object per file (tests/test_script_module_loads.py)
sys.path.insert(0, str(ROOT / "scripts" / "nightly-sim"))
import sim as nightly_sim  # noqa: E402

# The harness: the script's own folder first on sys.path, as `python3 FILE` puts it; argv[0] is the
# script; run_name is not "__main__", so a guarded main() never runs.
LOADER = (
    "import os, runpy, sys\n"
    "p = sys.argv[1]\n"
    "sys.argv = [p]\n"
    "sys.path.insert(0, os.path.dirname(os.path.abspath(p)))\n"
    "runpy.run_path(p, run_name='__standalone_check__')\n"
)


def _git(*args: str, stdin: str | None = None, root: Path = ROOT) -> str:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    result = subprocess.run(["git", *args], cwd=root, env=env, input=stdin, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


@lru_cache(maxsize=None)
def tracked_files(root: Path = ROOT) -> tuple[str, ...]:
    return tuple(p for p in _git("ls-files", "-z", root=root).split("\0") if p)


@lru_cache(maxsize=None)
def _tracked_index(root: Path = ROOT) -> tuple[frozenset[str], dict[str, list[str]]]:
    files = tracked_files(root)
    exact = frozenset(files)
    by_dir: dict[str, list[str]] = {}
    for rel in files:
        idx = rel.find("/")
        while idx >= 0:
            prefix = rel[:idx]
            by_dir.setdefault(prefix, []).append(rel)
            idx = rel.find("/", idx + 1)
    return exact, by_dir


_GLOB_CHARS = frozenset("*?[\\")


def _materialize_literal_no_cone(entries: tuple[str, ...], root: Path) -> frozenset[str] | None:
    """Exact fast path for non-cone sparse lists made solely of anchored literal paths/dirs.

    Returns None whenever any entry uses negation (`!`), globbing (`*`, `?`, `[`, `\\`), or an
    unanchored pattern without `/`, so git itself resolves every non-trivial rule.
    """
    cleaned: list[tuple[str, bool]] = []
    for raw in entries:
        e = raw.strip()
        if not e or e.startswith("#"):
            continue
        if e.startswith("!") or any(c in _GLOB_CHARS for c in e):
            return None
        trailing_slash = e.endswith("/")
        norm = e.strip("/")
        if not norm or "/" not in e:
            return None
        cleaned.append((norm, trailing_slash))
    exact, by_dir = _tracked_index(root)
    matched: set[str] = set()
    for norm, trailing_slash in cleaned:
        if not trailing_slash and norm in exact:
            matched.add(norm)
        children = by_dir.get(norm)
        if children:
            matched.update(children)
    return frozenset(matched)


def _usable_cpus() -> int:
    cpus = os.cpu_count() or 1
    candidates = [Path("/sys/fs/cgroup/cpu.max")]
    try:
        for line in Path("/proc/self/cgroup").read_text(encoding="utf-8").splitlines():
            parts = line.split(":", 2)
            if len(parts) == 3 and parts[2].startswith("/"):
                rel = parts[2].lstrip("/")
                if rel:
                    candidates.insert(0, Path("/sys/fs/cgroup") / rel / "cpu.max")
    except OSError:
        pass
    for cg in candidates:
        try:
            raw = cg.read_text(encoding="utf-8").split()
            if len(raw) == 2 and raw[0] != "max":
                quota, period = int(raw[0]), int(raw[1])
                if quota > 0 and period > 0:
                    cpus = min(cpus, max(1, (quota + period - 1) // period))
                    break
        except OSError:
            continue
    return max(1, cpus)


def _parallel_workers() -> int:
    if os.environ.get("TEST_CI_STANDALONE_FILES_SERIAL") == "1":
        return 1
    return min(8, _usable_cpus())


def _materialize_uncached(entries: tuple[str, ...], cone: bool, root: Path, tracked_stdin: str) -> frozenset[str]:
    with tempfile.NamedTemporaryFile("w", suffix=".sparse", delete=False) as rules:
        rules.write("".join(f"{e}\n" for e in entries))
    try:
        out = _git("sparse-checkout", "check-rules", "-z", "--cone" if cone else "--no-cone",
                   "--rules-file", rules.name, stdin=tracked_stdin, root=root)
    finally:
        os.unlink(rules.name)
    return frozenset(p for p in out.split("\0") if p)


_MATERIALIZED_CACHE: dict[tuple[tuple[str, ...], bool, Path], frozenset[str]] = {}


def _clear_materialized_caches() -> None:
    _MATERIALIZED_CACHE.clear()
    _tracked_index.cache_clear()
    _STATIC_REFS_CACHE.clear()
    _MAIN_GUARD_CACHE.clear()


def materialized(entries: tuple[str, ...], cone: bool, root: Path = ROOT) -> frozenset[str]:
    """The tracked files a sparse checkout with these patterns holds, as git itself decides."""
    key = (entries, cone, root)
    cached = _MATERIALIZED_CACHE.get(key)
    if cached is not None:
        return cached
    if not cone:
        fast = _materialize_literal_no_cone(entries, root)
        if fast is not None:
            _MATERIALIZED_CACHE[key] = fast
            return fast
    tracked_stdin = "\0".join(tracked_files(root)) + "\0"
    result = _materialize_uncached(entries, cone, root, tracked_stdin)
    _MATERIALIZED_CACHE[key] = result
    return result


materialized.cache_clear = _clear_materialized_caches  # type: ignore[attr-defined]


def _warm_materialized(requests: list[tuple[tuple[str, ...], bool]], root: Path) -> None:
    missing: list[tuple[tuple[str, ...], bool]] = []
    seen: set[tuple[tuple[str, ...], bool]] = set()
    for entries, cone in requests:
        req = (entries, cone)
        if req in seen or (entries, cone, root) in _MATERIALIZED_CACHE:
            continue
        seen.add(req)
        if not cone:
            fast = _materialize_literal_no_cone(entries, root)
            if fast is not None:
                _MATERIALIZED_CACHE[(entries, cone, root)] = fast
                continue
        missing.append(req)
    if not missing:
        return
    tracked_stdin = "\0".join(tracked_files(root)) + "\0"
    workers = min(_parallel_workers(), len(missing))
    if workers <= 1 or len(missing) <= 1:
        for entries, cone in missing:
            _MATERIALIZED_CACHE[(entries, cone, root)] = _materialize_uncached(entries, cone, root, tracked_stdin)
        return
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda req: _materialize_uncached(req[0], req[1], root, tracked_stdin), missing))
    for (entries, cone), result in zip(missing, results):
        _MATERIALIZED_CACHE[(entries, cone, root)] = result


# --- file sets --------------------------------------------------------------------------------


def jobs_with_a_full_checkout(root: Path = ROOT) -> set[tuple[str, str]]:
    """(workflow, job) for each job that also checks this repository out whole: a sparse step there
    (a harness pinned into .harness, then copied over the full tree) runs beside every file."""
    found = set()
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        doc = sparse_imports._load_workflow(path)
        jobs = doc.get("jobs") if isinstance(doc, dict) else None
        for job_id, job in (jobs or {}).items():
            for step in (job or {}).get("steps") or []:
                if not isinstance(step, dict) or not str(step.get("uses") or "").startswith("actions/checkout@"):
                    continue
                options = step.get("with") or {}
                repo = str(options.get("repository") or "manaflow-ai/cmux")
                if options.get("sparse-checkout") is None and repo.endswith("/cmux"):
                    found.add((path.name, str(job_id)))
    return found


OVERLAY_DIR = "scripts/ci"


def jobs_with_the_overlay(root: Path = ROOT) -> set[tuple[str, str]]:
    """(workflow, job) for each job that lays the ci-infra overlay over scripts/ci (RFD 0284): there
    scripts/ci holds cmux-infra's ci-stable copy, whose files can import a module this repository no
    longer tracks (#80529: ci-stable pr_router.py and self_edit_sweep.py import pr_merge_diff.py)."""
    found = set()
    script_texts: dict[str, str] = {}
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        doc = sparse_imports._load_workflow(path)
        jobs = doc.get("jobs") if isinstance(doc, dict) else None
        for job_id, job in (jobs or {}).items():
            for step in (job or {}).get("steps") or []:
                options = (step.get("with") or {}) if isinstance(step, dict) else {}
                uses = str(step.get("uses") or "").split("@")[0] if isinstance(step, dict) else ""
                artifact_overlay = (
                    # .github/actions/ci-infra-lay lays ci-stable in the job itself (RFD 0284)
                    uses.endswith(".github/actions/ci-infra-lay") and str(options.get("what") or "scripts") == "scripts"
                    # the checkout path's scripts/ci: `scripts/ci` or `.ci-sparse/JOB/scripts/ci`
                    and ("/" + str(options.get("path") or "").strip("/")).endswith("/" + OVERLAY_DIR)
                )
                run = str(step.get("run") or "") if isinstance(step, dict) else ""
                # A step whose overlay body moved into a script it runs (nightly.yml's
                # scripts/ci/nightly-steps/use-local-cmux-infra.sh) is read through that script.
                for script in re.findall(r"scripts/ci/[\w./-]+\.sh", run):
                    body = script_texts.get(script)
                    if body is None:
                        script_path = root / script
                        body = script_path.read_text(encoding="utf-8", errors="replace") if script_path.is_file() else ""
                        script_texts[script] = body
                    if body:
                        run += "\n" + body
                inline_overlay = (
                    ("ci-infra/stable" in run or "CI_INFRA_PIN" in run)
                    and OVERLAY_DIR in run
                    # Inline fallback steps fetch ci-stable and copy its scripts/ci into the workspace.
                    and re.search(r"\bcp(?:\s|[-])", run) is not None
                )
                if artifact_overlay or inline_overlay:
                    found.add((path.name, str(job_id)))
    return found


def overlay_supplied(run: list[str], root: Path = ROOT) -> frozenset[str]:
    """The run scripts and same-overlay dependencies that ci-stable supplies."""
    supplied: set[str] = set()
    pending: list[tuple[str, str]] = []
    marker = "/" + OVERLAY_DIR + "/"
    for script in run:
        if not (root / script).is_file():
            continue
        if script.startswith(OVERLAY_DIR + "/"):
            overlay_dir = OVERLAY_DIR
        else:
            index = script.find(marker)
            if index < 0:
                continue
            overlay_dir = script[:index] + "/" + OVERLAY_DIR
        supplied.add(script)
        pending.append((script, overlay_dir))
    while pending:
        script, overlay_dir = pending.pop()
        for dep in static_refs(script, root):
            if (dep in supplied or not dep.startswith(overlay_dir + "/")
                    or not (root / dep).is_file()):
                continue
            supplied.add(dep)
            pending.append((dep, overlay_dir))
    return frozenset(supplied)


def workflow_repo_cwd(raw: object) -> str | None:
    """Resolve a literal workflow working-directory to a repository-relative prefix."""
    if not isinstance(raw, str) or not raw.strip():
        return ""
    raw = raw.strip()
    if "${{" in raw:
        suffix = raw.split("}}", 1)[-1].strip()
        if suffix.startswith("/"):
            raw = suffix[1:]
        else:
            return None
    if "$" in raw:
        return None
    raw = posixpath.normpath(raw.strip("/"))
    if raw in ("", "."):
        return ""
    return None if raw == ".." or raw.startswith("../") else raw


def workflow_checkout_path(step: dict) -> str | None:
    """Resolve an actions/checkout `with.path`, or None when it is dynamic."""
    raw = (step.get("with") or {}).get("path")
    if raw is None or not str(raw).strip():
        return ""
    return workflow_repo_cwd(str(raw))


def workflow_sparse_entries(step: dict) -> list[str]:
    """Return a checkout step's literal sparse rules for retry attribution."""
    raw = (step.get("with") or {}).get("sparse-checkout")
    return sparse_imports.sparse_entries(raw) if raw is not None else []


def workflow_repo_path(path: str, cwd: str | None) -> str | None:
    """Resolve a script path from a run step against its working directory."""
    rel = nightly_sim.repo_path(path)
    if not rel:
        return None
    if cwd is None:
        return None
    if path.startswith(("$GITHUB_WORKSPACE/", "${GITHUB_WORKSPACE}/", ".publish-tooling/",
                        ".nightly-signing-control/", "$PUBLISH_TOOLING/", "${PUBLISH_TOOLING}/")):
        return rel
    return posixpath.normpath(posixpath.join(cwd, rel)) if cwd else rel


def workflow_script_path(path: str, cwd: str | None, checkout_path: str | None,
                         other_checkouts: tuple[str, ...], root: Path) -> str | None:
    """Resolve a run script only when it belongs to this checkout's workspace path."""
    rel = workflow_repo_path(path, cwd)
    if rel is None or checkout_path is None:
        return None
    if checkout_path:
        if rel == checkout_path or not rel.startswith(checkout_path + "/"):
            return None
    elif any(rel == path or rel.startswith(path + "/") for path in other_checkouts):
        return None
    return rel if (root / rel).is_file() else None


def workflow_run_scripts(workflow: Path, job_name: str, checkout_name: str, entries: list[str],
                         root: Path = ROOT) -> list[str]:
    """The listed scripts plus repository scripts invoked after one sparse checkout in a job."""
    workflow_data = sparse_imports._load_workflow(workflow)
    job = (workflow_data.get("jobs") or {}).get(job_name) or {}
    steps = [step for step in job.get("steps") or [] if isinstance(step, dict)]
    start = next((index for index, step in enumerate(steps)
                  if str(step.get("name") or f"step {index}") == checkout_name
                  and str(step.get("uses") or "").startswith("actions/checkout@")), None)
    if start is None:
        return []
    checkout_path = workflow_checkout_path(steps[start])
    other_checkouts = tuple(sorted({path for index, step in enumerate(steps)
                                    if index != start
                                    and str(step.get("uses") or "").startswith("actions/checkout@")
                                    for path in [workflow_checkout_path(step)] if path},
                                   key=len, reverse=True))
    if checkout_path is None:
        return []
    files = materialized(tuple(entries), False, root)
    run = []
    if checkout_path == "":
        run = [e.lstrip("/") for e in entries
               if not e.startswith("!") and e.lstrip("/") in files and e.endswith(RUN_SUFFIXES)]
    default_cwd = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
    for step in steps[start + 1:]:
        uses = str(step.get("uses") or "")
        if uses.startswith("actions/checkout@"):
            # Checkout retries repeat the same sparse rules. Keep scanning through those retries,
            # while a different root sparse set starts a new workspace attribution.
            if (workflow_checkout_path(step) == ""
                    and workflow_sparse_entries(step) != entries):
                break
            continue
        cwd = workflow_repo_cwd(step.get("working-directory") or default_cwd)
        for path, _code, _guarded in nightly_sim.scripts_invoked(step.get("run") or ""):
            rel = workflow_script_path(path, cwd, checkout_path, other_checkouts, root)
            if rel and rel not in run:
                run.append(rel)
    return run


def workflow_sets(root: Path = ROOT):
    """(label, files, run) for each non-cone sparse checkout in this repo's workflows."""
    full = jobs_with_a_full_checkout(root)
    overlay = jobs_with_the_overlay(root)
    steps = [item for item in sparse_imports.non_cone_sparse_steps(root) if (item[0], item[1]) not in full]
    _warm_materialized([(tuple(entries), False) for _, _, _, entries in steps], root)
    for workflow, job, step, entries in steps:
        files = materialized(tuple(entries), False, root)
        run = workflow_run_scripts(root / ".github" / "workflows" / workflow, job, step, entries, root)
        if (workflow, job) in overlay:
            files = files | overlay_supplied(run, root)
        yield f"{workflow} {job} {step}", files, run


def manifest_sets(root: Path = ROOT):
    """(label, files, run) for each external consumer's set in .github/standalone-files.json."""
    doc = json.loads((root / MANIFEST).read_text(encoding="utf-8"))
    items = doc["sets"]
    _warm_materialized([(tuple(item["files"]), bool(item.get("cone", False))) for item in items], root)
    for item in items:
        entries = item["files"]
        files = materialized(tuple(entries), bool(item.get("cone", False)), root)
        run = item.get("run")
        if run is None:
            run = [e for e in entries if e.endswith(RUN_SUFFIXES) and e in files]
        yield item["consumer"], files, list(run)


# --- static references ------------------------------------------------------------------------

_SH_DIR_VAR = re.compile(r"""^\s*(?:local\s+|readonly\s+|declare\s+\S+\s+)?([A-Za-z_][A-Za-z0-9_]*)=.*dirname.*(?:BASH_SOURCE|\$0)""")
_SH_SOURCE = re.compile(r"""^\s*(?:source|\.)\s+["']?(\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?|\$\(dirname\s+["']?\$(?:\{BASH_SOURCE(?:\[0\])?\}|0)["']?\))/([A-Za-z0-9_./-]+)""")
_JS_IMPORT = re.compile(r"""(?:\bfrom\s+|\bimport\s*\(\s*|\brequire\s*\(\s*|^\s*import\s+)["'](\.{1,2}/[^"']+)["']""", re.M)
_JS_EXTS = ("", ".ts", ".tsx", ".js", ".mjs", ".cjs", ".json", "/index.ts", "/index.js")


def _norm(rel: str) -> str | None:
    out = posixpath.normpath(rel)
    return None if out.startswith("..") else out


_STATIC_REFS_CACHE: dict[tuple[str, Path], dict[str, str]] = {}
_MAIN_GUARD_CACHE: dict[tuple[str, Path], bool] = {}


def static_refs(script: str, root: Path = ROOT) -> dict[str, str]:
    """Repository files `script` reaches by import or `source` -> the file that reaches it."""
    if root == ROOT:
        cached = _STATIC_REFS_CACHE.get((script, root))
        if cached is not None:
            return cached
    result = _static_refs_uncached(script, root)
    if root == ROOT:
        _STATIC_REFS_CACHE[(script, root)] = result
    return result


def _static_refs_uncached(script: str, root: Path = ROOT) -> dict[str, str]:
    if script.endswith(".py"):
        return sparse_imports.import_closure(script, root)
    try:
        text = (root / script).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return {}
    here = posixpath.dirname(script)
    found: dict[str, str] = {}
    if script.endswith(".sh") or text.startswith("#!/bin/bash") or text.startswith("#!/usr/bin/env bash"):
        dir_vars = {m.group(1) for line in text.splitlines() if (m := _SH_DIR_VAR.match(line))}
        for line in text.splitlines():
            m = _SH_SOURCE.match(line)
            if not m or (m.group(2) and m.group(2) not in dir_vars):
                continue
            rel = _norm(posixpath.join(here, m.group(3)))
            if rel and (root / rel).is_file():
                found[rel] = script
    elif script.endswith((".js", ".mjs", ".cjs", ".ts", ".tsx")):
        for spec in _JS_IMPORT.findall(text):
            base = _norm(posixpath.join(here, spec))
            for ext in _JS_EXTS:
                if base and (root / (base + ext)).is_file():
                    found[base + ext] = script
                    break
    return found


# --- running alone ----------------------------------------------------------------------------


def has_main_guard(script: str, root: Path = ROOT) -> bool:
    """Only a script whose main() waits behind `if __name__ == "__main__"` is safe to load here."""
    if root == ROOT:
        cached = _MAIN_GUARD_CACHE.get((script, root))
        if cached is not None:
            return cached
    try:
        tree = ast.parse((root / script).read_text(encoding="utf-8"))
    except (OSError, SyntaxError, UnicodeDecodeError):
        if root == ROOT:
            _MAIN_GUARD_CACHE[(script, root)] = False
        return False
    guarded = any(
        isinstance(node, ast.If) and "__name__" in ast.unparse(node.test) and "__main__" in ast.unparse(node.test)
        for node in tree.body
    )
    if root == ROOT:
        _MAIN_GUARD_CACHE[(script, root)] = guarded
    return guarded


def load(script_path: Path, cwd: Path, home: Path) -> tuple[bool, str]:
    """(loaded, stderr tail) for one run of the script's module-level code."""
    env = git_fixture_env.fixture_env({"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(home),
                                       "LANG": "C.UTF-8", "TMPDIR": str(home), "PYTHONDONTWRITEBYTECODE": "1"})
    try:
        result = subprocess.run([sys.executable, "-I", "-c", LOADER, str(script_path)], cwd=cwd, env=env,
                                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=RUN_SECONDS)
    except subprocess.TimeoutExpired:
        return True, ""
    tail = "\n".join(result.stderr.strip().splitlines()[-4:])
    return result.returncode == 0, tail


def copy_set(files: frozenset[str], dest: Path, root: Path = ROOT) -> None:
    for rel in files:
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        src = root / rel
        if src.is_symlink() or not src.is_file():
            continue  # a submodule gitlink or a symlink: nothing a lone fetch would carry either
        try:
            os.link(src, target)
        except OSError:
            shutil.copyfile(src, target)


def find_misses(sets, root: Path = ROOT) -> list[str]:
    """One line per (set, run script, what it needs that the set leaves out)."""
    ordered_misses: list[tuple[int, int, int, int, str]] = []
    done: set[tuple[frozenset[str], str]] = set()
    static_cache: dict[str, dict[str, str]] = {}
    main_guard_cache: dict[str, bool] = {}
    baseline_scripts: list[str] = []
    baseline_seen: set[str] = set()
    alone_groups: dict[frozenset[str], list[tuple[int, int, str, str]]] = {}

    for set_idx, (label, files, run) in enumerate(sets):
        run = [s for s in run if (root / s).is_file()]
        if not run:
            continue
        for run_idx, script in enumerate(run):
            sub_idx = 0
            if script not in files:
                ordered_misses.append((set_idx, 0, run_idx, sub_idx, f"{label}: {script} runs outside its sparse set"))
                sub_idx += 1
            refs = static_cache.get(script)
            if refs is None:
                refs = static_refs(script, root)
                static_cache[script] = refs
            for dep, importer in sorted(refs.items()):
                if dep not in files:
                    via = "" if importer == script else f" (via {importer})"
                    ordered_misses.append((set_idx, 0, run_idx, sub_idx,
                                           f"{label}: {script} imports {dep}, not in its set{via}"))
                    sub_idx += 1
        if len(files) > MAX_COPY_FILES:
            continue
        for run_idx, script in enumerate(run):
            if not script.endswith(".py") or (files, script) in done:
                continue
            guarded = main_guard_cache.get(script)
            if guarded is None:
                guarded = has_main_guard(script, root)
                main_guard_cache[script] = guarded
            if not guarded:
                continue
            done.add((files, script))
            if script not in baseline_seen:
                baseline_seen.add(script)
                baseline_scripts.append(script)
            alone_groups.setdefault(files, []).append((set_idx, run_idx, label, script))

    if baseline_scripts:
        workers = _parallel_workers()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            def _run_baseline(script: str) -> tuple[str, tuple[bool, str]]:
                home = Path(tempfile.mkdtemp(prefix="home-", dir=tmp_path))
                try:
                    return script, load(root / script, root, home)
                finally:
                    shutil.rmtree(home, ignore_errors=True)

            def _materialize_tree(group: tuple[frozenset[str], list[tuple[int, int, str, str]]]):
                files, entries = group
                alone = Path(tempfile.mkdtemp(prefix="alone-", dir=tmp_path))
                copy_set(files, alone, root)
                return alone, entries

            def _run_alone(task: tuple[Path, int, int, str, str]):
                alone, set_idx, run_idx, label, script = task
                home = Path(tempfile.mkdtemp(prefix="home-", dir=tmp_path))
                try:
                    ok, tail = load(alone / script, alone, home)
                finally:
                    shutil.rmtree(home, ignore_errors=True)
                return set_idx, run_idx, label, script, ok, tail

            groups = list(alone_groups.items())
            if workers <= 1:
                baseline = dict(_run_baseline(s) for s in baseline_scripts)
                for files, entries in groups:
                    live = [e for e in entries if baseline[e[3]][0]]
                    if not live:
                        continue
                    alone, _ = _materialize_tree((files, live))
                    for set_idx, run_idx, label, script in live:
                        _, _, _, _, ok, tail = _run_alone((alone, set_idx, run_idx, label, script))
                        if not ok:
                            ordered_misses.append((set_idx, 1, run_idx, 0,
                                                   f"{label}: {script} fails to load with only its set:\n    "
                                                   + tail.replace("\n", "\n    ")))
                    shutil.rmtree(alone, ignore_errors=True)
            else:
                # Overlap baseline and alone loads in one pool so a script that blocks until RUN_SECONDS
                # pays that wait once instead of twice; alone results for scripts that fail baseline are discarded.
                with ThreadPoolExecutor(max_workers=workers) as pool:
                    tree_futs = [pool.submit(_materialize_tree, g) for g in groups]
                    alone_dirs = [tf.result() for tf in tree_futs]
                    baseline_futs = [pool.submit(_run_baseline, s) for s in baseline_scripts]
                    alone_futs = [
                        pool.submit(_run_alone, (alone, set_idx, run_idx, label, script))
                        for alone, entries in alone_dirs
                        for set_idx, run_idx, label, script in entries
                    ]
                    baseline = dict(bf.result() for bf in baseline_futs)
                    for af in alone_futs:
                        set_idx, run_idx, label, script, ok, tail = af.result()
                        if not baseline[script][0]:
                            continue  # does not load in the full tree either (a missing third-party module)
                        if not ok:
                            ordered_misses.append((set_idx, 1, run_idx, 0,
                                                   f"{label}: {script} fails to load with only its set:\n    "
                                                   + tail.replace("\n", "\n    ")))

    ordered_misses.sort(key=lambda item: (item[0], item[1], item[2], item[3]))
    return [item[4] for item in ordered_misses]


# --- fix: write each workflow's static misses into its sparse list ---------------------------


def _node_get(mapping, key: str):
    """The value node of KEY in a composed YAML mapping node, or None."""
    for k, v in getattr(mapping, "value", None) or []:
        if getattr(k, "value", None) == key:
            return v
    return None


def sparse_list_nodes(path: Path):
    """(job, scalar node) for each actions/checkout step in workflow PATH with a non-cone block-literal
    sparse list. The node's marks give the lines to edit, so a fix keeps the file's comments and layout."""
    yaml = sparse_imports.yaml
    loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    doc = yaml.compose(path.read_text(encoding="utf-8"), Loader=loader)
    for job_key, job in (_node_get(doc, "jobs").value if _node_get(doc, "jobs") is not None else []):
        steps = _node_get(job, "steps")
        for index, step in enumerate(steps.value if steps is not None and isinstance(steps.value, list) else []):
            uses = _node_get(step, "uses")
            options = _node_get(step, "with")
            if uses is None or not str(uses.value).startswith("actions/checkout@") or options is None:
                continue
            raw = _node_get(options, "sparse-checkout")
            cone = _node_get(options, "sparse-checkout-cone-mode")
            if raw is None or cone is None or str(cone.value).strip().lower() != "false":
                continue
            if getattr(raw, "style", None) == "|":
                step_name = _node_get(step, "name")
                yield str(job_key.value), str(step_name.value if step_name is not None else f"step {index}"), raw


def missing_deps(entries: list[str], root: Path = ROOT, run: list[str] | None = None) -> list[str]:
    """The repository files the run scripts of a sparse list reach by a static import, not in the list."""
    files = materialized(tuple(entries), False, root)
    if run is None:
        run = [e.lstrip("/") for e in entries
               if not e.startswith("!") and e.lstrip("/") in files and e.endswith(RUN_SUFFIXES)]
    deps = set()
    for script in run:
        if (root / script).is_file():
            # Only a tracked file can join a sparse list; an untracked one on disk came from the overlay.
            if script not in files and script in tracked_files(root):
                deps.add(script)
            deps.update(dep for dep in static_refs(script, root)
                        if dep not in files and dep in tracked_files(root))
    return sorted(deps)


def fix_workflow_sets(root: Path = ROOT) -> list[str]:
    """Add each run script's missing static imports to its workflow's sparse list, in place; returns one
    line per file added. The load check still runs in the test: a file read at import is not an import."""
    added = []
    full = jobs_with_a_full_checkout(root)
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        edits = []
        for job, step, node in sparse_list_nodes(path):
            if (path.name, job) in full:
                continue
            entries = sparse_imports.sparse_entries(node.value)
            run = workflow_run_scripts(path, job, step, entries, root)
            deps = missing_deps(entries, root, run)
            if not deps:
                continue
            key_line = node.start_mark.line
            key_indent = len(lines[key_line]) - len(lines[key_line].lstrip())
            last, indent = None, None
            for i in range(key_line + 1, len(lines)):
                body = lines[i].strip()
                if body and len(lines[i]) - len(lines[i].lstrip()) <= key_indent:
                    break
                if body:
                    last = i
                    indent = indent if indent is not None else len(lines[i]) - len(lines[i].lstrip())
            if last is None:
                continue
            edits.append((last, [" " * indent + dep + "\n" for dep in deps]))
            added += [f"{path.name} {job}: {dep}" for dep in deps]
        for last, new in sorted(edits, reverse=True):
            lines[last + 1:last + 1] = new
        if edits:
            path.write_text("".join(lines), encoding="utf-8")
    materialized.cache_clear()
    sparse_imports._load_workflow.cache_clear()  # the workflows changed on disk
    return added


# --- tests ------------------------------------------------------------------------------------


class StandaloneFilesTests(unittest.TestCase):
    def test_every_external_set_runs_alone(self) -> None:
        misses = find_misses(manifest_sets())
        self.assertEqual(misses, [], "\n" + "\n".join(misses))

    def test_every_workflow_sparse_set_runs_alone(self) -> None:
        misses = find_misses(workflow_sets())
        self.assertEqual(misses, [], "\n" + "\n".join(misses)
                         + "\n(python3 tests/test_ci_standalone_files.py --fix lists the imports for you)")

    def test_manifest_names_only_tracked_files(self) -> None:
        doc = json.loads((ROOT / MANIFEST).read_text(encoding="utf-8"))
        tracked = set(tracked_files())
        def present(path: str) -> bool:
            bare = path.strip("/")
            return bare in tracked or any(t.startswith(bare + "/") for t in tracked)
        stale = [f"{item['consumer']}: {path}" for item in doc["sets"]
                 for path in item["files"] + item.get("run", [])
                 if not item.get("cone") and not path.startswith("!") and not present(path)]
        self.assertEqual(stale, [], "a set names a file this tree no longer has: drop it here and in the consumer")

    def test_set_names_are_unique_and_list_exact_files(self) -> None:
        """cmuxterm-hq's cmux-files fetches a named set by reading this file at the ref; it fetches exact paths
        one by one, so a named set holds plain file paths only (no pattern, no negation, no cone)."""
        doc = json.loads((ROOT / MANIFEST).read_text(encoding="utf-8"))
        names = [item["name"] for item in doc["sets"] if "name" in item]
        self.assertEqual(sorted(set(n for n in names if names.count(n) > 1)), [], "two sets share a name")
        self.assertIn("stub-agent", names, "the notify-banner-click and sweep probes fetch set stub-agent")
        bad = [f"{item['name']}: {path}" for item in doc["sets"] if "name" in item for path in item["files"]
               if item.get("cone") or path.startswith(("!", "/")) or path.endswith("/") or any(c in path for c in "*?[")]
        self.assertEqual(bad, [], "a named set lists a pattern; cmux-files fetches exact files only")


class DetectorSelfTests(unittest.TestCase):
    """The detector catches the #62040 shape: a script that reads a file beside itself at import."""

    def _repo(self, files: dict[str, str]) -> Path:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        for rel, text in files.items():
            (tmp / rel).parent.mkdir(parents=True, exist_ok=True)
            (tmp / rel).write_text(text)
        _git("init", "-q", root=tmp)
        _git("add", "-A", root=tmp)
        tracked_files.cache_clear()
        materialized.cache_clear()
        self.addCleanup(tracked_files.cache_clear)
        self.addCleanup(materialized.cache_clear)
        return tmp

    AGENT = ("import json, os\n"
             "HERE = os.path.dirname(os.path.abspath(__file__))\n"
             "SOURCES = json.load(open(os.path.join(HERE, 'guidance_sources.json')))\n"
             "def main():\n    pass\n"
             "if __name__ == '__main__':\n    main()\n")

    def test_a_sibling_read_at_import_is_a_miss(self) -> None:
        root = self._repo({"t/fake_agent.py": self.AGENT, "t/guidance_sources.json": "[]"})
        files = materialized(("t/fake_agent.py",), False, root)
        misses = find_misses([("probe", files, ["t/fake_agent.py"])], root)
        self.assertEqual(len(misses), 1, misses)
        self.assertIn("guidance_sources.json", misses[0])

    def test_shipping_the_sibling_passes(self) -> None:
        root = self._repo({"t/fake_agent.py": self.AGENT, "t/guidance_sources.json": "[]"})
        files = materialized(("t/fake_agent.py", "t/guidance_sources.json"), False, root)
        self.assertEqual(find_misses([("probe", files, ["t/fake_agent.py"])], root), [])

    def test_a_lazy_sibling_import_is_a_miss(self) -> None:
        root = self._repo({"s/run.py": "def f():\n    import helper\nif __name__ == '__main__':\n    f()\n",
                           "s/helper.py": ""})
        files = materialized(("s/run.py",), False, root)
        misses = find_misses([("job", files, ["s/run.py"])], root)
        self.assertEqual(misses, ["job: s/run.py imports s/helper.py, not in its set"])

    def test_a_literal_sibling_loader_is_a_miss(self) -> None:
        root = self._repo({"s/run.py":
                           "import importlib.util\n"
                           "def _load(name):\n"
                           "    return importlib.util.spec_from_file_location(name, name)\n"
                           "helper = _load('helper')\n",
                           "s/helper.py": "VALUE = 1\n"})
        files = materialized(("s/run.py",), False, root)
        self.assertEqual(find_misses([("job", files, ["s/run.py"])], root),
                         ["job: s/run.py imports s/helper.py, not in its set"])

    def test_a_sourced_shell_sibling_is_a_miss(self) -> None:
        root = self._repo({"s/run.sh": 'here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)\nsource "$here/lib.sh"\n',
                           "s/lib.sh": ""})
        files = materialized(("s/run.sh",), False, root)
        self.assertEqual(find_misses([("job", files, ["s/run.sh"])], root),
                         ["job: s/run.sh imports s/lib.sh, not in its set"])

    def test_a_relative_js_import_is_a_miss(self) -> None:
        root = self._repo({"s/plan.js": "const x = require('./lib');\n", "s/lib.js": ""})
        files = materialized(("s/plan.js",), False, root)
        self.assertEqual(find_misses([("job", files, ["s/plan.js"])], root),
                         ["job: s/plan.js imports s/lib.js, not in its set"])


class FixTests(unittest.TestCase):
    """--fix writes a workflow's missing imports into its sparse list and keeps the rest of the file."""

    WORKFLOW = ("on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
                "      - uses: actions/checkout@v6\n        with:\n"
                "          # the runner and nothing else\n"
                "          sparse-checkout: |\n            s/run.py\n\n          sparse-checkout-cone-mode: false\n"
                "      - run: python3 s/run.py\n")

    def _repo(self) -> Path:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        files = {".github/workflows/w.yml": self.WORKFLOW,
                 "s/run.py": "import helper\nif __name__ == '__main__':\n    pass\n",
                 "s/helper.py": "def f():\n    import deep\n", "s/deep.py": ""}
        for rel, text in files.items():
            (tmp / rel).parent.mkdir(parents=True, exist_ok=True)
            (tmp / rel).write_text(text)
        _git("init", "-q", root=tmp)
        _git("add", "-A", root=tmp)
        tracked_files.cache_clear()
        materialized.cache_clear()
        self.addCleanup(tracked_files.cache_clear)
        self.addCleanup(materialized.cache_clear)
        return tmp

    def test_fix_adds_the_import_closure_and_the_check_then_passes(self) -> None:
        root = self._repo()
        self.assertTrue(find_misses(workflow_sets(root), root))
        self.assertEqual(fix_workflow_sets(root), ["w.yml job: s/deep.py", "w.yml job: s/helper.py"])
        text = (root / ".github/workflows/w.yml").read_text()
        self.assertIn("          sparse-checkout: |\n            s/run.py\n            s/deep.py\n"
                      "            s/helper.py\n\n          sparse-checkout-cone-mode: false\n", text)
        self.assertIn("# the runner and nothing else", text)
        self.assertEqual(find_misses(workflow_sets(root), root), [])
        self.assertEqual(fix_workflow_sets(root), [], "a second run changes nothing")

    def test_overlay_run_script_is_supplied_by_ci_stable(self) -> None:
        root = self._repo()
        workflow = root / ".github/workflows/w.yml"
        workflow.write_text(
            "on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
            "      - uses: actions/checkout@v6\n        with:\n"
            "          sparse-checkout: |\n            .github/workflows/w.yml\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - uses: ./.github/actions/ci-infra-lay\n        with:\n"
            "          path: scripts/ci\n"
            "      - run: bash scripts/ci/overlay.sh\n",
            encoding="utf-8",
        )
        overlay = root / "scripts/ci/overlay.sh"
        overlay.parent.mkdir(parents=True, exist_ok=True)
        overlay.write_text(
            '#!/usr/bin/env bash\n'
            'here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)\n'
            'source "$here/first.sh"\n', encoding="utf-8")
        (overlay.parent / "first.sh").write_text(
            '#!/usr/bin/env bash\n'
            'here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)\n'
            'source "$here/second.sh"\n', encoding="utf-8")
        (overlay.parent / "second.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        self.assertEqual(find_misses(workflow_sets(root), root), [])

    def test_inline_overlay_supplies_transitive_run_dependencies(self) -> None:
        root = self._repo()
        workflow = root / ".github/workflows/w.yml"
        workflow.write_text(
            "on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
            "      - uses: actions/checkout@v6\n        with:\n"
            "          sparse-checkout: |\n            .github/workflows/w.yml\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - name: Lay ci-infra/stable scripts/ci here\n"
            "        env:\n"
            "          CI_INFRA_PIN: ${{ vars.CI_INFRA_PIN }}\n"
            "        run: |\n"
            "          ref=ci-infra/stable\n"
            "          src=\"$RUNNER_TEMP/scripts/ci\"\n"
            "          mkdir -p scripts/ci\n"
            "          cp -R \"$src/.\" scripts/ci/\n"
            "      - run: bash scripts/ci/overlay.sh\n",
            encoding="utf-8",
        )
        overlay = root / "scripts/ci/overlay.sh"
        overlay.parent.mkdir(parents=True, exist_ok=True)
        overlay.write_text(
            '#!/usr/bin/env bash\n'
            'here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)\n'
            'source "$here/first.sh"\n', encoding="utf-8")
        (overlay.parent / "first.sh").write_text(
            '#!/usr/bin/env bash\n'
            'here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)\n'
            'source "$here/second.sh"\n', encoding="utf-8")
        (overlay.parent / "second.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")

        self.assertEqual(jobs_with_the_overlay(root), {("w.yml", "job")})
        self.assertEqual(find_misses(workflow_sets(root), root), [])

    def test_fix_adds_a_run_script_from_a_nested_working_directory(self) -> None:
        root = self._repo()
        workflow = (root / ".github/workflows/w.yml")
        workflow.write_text(
            "on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
            "      - uses: actions/checkout@v6\n        with:\n"
            "          sparse-checkout: |\n            webviews/package.json\n\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - working-directory: webviews\n        run: node scripts/check.mjs\n",
            encoding="utf-8",
        )
        (root / "webviews/package.json").parent.mkdir(parents=True, exist_ok=True)
        (root / "webviews/package.json").write_text("{}\n", encoding="utf-8")
        (root / "webviews/scripts/check.mjs").parent.mkdir(parents=True, exist_ok=True)
        (root / "webviews/scripts/check.mjs").write_text("import './helper.mjs';\n", encoding="utf-8")
        (root / "webviews/scripts/helper.mjs").write_text("export {};\n", encoding="utf-8")
        _git("add", "-A", root=root)
        tracked_files.cache_clear()
        materialized.cache_clear()

        self.assertEqual(fix_workflow_sets(root), [
            "w.yml job: webviews/scripts/check.mjs",
            "w.yml job: webviews/scripts/helper.mjs",
        ])
        text = workflow.read_text(encoding="utf-8")
        self.assertIn("            webviews/package.json\n            webviews/scripts/check.mjs\n"
                      "            webviews/scripts/helper.mjs\n", text)
        self.assertEqual(find_misses(workflow_sets(root), root), [])

    def test_path_checkout_does_not_capture_root_scripts(self) -> None:
        root = self._repo()
        workflow = root / ".github/workflows/w.yml"
        workflow.write_text(
            "on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
            "      - name: Root sparse checkout\n"
            "        uses: actions/checkout@v6\n"
            "        with:\n"
            "          sparse-checkout: |\n            s/run.py\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - name: Retry root sparse checkout\n"
            "        uses: actions/checkout@v6\n"
            "        with:\n"
            "          sparse-checkout: |\n            s/run.py\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - name: Root script before nested checkout\n"
            "        run: python3 s/run.py\n"
            "      - name: Floor sparse checkout\n"
            "        uses: actions/checkout@v6\n"
            "        with:\n"
            "          path: floor\n"
            "          sparse-checkout: |\n            s/run.py\n"
            "          sparse-checkout-cone-mode: false\n"
            "      - name: Root script after nested checkout\n"
            "        run: python3 s/run.py\n",
            encoding="utf-8",
        )
        sets = {label: run for label, _files, run in workflow_sets(root)}
        self.assertEqual(sets["w.yml job Root sparse checkout"], ["s/run.py"])
        self.assertEqual(sets["w.yml job Retry root sparse checkout"], ["s/run.py"])
        self.assertEqual(sets["w.yml job Floor sparse checkout"], [])


if __name__ == "__main__":
    if sys.argv[1:] == ["--fix"]:
        print("\n".join(fix_workflow_sets()) or "nothing to add")
    else:
        unittest.main()
