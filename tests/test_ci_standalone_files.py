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

_spec = importlib.util.spec_from_file_location(
    "sparse_imports", Path(__file__).resolve().parent / "test_ci_sparse_checkout_imports.py")
sparse_imports = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sparse_imports)
_sim_spec = importlib.util.spec_from_file_location(
    "nightly_sim", ROOT / "scripts" / "nightly-sim" / "sim.py")
nightly_sim = importlib.util.module_from_spec(_sim_spec)
sys.modules["nightly_sim"] = nightly_sim
_sim_spec.loader.exec_module(nightly_sim)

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


def jobs_with_the_overlay(root: Path = ROOT) -> set[tuple[str, str]]:
    """(workflow, job) for each job that lays the ci-infra overlay over scripts/ci (RFD 0284): there
    scripts/ci holds cmux-infra's ci-stable copy, whose files can import a module this repository no
    longer tracks (#80529: ci-stable pr_router.py and self_edit_sweep.py import pr_merge_diff.py)."""
    found = set()
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        doc = sparse_imports._load_workflow(path)
        jobs = doc.get("jobs") if isinstance(doc, dict) else None
        for job_id, job in (jobs or {}).items():
            for step in (job or {}).get("steps") or []:
                options = (step.get("with") or {}) if isinstance(step, dict) else {}
                if (str(options.get("pattern") or "").startswith("ci-infra-overlay")
                        # the checkout path's scripts/ci: `scripts/ci` or `.ci-sparse/JOB/scripts/ci`
                        and ("/" + str(options.get("path") or "").strip("/")).endswith("/" + OVERLAY_DIR)):
                    found.add((path.name, str(job_id)))
    return found


def overlay_supplied(run: list[str], root: Path = ROOT) -> frozenset[str]:
    """The files under scripts/ci the run scripts reach, as they sit on disk: the overlay ships them."""
    return frozenset(dep for script in run if (root / script).is_file()
                     for dep in static_refs(script, root)
                     if dep.startswith(OVERLAY_DIR + "/") and (root / dep).is_file())


def _working_directory(job: dict, step: dict) -> str | None:
    """A literal run working directory, relative to the checkout root; None means it is dynamic."""
    defaults = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
    value = step.get("working-directory") or defaults or "."
    value = str(value).strip()
    for prefix in ("${{ github.workspace }}", "$GITHUB_WORKSPACE"):
        if value.startswith(prefix):
            value = value[len(prefix):].lstrip("/")
            break
    if not value:
        return "."
    if "${{" in value or "$" in value or value.startswith("/"):
        return None
    value = posixpath.normpath(value)
    return None if value == ".." or value.startswith("../") else value


def _run_script_path(path: str, working_directory: str, root: Path) -> str | None:
    """Resolve a script_invoked path against the step's checkout working directory."""
    path = str(path).strip("\"'")
    for prefix in ("$GITHUB_WORKSPACE/", "${GITHUB_WORKSPACE}/"):
        if path.startswith(prefix):
            rel = path[len(prefix):]
            break
    else:
        if path.startswith(("/", "$", ".publish-tooling/", ".nightly-signing-control/")):
            return None
        rel = posixpath.join(working_directory, path)
    rel = posixpath.normpath(rel)
    if rel == ".." or rel.startswith("../") or not rel:
        return None
    return rel if (root / rel).is_file() else None


def _checkout_run_scripts(workflow: str, job_name: str, checkout_name: str, root: Path = ROOT,
                         overlay: bool = False) -> list[str]:
    """Scripts started after one sparse root checkout and before the next root checkout."""
    doc = sparse_imports._load_workflow(root / ".github" / "workflows" / workflow)
    job = (doc.get("jobs") or {}).get(job_name) or {}
    steps = [step for step in job.get("steps") or [] if isinstance(step, dict)]
    start = next((i for i, step in enumerate(steps)
                  if str(step.get("name") or f"step {i}") == checkout_name
                  and str(step.get("uses") or "").startswith("actions/checkout@")), None)
    if start is None:
        return []
    found: list[str] = []
    for step in steps[start + 1:]:
        uses = str(step.get("uses") or "")
        if uses.startswith("actions/checkout@") and not (step.get("with") or {}).get("path"):
            break
        run = step.get("run")
        if not run:
            continue
        cwd = _working_directory(job, step)
        if cwd is None:
            continue
        for path, _code, _guarded in nightly_sim.scripts_invoked(str(run)):
            rel = _run_script_path(path, cwd, root)
            if rel is None and overlay:
                raw = str(path).strip("\"'")
                if not raw.startswith(("/", "$", ".publish-tooling/", ".nightly-signing-control/")):
                    candidate = posixpath.normpath(posixpath.join(cwd, raw))
                    if candidate.startswith(OVERLAY_DIR + "/"):
                        rel = candidate
            if rel and (root / rel).is_file() or (rel and overlay and rel.startswith(OVERLAY_DIR + "/")):
                if rel not in found:
                    found.append(rel)
    return found


def workflow_sets(root: Path = ROOT):
    """(label, files, run) for each non-cone sparse checkout and the scripts its later run steps start."""
    full = jobs_with_a_full_checkout(root)
    overlay = jobs_with_the_overlay(root)
    for workflow, job, step, entries in sparse_imports.non_cone_sparse_steps(root):
        if (workflow, job) in full:
            continue
        files = materialized(tuple(entries), False, root)
        run = [e.lstrip("/") for e in entries
               if not e.startswith("!") and e.lstrip("/") in files and e.endswith(RUN_SUFFIXES)]
        run += [script for script in _checkout_run_scripts(workflow, job, step, root, (workflow, job) in overlay)
                if script not in run]
        if (workflow, job) in overlay:
            files = files | frozenset(script for script in run if script.startswith(OVERLAY_DIR + "/"))
            files = files | overlay_supplied(run, root)
        yield f"{workflow} {job} {step}", files, run


def manifest_sets(root: Path = ROOT):
    """(label, files, run) for each external consumer's set in .github/standalone-files.json."""
    doc = json.loads((root / MANIFEST).read_text(encoding="utf-8"))
    for item in doc["sets"]:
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
            for script in run:
                if script not in files:
                    if (root / script).is_file():
                        misses.append(f"{label}: {script} runs but is not in its set")
                    continue
                if not (root / script).is_file():
                    continue  # an overlay-provided script is not tracked in this repository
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
    """(job, scalar node, step name) for each actions/checkout step in workflow PATH with a non-cone block-literal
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
                name = _node_get(step, "name")
                yield str(job_key.value), raw, str(name.value if name is not None else f"step {index}")


def missing_deps(entries: list[str], root: Path = ROOT, run: list[str] | None = None,
                 overlay: bool = False) -> list[str]:
    """The repository files a sparse checkout's run scripts need, including the scripts themselves."""
    files = materialized(tuple(entries), False, root)
    if run is None:
        run = [e.lstrip("/") for e in entries
               if not e.startswith("!") and e.lstrip("/") in files and e.endswith(RUN_SUFFIXES)]
    deps = set()
    for script in run:
        supplied = overlay and script.startswith(OVERLAY_DIR + "/")
        if script not in files and not supplied and script in tracked_files(root):
            deps.add(script)
        if (root / script).is_file():
            # Only a tracked file can join a sparse list; an untracked one on disk came from the overlay.
            deps.update(dep for dep in static_refs(script, root)
                        if dep not in files and dep in tracked_files(root)
                        and not (overlay and dep.startswith(OVERLAY_DIR + "/")))
    return sorted(deps)


def fix_workflow_sets(root: Path = ROOT) -> list[str]:
    """Add each run script's missing static imports to its workflow's sparse list, in place; returns one
    line per file added. The load check still runs in the test: a file read at import is not an import."""
    added = []
    full = jobs_with_a_full_checkout(root)
    for path in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        edits = []
        for job, node, step in sparse_list_nodes(path):
            if (path.name, job) in full:
                continue
            entries = sparse_imports.sparse_entries(node.value)
            is_overlay = (path.name, job) in jobs_with_the_overlay(root)
            run = _checkout_run_scripts(path.name, job, step, root, is_overlay)
            deps = missing_deps(entries, root, run, is_overlay)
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
                "          sparse-checkout: |\n            scripts/run.py\n\n          sparse-checkout-cone-mode: false\n"
                "      - run: python3 scripts/run.py\n")

    def _repo(self) -> Path:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        files = {".github/workflows/w.yml": self.WORKFLOW,
                 "scripts/run.py": "import helper\nif __name__ == '__main__':\n    pass\n",
                 "scripts/helper.py": "def f():\n    import deep\n", "scripts/deep.py": ""}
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
        self.assertEqual(fix_workflow_sets(root), ["w.yml job: scripts/deep.py", "w.yml job: scripts/helper.py"])
        text = (root / ".github/workflows/w.yml").read_text()
        self.assertIn("          sparse-checkout: |\n            scripts/run.py\n            scripts/deep.py\n"
                      "            scripts/helper.py\n\n          sparse-checkout-cone-mode: false\n", text)
        self.assertIn("# the runner and nothing else", text)
        self.assertEqual(find_misses(workflow_sets(root), root), [])
        self.assertEqual(fix_workflow_sets(root), [], "a second run changes nothing")

    def test_fix_adds_a_run_only_script(self) -> None:
        root = self._repo()
        workflow = (root / ".github/workflows/w.yml").read_text()
        workflow = workflow.replace("            scripts/run.py\n", "            scripts/helper.py\n", 1)
        (root / ".github/workflows/w.yml").write_text(workflow)
        self.assertEqual(fix_workflow_sets(root), ["w.yml job: scripts/deep.py", "w.yml job: scripts/run.py"])
        self.assertEqual(find_misses(workflow_sets(root), root), [])

    def test_fix_resolves_a_run_script_from_working_directory(self) -> None:
        root = self._repo()
        files = {
            ".github/workflows/w.yml": (
                "on: push\njobs:\n  job:\n    runs-on: x\n    steps:\n"
                "      - uses: actions/checkout@v6\n        with:\n"
                "          sparse-checkout: |\n            cmux-next-ios/rust/lib.sh\n"
                "          sparse-checkout-cone-mode: false\n"
                "      - working-directory: cmux-next-ios/rust\n"
                "        run: ./scripts/run.sh\n"),
            "cmux-next-ios/rust/scripts/run.sh": 'source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"\n',
            "cmux-next-ios/rust/scripts/lib.sh": "true\n",
        }
        for rel, text in files.items():
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        _git("add", "-A", root=root)
        tracked_files.cache_clear()
        materialized.cache_clear()
        self.assertEqual(fix_workflow_sets(root), [
            "w.yml job: cmux-next-ios/rust/scripts/lib.sh",
            "w.yml job: cmux-next-ios/rust/scripts/run.sh",
        ])
        self.assertEqual(find_misses(workflow_sets(root), root), [])

    def test_overlay_run_scripts_are_supplied_without_sparse_entries(self) -> None:
        root = self._repo()
        workflow = (root / ".github/workflows/w.yml").read_text()
        workflow = workflow.replace(
            "            scripts/run.py\n",
            "",
            1,
        ).replace(
            "      - run: python3 scripts/run.py\n",
            "      - uses: actions/download-artifact@v7\n        with:\n"
            "          pattern: ci-infra-overlay-job\n          path: scripts/ci\n"
            "      - run: python3 scripts/ci/overlay.py\n")
        (root / ".github/workflows/w.yml").write_text(workflow)
        for rel, text in {
            "scripts/ci/overlay.py": "import helper\n",
            "scripts/ci/helper.py": "VALUE = 1\n",
        }.items():
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        _git("add", ".github/workflows/w.yml", root=root)
        tracked_files.cache_clear()
        materialized.cache_clear()
        self.assertEqual(find_misses(workflow_sets(root), root), [])
        self.assertEqual(fix_workflow_sets(root), [])


if __name__ == "__main__":
    if sys.argv[1:] == ["--fix"]:
        print("\n".join(fix_workflow_sets()) or "nothing to add")
    else:
        unittest.main()
