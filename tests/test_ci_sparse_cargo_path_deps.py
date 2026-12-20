#!/usr/bin/env python3
"""A sparse checkout that runs cargo on the cmux-tui workspace carries every package that workspace loads.

cargo loads every workspace member and every path dependency, path [patch] and `workspace.dependencies` path before it
builds even one package (`cargo build -p cmux-cas` too), and a member whose folder is missing fails the whole command:
`failed to read workers/cmux-vm/cli/crates/cmux-vm/Cargo.toml: No such file or directory`. cmux-tui's manifests point
outside `cmux-tui/` (cmux-tui's bin crate links `workers/cmux-vm/cli` in process), so a list that names only
`/cmux-tui/` breaks the day a manifest adds such a path, with no change to the workflow. That happened to
cmux-next-web-bundle-publish.yml's cas/1 job: every new web key from then on published its pointer without `cas`
(RFD 0166's web update on cas/1 reached nobody), and the job is continue-on-error, so nothing went red.

For every job (and composite action) that runs `cargo` and checks out `cmux-tui/Cargo.toml` with a `sparse-checkout`
list, this test computes the workspace's package closure from the manifests (members, and the path sources of
dependencies, dev-, build- and target dependencies, `[workspace.dependencies]` and `[patch]`, transitively) and asks
git which of each package's files the list leaves out: it builds a throwaway repo with each package's Cargo.toml and
one file under its src/, runs `git sparse-checkout set` with the list verbatim (`--no-cone` when the step says
`sparse-checkout-cone-mode: false`, else `--cone`, actions/checkout's default), and reads `git ls-files -t`.
A job that runs cargo through build-web-bundles.sh counts; a job that runs scripts/cmux-next/sparse_cargo_paths.py --add
after its checkout adds the closure itself. Only the workspace checkout (no `path`) is judged. There is no allowlist.

Run: python3 tests/test_ci_sparse_cargo_path_deps.py
"""
from __future__ import annotations

import bisect
import functools
import glob
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest

import yaml
# scripts/cmux-next/sparse_cargo_paths.py, loaded by path: the workflows call it, so the test and they share one closure.
import importlib.util as _gen_importlib  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
_gen_spec = _gen_importlib.spec_from_file_location(
    "sparse_cargo_paths", Path(__file__).resolve().parents[1] / "scripts/cmux-next/sparse_cargo_paths.py")
sparse_cargo_paths = _gen_importlib.module_from_spec(_gen_spec)
_gen_spec.loader.exec_module(sparse_cargo_paths)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKSPACE = "cmux-tui/Cargo.toml"
CARGO = re.compile(r"(^|[\s;&|(`])cargo\s+(\+\S+\s+)?(build|check|clippy|test|nextest|run|doc|bench|metadata)\b")
# Scripts that run cargo on the cmux-tui workspace themselves: a job that runs one is a cargo job, and its sparse list
# must carry the workspace manifest too. build-web-bundles.sh runs webviews/scripts/gen-github-refs-wasm.mjs (#79065);
# the web bundle publish's sparse push checkout had no cmux-tui/ and every push run failed (run 48623994795).
CARGO_VIA = re.compile(r"scripts/cmux-next/build-web-bundles\.sh")
# The generator: a job that runs it after its checkout adds the closure itself, so its list needs none of it.
GENERATOR = re.compile(r"scripts/cmux-next/sparse_cargo_paths\.py\s+--add\b")


@functools.cache
def tracked_files() -> tuple[str, ...]:
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return tuple(sorted(out.split("\0")))


def tracked(folder: str) -> list[str]:
    """The tracked files under FOLDER, from one ls-files of the whole repo."""
    files, prefix = tracked_files(), folder.rstrip("/") + "/"
    i = bisect.bisect_left(files, prefix)
    out = []
    while i < len(files) and files[i].startswith(prefix):
        out.append(files[i])
        i += 1
    return out


def workspace_packages() -> list[str]:
    """The folders of every package cargo loads for the cmux-tui workspace, repo-relative."""
    return sparse_cargo_paths.workspace_packages(ROOT)[0]


def needed_files(packages: list[str]) -> list[str]:
    """Each package's Cargo.toml and one tracked file under its src/ (cargo infers targets from it)."""
    files = []
    for pkg in packages:
        files.append(f"{pkg}/Cargo.toml")
        src = tracked(f"{pkg}/src")
        if src:
            files.append(src[0])
    return files


def checkouts() -> list[tuple[str, str, list[str], bool, bool]]:
    """(file, job, sparse patterns, cone, via a script) for each sparse actions/checkout in a job that runs cargo."""
    found = []
    docs = sorted(ROOT.glob(".github/workflows/*.yml")) + sorted(ROOT.glob(".github/actions/*/action.yml"))
    for doc in docs:
        data = _safe_load_yaml(doc.read_text()) or {}
        jobs = dict(data.get("jobs") or {})
        if isinstance(data.get("runs"), dict):
            jobs["(composite)"] = data["runs"]
        for name, job in jobs.items():
            steps = (job or {}).get("steps") or []
            runs = [str(s.get("run") or "") for s in steps if isinstance(s, dict)]
            via = any(CARGO_VIA.search(r) for r in runs)
            if not via and not any(CARGO.search(r) for r in runs):
                continue
            if any(GENERATOR.search(r) for r in runs):
                continue
            for step in steps:
                if not isinstance(step, dict) or not str(step.get("uses") or "").startswith("actions/checkout@"):
                    continue
                w = step.get("with") or {}
                # Only the workspace checkout: a side checkout under a path (a node pin, a tools folder) runs no cargo.
                if str(w.get("path") or ".").strip("./"):
                    continue
                sparse = w.get("sparse-checkout")
                if not sparse or "${{" in str(sparse):
                    continue
                patterns = [line.strip() for line in str(sparse).splitlines()
                            if line.strip() and not line.strip().startswith("#")]
                cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                found.append((str(doc.relative_to(ROOT)), name, patterns, cone, via))
    return found


def left_out(patterns: list[str], cone: bool, files: list[str]) -> tuple[bool, list[str]]:
    """(whether the list checks out the workspace manifest, the needed files it leaves out), as git decides."""
    with tempfile.TemporaryDirectory(prefix="sparse-cargo-") as tmp:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        env.pop("BASH_ENV", None)

        def git(*args: str) -> str:
            return subprocess.run(["git", *args], cwd=tmp, env=env, capture_output=True, text=True,
                                  check=True).stdout

        git("init", "-q")
        for f in files:
            p = Path(tmp) / f
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text("x\n")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
        subprocess.run(["git", "sparse-checkout", "set", "--cone" if cone else "--no-cone", "--stdin"], cwd=tmp,
                       env=env, input="\n".join(patterns) + "\n", capture_output=True, text=True, check=True)
        skipped = {line[2:] for line in git("ls-files", "-t").splitlines() if line.startswith("S ")}
        return WORKSPACE not in skipped, sorted(f for f in files if f in skipped)


class SparseCargoPathDepsTest(unittest.TestCase):
    def test_workspace_reaches_outside_cmux_tui(self):
        # The closure walk itself: cmux-tui's bin crate links workers/cmux-vm/cli by path.
        self.assertIn("workers/cmux-vm/cli/crates/cmux-vm", workspace_packages())

    def test_every_cargo_sparse_checkout_carries_the_workspace(self):
        files = needed_files(workspace_packages())
        misses, judged = [], {}
        for doc, job, patterns, cone, via in checkouts():
            key = (tuple(patterns), cone)
            if key not in judged:
                judged[key] = left_out(patterns, cone, files)
            builds, missing = judged[key]
            if via and not builds:
                misses.append(f"{doc} job {job}: runs cargo through a script but its sparse-checkout leaves out "
                              f"{WORKSPACE}")
            elif builds and missing:
                dirs = sorted({os.path.dirname(m).removesuffix("/src") for m in missing})
                misses.append(f"{doc} job {job}: its sparse-checkout leaves out {', '.join(dirs)}")
        self.assertEqual(misses, [], "cargo loads every package of the cmux-tui workspace; add these folders:\n"
                         + "\n".join(misses))


    def test_the_generator_adds_the_whole_closure_to_a_sparse_checkout(self):
        files = needed_files(workspace_packages())
        with tempfile.TemporaryDirectory(prefix="sparse-gen-") as tmp:
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            env.pop("BASH_ENV", None)
            run = lambda *a: subprocess.run(a, cwd=tmp, env=env, capture_output=True, text=True, check=True)
            run("git", "init", "-q")
            for f in files:
                p = Path(tmp) / f
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text((ROOT / f).read_text() if f.endswith("Cargo.toml") else "x\n")
            run("git", "add", "-A")
            run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
            run("git", "sparse-checkout", "set", "--no-cone", "/webviews/")
            res = run(sys.executable, "-I", str(ROOT / "scripts/cmux-next/sparse_cargo_paths.py"), "--add")
            skipped = [line[2:] for line in run("git", "ls-files", "-t").stdout.splitlines() if line.startswith("S ")]
            self.assertEqual(skipped, [], res.stdout)


if __name__ == "__main__":
    unittest.main()
