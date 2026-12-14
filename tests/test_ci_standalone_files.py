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
  sparse checkout of manaflow-ai/cmux at the branch tip. A set's `overlay_files` come from the
  public ci-infra/stable overlay laid by CI. A consumer pinned to an older commit is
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
def materialized(entries: tuple[str, ...], cone: bool, root: Path = ROOT) -> frozenset[str]:
    """The tracked files a sparse checkout with these patterns holds, as git itself decides."""
    with tempfile.NamedTemporaryFile("w", suffix=".sparse", delete=False) as rules:
        rules.write("".join(f"{e}\n" for e in entries))
    try:
        out = _git("sparse-checkout", "check-rules", "-z", "--cone" if cone else "--no-cone",
                   "--rules-file", rules.name, stdin="\0".join(tracked_files(root)) + "\0", root=root)
    finally:
        os.unlink(rules.name)
    return frozenset(p for p in out.split("\0") if p)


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


def lays_ci_overlay(step: dict, checkout_path: str, root: Path) -> bool:
    """Whether this step lays ci-stable's scripts into the checkout's scripts/ci."""
    options = step.get("with") or {}
    uses = str(step.get("uses") or "").split("@")[0]
    dest = posixpath.join(checkout_path, OVERLAY_DIR)
    path = workflow_repo_cwd(options.get("path"))
    if uses.endswith(".github/actions/ci-infra-stable"):
        return path == checkout_path
    if uses.endswith(".github/actions/ci-infra-lay"):
        return options.get("what", "scripts") == "scripts" and path == dest
    if uses == "actions/download-artifact" and str(options.get("pattern") or "").startswith("ci-infra-overlay"):
        return path == dest

    run = str(step.get("run") or "")
    if ".github/scripts/nightly/ci-infra-overlay.sh" in run:
        # The nightly helper lays scripts in each of its publication and build checkouts.
        return True
    if checkout_path:
        return False
    for script in re.findall(r"scripts/ci/[\w./-]+\.sh|scripts/ci-infra-local-overlay\b", run):
        script_path = root / script
        if script_path.is_file():
            run += "\n" + script_path.read_text(encoding="utf-8", errors="replace")
    return (("ci-infra/stable" in run or "CI_INFRA_PIN" in run)
            and OVERLAY_DIR in run and re.search(r"\bcp(?:\s|[-])", run) is not None)


@lru_cache(maxsize=None)
def overlay_supplied(root: Path) -> frozenset[str]:
    """All the CI scripts and data the workflow's overlay supplies to the replay."""
    return frozenset(path.relative_to(root).as_posix()
                     for path in (root / OVERLAY_DIR).rglob("*")
                     if path.is_file() and "__pycache__" not in path.parts)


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
        if not rel.startswith(checkout_path + "/"):
            return None
        rel = rel.removeprefix(checkout_path + "/")
    elif any(rel == path or rel.startswith(path + "/") for path in other_checkouts):
        return None
    return rel if (root / rel).is_file() else None


def workflow_checkout_steps(workflow: Path, job_name: str, checkout_name: str, entries: list[str]):
    """The checkout path and steps that use it, through retries up to a different checkout of that path."""
    workflow_data = sparse_imports._load_workflow(workflow)
    job = (workflow_data.get("jobs") or {}).get(job_name) or {}
    steps = [step for step in job.get("steps") or [] if isinstance(step, dict)]
    start = next((index for index, step in enumerate(steps)
                  if str(step.get("name") or f"step {index}") == checkout_name
                  and str(step.get("uses") or "").startswith("actions/checkout@")), None)
    if start is None or (checkout_path := workflow_checkout_path(steps[start])) is None:
        return None, (), (), None
    other_checkouts = set()
    following = []
    for index, step in enumerate(steps):
        if str(step.get("uses") or "").startswith("actions/checkout@"):
            path = workflow_checkout_path(step)
            if path and path != checkout_path:
                other_checkouts.add(path)
            if index > start and path == checkout_path and workflow_sparse_entries(step) != entries:
                break
        elif index > start:
            following.append(step)
    default_cwd = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
    return checkout_path, following, tuple(other_checkouts), default_cwd


def workflow_run_scripts(workflow: Path, job_name: str, checkout_name: str, entries: list[str],
                         root: Path = ROOT) -> list[str]:
    """The listed scripts plus repository scripts invoked after one sparse checkout in a job."""
    checkout_path, steps, other_checkouts, default_cwd = workflow_checkout_steps(
        workflow, job_name, checkout_name, entries
    )
    if checkout_path is None:
        return []
    files = materialized(tuple(entries), False, root)
    run = []
    if checkout_path == "":
        run = [e.lstrip("/") for e in entries
               if not e.startswith("!") and e.lstrip("/") in files and e.endswith(RUN_SUFFIXES)]
    for step in steps:
        cwd = workflow_repo_cwd(step.get("working-directory") or default_cwd)
        for path, _code, _guarded in nightly_sim.scripts_invoked(step.get("run") or ""):
            rel = workflow_script_path(path, cwd, checkout_path, other_checkouts, root)
            if rel and rel not in run:
                run.append(rel)
    return run


def workflow_sets(root: Path = ROOT):
    """(label, files, run) for each non-cone sparse checkout in this repo's workflows."""
    full = jobs_with_a_full_checkout(root)
    for workflow, job, step, entries in sparse_imports.non_cone_sparse_steps(root):
        if (workflow, job) in full:
            continue
        path = root / ".github" / "workflows" / workflow
        files = materialized(tuple(entries), False, root)
        run = workflow_run_scripts(path, job, step, entries, root)
        checkout, following, _, _ = workflow_checkout_steps(path, job, step, entries)
        if checkout is not None and any(lays_ci_overlay(s, checkout, root) for s in following):
            files = files | overlay_supplied(root)
        yield f"{workflow} {job} {step}", files, run


def manifest_sets(root: Path = ROOT):
    """(label, files, run) for each external consumer's set in .github/standalone-files.json."""
    doc = json.loads((root / MANIFEST).read_text(encoding="utf-8"))
    for item in doc["sets"]:
        entries = item["files"]
        overlay_entries = item.get("overlay_files", [])
        files = materialized(tuple(entries), bool(item.get("cone", False)), root)
        if overlay_entries:
            files |= overlay_supplied(root).intersection(overlay_entries)
        run = item.get("run")
        if run is None:
            run = [e for e in entries + overlay_entries if e.endswith(RUN_SUFFIXES) and e in files]
        yield item["consumer"], files, list(run)


# --- static references ------------------------------------------------------------------------

_SH_DIR_VAR = re.compile(r"""^\s*(?:local\s+|readonly\s+|declare\s+\S+\s+)?([A-Za-z_][A-Za-z0-9_]*)=.*dirname.*(?:BASH_SOURCE|\$0)""")
_SH_SOURCE = re.compile(r"""^\s*(?:source|\.)\s+["']?(\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?|\$\(dirname\s+["']?\$(?:\{BASH_SOURCE(?:\[0\])?\}|0)["']?\))/([A-Za-z0-9_./-]+)""")
_JS_IMPORT = re.compile(r"""(?:\bfrom\s+|\bimport\s*\(\s*|\brequire\s*\(\s*|^\s*import\s+)["'](\.{1,2}/[^"']+)["']""", re.M)
_JS_EXTS = ("", ".ts", ".tsx", ".js", ".mjs", ".cjs", ".json", "/index.ts", "/index.js")


def _norm(rel: str) -> str | None:
    out = posixpath.normpath(rel)
    return None if out.startswith("..") else out


def static_refs(script: str, root: Path = ROOT) -> dict[str, str]:
    """Repository files `script` reaches by import or `source` -> the file that reaches it."""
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
    try:
        tree = ast.parse((root / script).read_text(encoding="utf-8"))
    except (OSError, SyntaxError, UnicodeDecodeError):
        return False
    for node in tree.body:
        if isinstance(node, ast.If) and "__name__" in ast.unparse(node.test) and "__main__" in ast.unparse(node.test):
            return True
    return False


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
        shutil.copyfile(src, target)


def find_misses(sets, root: Path = ROOT) -> list[str]:
    """One line per (set, run script, what it needs that the set leaves out)."""
    misses: list[str] = []
    baseline: dict[str, tuple[bool, str]] = {}
    done: set[tuple[frozenset[str], str]] = set()
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp) / "home"
        home.mkdir()
        for label, files, run in sets:
            run = [s for s in run if (root / s).is_file()]
            if not run:
                continue
            for script in run:
                if script not in files:
                    misses.append(f"{label}: {script} runs outside its sparse set")
                for dep, importer in sorted(static_refs(script, root).items()):
                    if dep not in files:
                        via = "" if importer == script else f" (via {importer})"
                        misses.append(f"{label}: {script} imports {dep}, not in its set{via}")
            runnable = [s for s in run if s.endswith(".py") and has_main_guard(s, root)
                        and (files, s) not in done]
            if not runnable or len(files) > MAX_COPY_FILES:
                continue
            alone = Path(tempfile.mkdtemp(dir=tmp))
            copy_set(files, alone, root)
            for script in runnable:
                done.add((files, script))
                if script not in baseline:
                    baseline[script] = load(root / script, root, home)
                if not baseline[script][0]:
                    continue  # does not load in the full tree either (a missing third-party module)
                ok, tail = load(alone / script, alone, home)
                if not ok:
                    misses.append(f"{label}: {script} fails to load with only its set:\n    "
                                  + tail.replace("\n", "\n    "))
            shutil.rmtree(alone, ignore_errors=True)
    return misses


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
    def test_smoke_checkouts_carry_the_app_copy_imports(self) -> None:
        smoke = "scripts/ci/fresh_home_launch_smoke.py"
        imports = set(sparse_imports.import_closure(smoke, ROOT))
        self.assertIn("scripts/ci/apfs_clone.py", imports)
        smoke_jobs = {"nightly-next-launch-smoke.yml smoke", "stable-next.yml smoke-26",
                      "stable-next.yml smoke-27"}
        checkouts = [(label, files) for label, files, _ in workflow_sets()
                     if " ".join(label.split(maxsplit=2)[:2]) in smoke_jobs]
        self.assertEqual(len(checkouts), 3, "expected Nightly plus both Stable smoke checkouts")
        for label, files in checkouts:
            with self.subTest(checkout=label):
                self.assertEqual(({smoke} | imports) - files, set())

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
                 if not item.get("cone") and not path.startswith("!") and not present(path)
                 and (path in item["files"] or path not in item.get("overlay_files", []))]
        self.assertEqual(stale, [], "a set names a file this tree no longer has: drop it here and in the consumer")

    def test_manifest_overlay_files_are_present(self) -> None:
        doc = json.loads((ROOT / MANIFEST).read_text(encoding="utf-8"))
        supplied = overlay_supplied(ROOT)
        missing = [f"{item['consumer']}: {path}" for item in doc["sets"]
                   for path in item.get("overlay_files", []) if path not in supplied]
        self.assertEqual(missing, [], "a set names a file missing from the ci-infra/stable overlay")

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
        self.assertEqual([item["name"] for item in doc["sets"] if "name" in item and item.get("overlay_files")],
                         [], "cmux-files fetches named sets from the selected cmux ref")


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

    def test_external_overlay_set_carries_only_its_declared_paths(self) -> None:
        root = self._repo({MANIFEST: "{}"})
        overlay = root / OVERLAY_DIR
        overlay.mkdir(parents=True)
        (overlay / "run.py").write_text("import helper\n", encoding="utf-8")
        (overlay / "helper.py").write_text("VALUE = 1\n", encoding="utf-8")
        manifest = root / MANIFEST
        item = {"consumer": "probe", "files": [], "overlay_files": [f"{OVERLAY_DIR}/run.py"]}
        manifest.write_text(json.dumps({"sets": [item]}), encoding="utf-8")

        self.assertEqual(find_misses(manifest_sets(root), root),
                         ["probe: scripts/ci/run.py imports scripts/ci/helper.py, not in its set"])
        item["overlay_files"].append(f"{OVERLAY_DIR}/helper.py")
        manifest.write_text(json.dumps({"sets": [item]}), encoding="utf-8")
        self.assertEqual(find_misses(manifest_sets(root), root), [])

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
            "      - uses: actions/download-artifact@v7\n        with:\n"
            "          pattern: ci-infra-overlay-test\n"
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
