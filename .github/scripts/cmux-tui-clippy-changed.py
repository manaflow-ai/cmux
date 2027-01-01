#!/usr/bin/env python3
"""Run `cargo clippy --all-targets` on each cmux-tui workspace package a change touches; compile errors fail.

Usage: cmux-tui-clippy-changed.py [--repo ROOT] [--base SHA] [--panic-ratchet JSONL [--compare-base]]

PR CI never runs cmux-tui.yml (dispatch only), whose workspace clippy is the
only `--all-targets` lint of cmux-tui, and the fast tier's cargo entries only
run tests. So #23163 and #23372 landed clippy reds in cmux-tui/crates/cmux-tui/tests/
and broke base clippy for everyone. This lints the cmux-tui workspace members
owning a changed .rs file or Cargo.toml between --base and HEAD (tests, benches
and examples included), plus every member that depends on one of them, in one
`cargo clippy --keep-going` so each red package is reported. Members and their
path dependencies come from `cargo metadata --no-deps`. A change to the workspace
manifest or the lockfile is read, not taken as everything: a Cargo.lock change reaches
each member whose own entry changed or that uses (through any crate) an entry added,
removed or bumped; a manifest change reaches new members and the users of a changed
`[workspace.dependencies]` entry (default-members and non-dev/test profiles reach none).
Any other manifest table (lints, dev/test profile, patch, workspace.package), an unreadable
or reformatted lock, a clippy config, the toolchain pin, or no usable base lints the
whole workspace. Post-merge calls lint since the plan's base (the last judged batch);
before, they passed no base and every one linted all 225 members (job 140499897736,
15.8 min); 18 of the 22 batch windows on 11-26..27 touched the lock or the manifest. Packages in a workspace of their own (the app FFI
workspace with cmux-rd-ffi, cmux-rd-host, ...) and vendored crates are not members and stay with
cmux-tui.yml's dispatch run. Which files map to which package is
cmux-tui-fmt-changed.py's rule, shared from there.

--panic-ratchet JSONL runs the panic ratchet (scripts/cmux-next/rust_panic_ratchet.py,
plans/cmux-next/rust-panic-free.md) on the same packages instead: their production
targets (--lib --bins) are linted with the ratchet's flags into JSONL, and the ratchet
judges the counts against the baseline at HEAD. Only cmux-tui.yml ran it before, so
#27935 landed two acpmux indexing_slicing hits that turned base red. A crate the run
does not check keeps its baseline (the ratchet names it in a warning).

The clippy run passes clippy the ratchet's flags too (`-- <ratchet flags> --cap-lints warn`, the ratchet's own
argument list), so the ratchet's run after it finds every lib and bin unit fresh and cargo replays their cached
JSON instead of checking them again. Clippy keeps its arguments in each workspace unit's fingerprint, so with two
argument lists the target kept flipping: in 23 pool clippy-changed steps on 2026-11-27 the ratchet re-checked 155
of the 160 workspace crates the clippy step had just checked, 267 s median and 5,042 s in all (44% of the step).
The clippy step neither prints nor annotates the ratchet's lint codes (RATCHET_LINTS: they are the ratchet's to
judge, and lints never fail this step), so its output and verdict are what they were. The ratchet keeps its own
`--lib --bins` run because cargo's JSON does not say which messages came from a crate's test build (`target.test`
says only that a target is tested by default), so a filter of the --all-targets run would count test code. Leo:
"cache, fast, the whole nine yards"; "Okay, surely we don't need to do that many Linux builds, do we?".

The ratchet's run adds `--examples` (ratchet_targets) so it resolves features as the --all-targets run did. Cargo's
resolver 2 turns on dev-dependency features only when a run selects a dev target (tests, examples or benches), so
`--lib --bins` built every unit a dev-dependency reaches with other features, under other hashes, and checked them
again in spite of the shared flags: job 140844832708 (run 46101326583, 2026-11-28) spent 324 s of its 1,158 s
re-checking 56 units, zbus, zvariant and iroh among them, and the cmux-tui-core, cmux-terminal-client and acpmux-tui
chain. With `--examples` the run is fresh and cargo replays it. Example units' messages say `"kind": ["example"]`
and the ratchet skips them, so it still counts lib and bin code only. Leo: "de facto, im asking for 99% fewer
minutes of ci time, period." "whatever we need to cut, we cut."

After a clippy step that linted the base seed's target as `--workspace` (seeded_scope), the ratchet lints the same
`--workspace` resolve too (ratchet_scope) and keeps only the members a `-p` run would have built (ratchet_reach), so
its units stay Fresh: with `-p` it rebuilt ~52 dependency units and ~52 members after every such step.

A member the change does not touch, linted only because it depends on one it does (with_dependents), is checked
as `--lib --bins --examples` (DEPENDENT_TARGETS), not `--all-targets`: its own tests and benches did not change,
and its library and binaries are what a change elsewhere breaks by changing an API they use. The members the change
touches keep every target. One cargo command cannot give two packages different targets, so a seeded run with the
workspace-hack (seeded_scope) runs two (split_targets): the touched members with `--all-targets`, then the
dependents with DEPENDENT_TARGETS, each with the hack so both keep the seed's resolve (`--examples` keeps the
dev-dependency features of the `--all-targets` resolve, as for the ratchet below, whose run then finds every unit
Fresh). A dependent's test target that names a changed API is still checked post-merge by cmux-tui-clippy-seed.yml's
whole-workspace `--all-targets` run, whose verdict pull requests read. Job 142203384937 (2026-11-30) changed acpmux
and checked 10 dependents' tests and benches too: cmux-tui alone (3 bins, 12 test targets) took 5.2 of its 15.5
minutes. Leo: "de facto, im asking for 99% fewer minutes of ci time, period."

--compare-base (with --panic-ratchet and a base): when HEAD is over the baseline, it lints
the same packages at the base too, then judges HEAD with the ratchet's --base-clippy-json:
a crate the base already has over its row is red only for hits HEAD adds. A HEAD within the
baseline is green without the base lint, which could only excuse counts, and so is a HEAD whose every count
over the baseline has all its hits in files the change does not touch (the ratchet's --untouched-is-base:
the base's drift, which the base lint would only excuse). cmux-next fast gates use it on a pull
request merged with a tip whose baseline went down since the pull request's own ratchet
ran (cmux_next_fast_gates.py), so a base ratchet red never reads as the pull request's.

A stale lockfile is named as such: when cargo refuses to update a Cargo.lock under --locked,
no lint ran, so the lint and ratchet messages would send the reader to fix lints that do not
exist (#42133 went red on 15 checks for a thiserror bump on the base, and its lane reran this
job twice). The error then names the lockfile and `scripts/cmux-next/cargo-locks.py fix`.
A manifest change in a package the workspace excludes but a member builds by path (cmux-tui/crates/cmux-rd-host:
cmux-tui and cmux-tui-lib depend on it) lints nothing here, yet its version is in cmux-tui/Cargo.lock. #67155
bumped cmux-rd-host to 0.2.11 with the lock still at 0.2.10; this check said "no cmux-tui workspace package
changed" and passed, and every `--locked` cmux-tui build on feat-cmux-next then stopped on the lock (cmux#67912).
Such a change is resolved with `cargo metadata --locked` (no build, seconds) before that early pass
(lock_reached_by_path), and a stale lock is red with the same error.

Lints never fail the check (Leo, 2026-11-20, after two base clippy lints turned this required check red on
every feat-cmux-next pull request: "Why is lint even stopping stuff instead of just being oops"). Clippy runs
with `--cap-lints warn`, so every lint, even one a crate denies with `#![deny]` or a Cargo `[lints]` table,
is a warning; each one is printed as a `::warning file=...` annotation and listed in the step summary, and
the lint is fixed forward. The check fails only when the code does not build: a rustc error (an `E` code or
no code), a failed `cargo metadata`, or a stale lockfile. The panic ratchet (--panic-ratchet) still fails on
a new panic site: it guards against crashes in production code, not style.

--lints-on-changed-lines (cmux-next fast gates' compile job) holds the change's own lines to `-D warnings`: a lint
whose primary span is on a line BASE..HEAD adds or edits fails the step as an `::error file=` annotation; every other
lint stays a warning. Leo, 2026-11-29: "a lot of these should be deterministic/should honestly block changes from
going in, like this is lint level stuff you would've seen block scompiles and thereforeshouldnt merge". The clippy
command and its arguments are unchanged (the lints are judged from the JSON it already prints, and cargo replays a
fresh unit's lints from the warm target), so the warm target stays warm and the step costs no extra build. The base's
own lints never block a pull request: only lines the pull request writes are judged.

A lint the change orphans is the change's own too: an `unused_imports` or `dead_code` lint on a line the change does
not touch, naming an item whose references the change deletes (more of the name on its removed lines than on its
added ones, orphan_names()), blocks like one on its own line. Only removed lines in the lint's own crate count:
rustc judges `dead_code` and `unused_imports` within one crate, so a deletion in another crate cannot orphan the item.
Counting every crate blamed #77258 (acpmux only) for cmux-tui's old dead `fn pin`, because its deleted acpmux lines
said `Box::pin(` (run 48098878355). Removing an item's last caller leaves the import or the
item itself unused on an untouched line, so the changed-lines rule passed it and the base went red for every
`-D warnings` build: #76577 deleted the callers of `in_dev_bundle` and nine Cloud v1 items, and `cargo clippy -p
cmux-tui-lib --lib -- -D warnings` (acpmux with hub-carrier) failed on feat-cmux-next for every lane after it (run
48047652942, fixed by #77258). The judgement reads only the diff and the lints the run already printed: no build.

A base red costs no whole run. cmux-tui-clippy-seed.yml's whole-workspace run records which members its commit fails
to compile (CMUX_CLIPPY_VERDICT_OUT, write_verdict()), with the ids of everything each red rests on; a pull request's
step reads the newest one (CMUX_CLIPPY_BASE_VERDICT, scripts/ci/clippy-base-seed.sh verdict) and neither lints nor
ratchet-judges a member it does not touch that is red there with the same inputs, or the same red files, at its base
(or a user of such a member's library). The members it touches are linted and judged as before, and the step prints the base-red notice
beside their own pass or fail. Before, the step learned of the base red only after its whole run: 32% of 60 failed
clippy-changed steps sampled on 2026-11-27 ended in a base red, ~12 min each.

--autofixed-ok HEAD_SHA (feat-cmux-next pull requests, while vars.CMUX_PR_AUTOFIX_PUSH is 1): a red that
the PR autofix repairs is not a red (with lints capped, the red this still covers is one no JSON
diagnostic explains, such as a lint cargo stopped on). The job applies what cmux-next-pr-autofix.yml applies
(scripts/cmux-next/autofix-clippy.sh: `cargo clippy --fix --all-targets` on the packages owning the
changed .rs files, then `cargo fmt` on them), keeps only the files the pull request changes (what
pr-autofix-apply.sh --changed lets the push carry) and lints again. Green then: the job passes with an
"autofixed" notice, and the PR autofix push (cmux-next-pr-autofix-push.yml on main) brings the fix
commit, whose own run lints strictly. A head that is already an autofix commit (an Autofix-Run trailer),
or a red the fix leaves, fails as before. 11-13..19: clippy was one of the mechanical-only reds on 793
PR heads (cmuxterm-hq docs/ci/bottleneck-and-skip-candidates-2026-11-21.md, section 3). Leo: "WHY IS
lint even stopping stuff instead of just being oops".
"""

from __future__ import annotations

import argparse
from collections import defaultdict, deque
import fnmatch
import importlib.util
import json
import os
import posixpath
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import tomllib
from typing import NamedTuple


def _load_fmt_changed():
    spec = importlib.util.spec_from_file_location("cmux_tui_fmt_changed", Path(__file__).with_name("cmux-tui-fmt-changed.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fmt_changed = _load_fmt_changed()
ROOT = fmt_changed.ROOT
WHOLE_WORKSPACE = frozenset({
    f"{ROOT}/Cargo.toml", f"{ROOT}/Cargo.lock", f"{ROOT}/clippy.toml", f"{ROOT}/.clippy.toml",
    f"{ROOT}/rust-toolchain.toml", f"{ROOT}/rust-toolchain", f"{ROOT}/.cargo/config.toml",
    # The ratchet's source, measured baseline, and plan are workspace-wide inputs.
    # A baseline-only change must run the ratchet rather than taking the no-package fast path.
    "scripts/cmux-next/rust_panic_ratchet.py",
    "scripts/cmux-next/rust-panic-baseline.json",
    "plans/cmux-next/rust-panic-free.md",
})
# The workspace manifest and the lockfile are read, not taken as "every member" (narrowed()).
MANIFEST, LOCKFILE = f"{ROOT}/Cargo.toml", f"{ROOT}/Cargo.lock"
BASELINE_PATH = "scripts/cmux-next/rust-panic-baseline.json"
EVERY_MEMBER = WHOLE_WORKSPACE - {MANIFEST, LOCKFILE}
# Non-baseline workspace-wide ratchet inputs that cannot be narrowed by crate row.
ALWAYS_WHOLE_RATCHET = EVERY_MEMBER - {BASELINE_PATH}
# The root package's own tables in the workspace manifest (the root is a package too): a change there is the root
# package's own change.
PACKAGE_TABLES = frozenset({"package", "lib", "bin", "test", "bench", "example", "dependencies", "dev-dependencies",
                            "build-dependencies", "target", "features", "lints", "badges"})
# The profiles a `cargo clippy --all-targets` unit can be built with (test inherits dev).
CHECK_PROFILES = frozenset({"dev", "test"})
RATCHET = "scripts/cmux-next/rust_panic_ratchet.py"
# Every lint is a warning, whatever level a crate or a Cargo [lints] table gives it; only compile errors fail.
CAP_LINTS = ["--cap-lints", "warn"]
# rustc's own error codes; a lint's code is its name (`clippy::needless_return`, `dead_code`).
COMPILE_ERROR_CODE = re.compile(r"^E\d{4}$")
# cargo's and rustc's closing lines after errors: they say how many, not what, so they never decide the verdict.
ERROR_SUMMARY = re.compile(r"^(?:aborting due to |could not compile |\d+ previous errors?)")
CARGO_ERROR = re.compile(r"^error(?:\[|: )")
MAX_ANNOTATIONS = 50
# Exit code for a compiler killed by the kernel (128 + SIGKILL): the fleet's required checks treat
# exit > 128 as a runner fault to retry rather than exit 1 (a cached verdict on the PR's inputs).
KILLED_RC = 137
LIB_KINDS = frozenset({"lib", "rlib", "dylib", "cdylib", "staticlib", "proc-macro"})
# Cargo's own words for a Cargo.lock that no longer matches its manifests under --locked: each spelling
# scripts/cmux-next/cargo-locks.py knows (cargo changed the sentence, and a missing lock is "create").
STALE_LOCK = re.compile(r"(?:cannot (?:update|create) the lock file|the lock file) (?P<path>.+?) "
                        r"(?:because|needs to be updated but) --locked was passed")
_PACKAGE_ID_RE = re.compile(r'"package_id"\s*:\s*"([^"\\]+)"')
_SKIP_CARGO_JSON_PREFIXES = (
    '{"reason":"compiler-artifact",',
    '{"reason": "compiler-artifact",',
    '{"reason":"build-script-executed",',
    '{"reason": "build-script-executed",',
    '{"reason":"build-finished",',
    '{"reason": "build-finished",',
)


def ratchet_flags(repo: Path) -> list[str]:
    """The ratchet's clippy flags (`-W clippy::...` pairs), or none when this checkout has no ratchet to ask."""
    ratchet = repo / RATCHET
    if not ratchet.is_file():
        return []
    try:
        return subprocess.run([sys.executable, str(ratchet), "--flags"], check=True,
                              stdout=subprocess.PIPE, text=True).stdout.split()
    except (OSError, subprocess.CalledProcessError):
        return []


def lint_args(flags: list[str]) -> list[str]:
    """The clippy run's arguments: its targets, and after `--` the ratchet's flags and the lint cap, in the
    ratchet's order, so the two runs share each unit's fingerprint (see the module docstring)."""
    return ["--all-targets", "--message-format=json", "--", *flags, *CAP_LINTS]


def flag_lints(flags: list[str]) -> frozenset[str]:
    """The lint codes `-W` FLAGS turn on (`clippy::unwrap_used`, ...)."""
    return frozenset(lint for flag, lint in zip(flags, flags[1:]) if flag == "-W")


def stale_lock(line: str, repo: Path) -> str | None:
    """The repository-relative lockfile a cargo stderr line refuses to update under --locked, or None."""
    if (found := STALE_LOCK.search(line)) is None:
        return None
    path = Path(found["path"])
    try:
        return path.resolve().relative_to(repo.resolve()).as_posix()
    except ValueError:
        return found["path"]


def stale_lock_error(title: str, lock: str) -> str:
    """The annotation for a run cargo stopped at a stale lockfile: no lint ran, so a rerun or a lint fix cannot help."""
    return (f"::error title={title} (stale Cargo.lock)::{lock} does not match its manifests on this merge ref (often: "
            f"the base changed a dependency after the branch was cut), so cargo --locked stopped before any lint ran. "
            f"Merge the base branch into the branch, run `scripts/cmux-next/cargo-locks.py fix` from the repository "
            f"root and commit the Cargo.lock files it changed; rerunning the job does not help")


def path_dependency_manifests(paths: list[str], workspace: dict[str, str], requires: dict[str, set[str]]) -> list[str]:
    """The changed manifests (repository-relative) of packages a member builds by path that are not members."""
    reached = set().union(*requires.values()) - workspace.keys() if requires else set()
    return sorted(path for path in paths
                  if path.endswith("/Cargo.toml") and path.rsplit("/", 1)[0] in reached)


def lock_reached_by_path(repo: Path, manifests: list[str]) -> int | None:
    """Resolve the workspace under --locked when MANIFESTS (path dependencies outside it) changed: 1 and the
    stale-lock error when the lockfile no longer matches, None when it does or cargo could not judge it."""
    print(f"cmux-tui-clippy-changed: {', '.join(manifests)} changed outside the workspace members, which build it "
          f"by path; checking {LOCKFILE} with cargo metadata --locked", flush=True)
    try:
        done = subprocess.run(["cargo", "metadata", "--locked", "--format-version", "1"], cwd=repo / ROOT,
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"::warning title=cmux-tui clippy::could not check {LOCKFILE} ({error}); not judged here")
        return None
    if done.returncode == 0:
        return None
    sys.stderr.write(done.stderr)
    if lock := next((found for line in done.stderr.splitlines() if (found := stale_lock(line, repo))), None):
        print(stale_lock_error("cmux-tui clippy", lock))
        return 1
    print(f"::warning title=cmux-tui clippy::cargo metadata --locked exited {done.returncode} (above), not on a "
          f"stale lock; not judged here")
    return None


def borrowed_sources(packages: list[dict], top: Path) -> dict[str, set[str]]:
    """Directories (repository-relative) holding a member's target sources outside its own manifest directory, with
    the members that build them. cmux-tui-lib's [lib] and [[bin]] are `path = "../cmux-tui/src/main.rs"` (#60340), so
    a file under crates/cmux-tui/src is cmux-tui-lib's too, and its `#[cfg(test)]` modules compile only there: mapping
    a changed file to the nearest Cargo.toml alone linted cmux-tui and never cmux-tui-lib, so cmux#67177's changed
    fresh_tests.rs was never compiled by this required check. Build scripts are left out (their own rule)."""
    found: dict[str, set[str]] = defaultdict(set)
    for package in packages:
        home = Path(package["manifest_path"]).resolve().parent
        for target in package.get("targets", []):
            # A metadata without src_path (the self-test's fake cargo) has no target to borrow from.
            if "custom-build" in target.get("kind", []) or not target.get("src_path"):
                continue
            where = Path(target["src_path"]).resolve().parent
            if where.is_relative_to(home) or not where.is_relative_to(top):
                continue
            found[where.relative_to(top).as_posix()].add(package["name"])
    return dict(found)


def borrowers(paths: list[str], borrowed: dict[str, set[str]]) -> set[str]:
    """The members that build a changed Rust source from another member's directory (borrowed_sources)."""
    return {name for path in paths if path.endswith(".rs")
            for directory, names in borrowed.items() if _under(path, directory) for name in names}


def _under(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory.rstrip("/") + "/")


def workspace_of(repo: Path) -> tuple[dict[str, str], dict[str, set[str]], set[str], dict[str, set[str]],
                                     dict[str, set[str]], dict[str, set[str]]]:
    """The members' directories (repository-relative) with their package names, each
    member's dependents (the members naming it as a path dependency of any kind),
    the members with a library target, the members using each dependency key
    (its `rename` or name, as `[workspace.dependencies]` keys it), each member's
    path dependencies' directories (repository-relative, members or not), and the
    directories members build target sources from outside their own (borrowed_sources)."""
    meta = json.loads(subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--no-deps"],
        cwd=repo / ROOT, check=True, stdout=subprocess.PIPE, text=True,
    ).stdout)
    top = repo.resolve()
    ids = set(meta["workspace_members"])
    packages = [package for package in meta["packages"] if package["id"] in ids]
    names = {Path(package["manifest_path"]).resolve().parent.relative_to(top).as_posix(): package["name"]
             for package in packages}
    by_dir = {top / path: name for path, name in names.items()}
    dependents: dict[str, set[str]] = {name: set() for name in names.values()}
    uses: dict[str, set[str]] = defaultdict(set)
    requires: dict[str, set[str]] = {name: set() for name in names.values()}
    for package in packages:
        for dependency in package["dependencies"]:
            uses[dependency.get("rename") or dependency["name"]].add(package["name"])
            if dependency.get("path"):
                where = Path(dependency["path"]).resolve()
                if where.is_relative_to(top):
                    requires[package["name"]].add(where.relative_to(top).as_posix())
            target = by_dir.get(Path(dependency["path"]).resolve()) if dependency.get("path") else None
            if target and target != package["name"]:
                dependents[target].add(package["name"])
    libs = {package["name"] for package in packages
            if any(LIB_KINDS & set(target.get("kind", [])) for target in package.get("targets", []))}
    _WORKSPACE_FEATURE_META[top] = ({package["name"]: package for package in packages}, by_dir)
    return names, dependents, libs, uses, requires, borrowed_sources(packages, top)


_WORKSPACE_FEATURE_META: dict[Path, tuple[dict[str, dict], dict[Path, str]]] = {}


def _target_matches_host(target: str | None) -> bool:
    """Whether a Cargo dependency `target` cfg applies on the current host (conservative on complex expressions)."""
    if not target:
        return True
    norm = "".join(target.split())
    if norm == "cfg(unix)":
        return os.name == "posix"
    if norm == "cfg(windows)":
        return os.name == "nt"
    if norm == 'cfg(target_os="linux")':
        return sys.platform.startswith("linux")
    if norm == 'cfg(target_os="macos")':
        return sys.platform == "darwin"
    if norm == 'cfg(target_os="windows")':
        return os.name == "nt"
    return False


def _compute_ws_features(selected_names: list[str], by_name: dict[str, dict], by_dir: dict[Path, str],
                         *, include_dev_when_example: bool, include_all_dev: bool) -> tuple[dict[str, set[str]], dict[str, set[str]]]:
    """Fixed-point propagation of workspace-member features for SELECTED_NAMES from cargo metadata --no-deps."""
    active: dict[str, set[str]] = {}
    enabled_opt: dict[str, set[str]] = defaultdict(set)
    has_example = {
        name: any("example" in target.get("kind", []) for target in pkg.get("targets", []))
        for name, pkg in by_name.items()
    }
    ws_deps: dict[str, list[dict]] = {}
    ws_dep_by_alias: dict[str, dict[str, dict]] = {}
    for name, pkg in by_name.items():
        deps = []
        aliases = {}
        for dep in pkg.get("dependencies", []):
            dep_path = dep.get("path")
            if not dep_path or not _target_matches_host(dep.get("target")):
                continue
            target = by_dir.get(Path(dep_path).resolve())
            if not target or target not in by_name:
                continue
            alias = dep.get("rename") or dep["name"]
            entry = {
                "target": target,
                "alias": alias,
                "features": list(dep.get("features", [])),
                "default_features": bool(dep.get("uses_default_features", True)),
                "kind": dep.get("kind"),
                "optional": bool(dep.get("optional", False)),
            }
            deps.append(entry)
            # Cargo [features] can only reference normal/build dependencies, never dev-dependencies.
            # Letting a dev-dependency overwrite aliases[alias] leaks dev-only features into Part 0.
            if entry["kind"] != "dev":
                aliases[alias] = entry
        ws_deps[name] = deps
        ws_dep_by_alias[name] = aliases

    def activate_pkg(name: str, with_default: bool) -> bool:
        changed_any = False
        if name not in active:
            active[name] = set()
            changed_any = True
        if with_default and "default" in by_name[name].get("features", {}) and "default" not in active[name]:
            active[name].add("default")
            changed_any = True
        return changed_any

    def activate_feat(name: str, feat: str) -> bool:
        if name not in by_name:
            return False
        changed_any = False
        if name not in active:
            active[name] = set()
            changed_any = True
        if feat in by_name[name].get("features", {}) and feat not in active[name]:
            active[name].add(feat)
            changed_any = True
        return changed_any

    selected_set = set(selected_names)
    for name in selected_names:
        if name in by_name:
            activate_pkg(name, True)

    progress = True
    while progress:
        progress = False
        for name in list(active.keys()):
            feats_map = by_name[name].get("features", {})
            dev_on = (name in selected_set) and (include_all_dev or (include_dev_when_example and has_example[name]))
            for dep in ws_deps[name]:
                if dep["optional"]:
                    continue
                if dep["kind"] == "dev" and not dev_on:
                    continue
                if activate_pkg(dep["target"], dep["default_features"]):
                    progress = True
                for feat in dep["features"]:
                    if activate_feat(dep["target"], feat):
                        progress = True
            for feat in list(active[name]):
                for rhs in feats_map.get(feat, []):
                    if rhs.startswith("dep:"):
                        alias = rhs[4:]
                        dep = ws_dep_by_alias[name].get(alias)
                        if dep:
                            if dep["optional"] and alias not in enabled_opt[name]:
                                enabled_opt[name].add(alias)
                                progress = True
                            if activate_pkg(dep["target"], dep["default_features"]):
                                progress = True
                            for df in dep["features"]:
                                if activate_feat(dep["target"], df):
                                    progress = True
                    elif "?/" in rhs:
                        alias, _, sub = rhs.partition("?/")
                        dep = ws_dep_by_alias[name].get(alias)
                        if dep and dep["target"] in active:
                            if activate_feat(dep["target"], sub):
                                progress = True
                    elif "/" in rhs:
                        alias, _, sub = rhs.partition("/")
                        dep = ws_dep_by_alias[name].get(alias)
                        if dep:
                            if dep["optional"] and alias not in enabled_opt[name]:
                                enabled_opt[name].add(alias)
                                progress = True
                            if activate_pkg(dep["target"], dep["default_features"]):
                                progress = True
                            for df in dep["features"]:
                                if activate_feat(dep["target"], df):
                                    progress = True
                            if activate_feat(dep["target"], sub):
                                progress = True
                    else:
                        if rhs in feats_map:
                            if activate_feat(name, rhs):
                                progress = True
                        elif rhs in ws_dep_by_alias[name]:
                            dep = ws_dep_by_alias[name][rhs]
                            if dep["optional"] and rhs not in enabled_opt[name]:
                                enabled_opt[name].add(rhs)
                                progress = True
                            if activate_pkg(dep["target"], dep["default_features"]):
                                progress = True
                            for df in dep["features"]:
                                if activate_feat(dep["target"], df):
                                    progress = True
    return active, enabled_opt


def _extra_features_for(target_pkgs: list[str], src_feats: dict[str, set[str]], src_opt: dict[str, set[str]],
                        dst_feats: dict[str, set[str]], by_name: dict[str, dict], by_dir: dict[Path, str]) -> list[str]:
    """Workspace-member `--features` flags in SRC_FEATS - DST_FEATS reachable from TARGET_PKGS or their direct
    workspace deps on the current host."""
    extra: set[str] = set()
    for pkg_name in target_pkgs:
        pkg = by_name.get(pkg_name)
        if not pkg:
            continue
        p_feats = pkg.get("features", {})
        for feat in sorted(src_feats.get(pkg_name, set()) - dst_feats.get(pkg_name, set())):
            if feat in p_feats:
                extra.add(f"{pkg_name}/{feat}")
        for dep in pkg.get("dependencies", []):
            dep_path = dep.get("path")
            if not dep_path or not _target_matches_host(dep.get("target")):
                continue
            target = by_dir.get(Path(dep_path).resolve())
            if not target or target not in src_feats:
                continue
            alias = dep.get("rename") or dep["name"]
            if dep.get("optional") and alias not in src_opt[pkg_name]:
                continue
            t_feats = by_name[target].get("features", {})
            for feat in sorted(src_feats.get(target, set()) - dst_feats.get(target, set())):
                if feat in t_feats:
                    extra.add(f"{alias}/{feat}")
    return sorted(extra)


def part0_extra_features(own_names: list[str], all_names: list[str], repo: Path | None) -> list[str]:
    """Workspace-member `--features` flags that Part 1 (OWN_NAMES, --tests --benches) enables via dev-dependencies
    of crates without example targets (e.g. cmux-tui, cmux-tui-lib) that Part 0 (ALL_NAMES, --lib --bins --examples)
    would otherwise drop, preventing Part 0 from missing the --all-targets warm seed and preventing Part 1 from
    re-checking production libs under a second feature hash."""
    if repo is None or os.environ.get("CMUX_CLIPPY_UNIFY_SPLIT_FEATURES", "1") == "0":
        return []
    cached = _WORKSPACE_FEATURE_META.get(repo.resolve())
    if cached is None:
        return []
    by_name, by_dir = cached
    f0, _ = _compute_ws_features(all_names, by_name, by_dir, include_dev_when_example=True, include_all_dev=False)
    f1, opt1 = _compute_ws_features(own_names, by_name, by_dir, include_dev_when_example=False, include_all_dev=True)
    return _extra_features_for(all_names, f1, opt1, f0, by_name, by_dir)


def part1_extra_features(own_names: list[str], all_names: list[str], repo: Path | None) -> list[str]:
    """Workspace-member `--features` flags that Part 0 (all selected packages, --lib --bins --examples) enabled on
    OWN_NAMES or their direct workspace deps that Part 1 (OWN_NAMES only, --tests --benches) would otherwise drop,
    preventing Cargo from recompiling shared workspace crates (e.g. acpmux + 30 deps) under a second feature hash."""
    if repo is None or os.environ.get("CMUX_CLIPPY_UNIFY_SPLIT_FEATURES", "1") == "0":
        return []
    cached = _WORKSPACE_FEATURE_META.get(repo.resolve())
    if cached is None:
        return []
    by_name, by_dir = cached
    f0, opt0 = _compute_ws_features(all_names, by_name, by_dir, include_dev_when_example=True, include_all_dev=False)
    f1, _ = _compute_ws_features(own_names, by_name, by_dir, include_dev_when_example=False, include_all_dev=True)
    return _extra_features_for(own_names, f0, opt0, f1, by_name, by_dir)


def baseline_change(before: str, after: str, members: set[str]) -> set[str] | None:
    """The workspace members whose rust-panic-baseline.json rows changed between BEFORE and AFTER, or None when the
    baseline file cannot be narrowed safely (invalid JSON, schema change, lints/deny_lints changed, or non-member
    diff) so the caller fails closed to --workspace."""
    try:
        old = json.loads(before)
        new = json.loads(after)
    except ValueError:
        return None
    if not isinstance(old, dict) or not isinstance(new, dict):
        return None
    old_crates = old.get("crates")
    new_crates = new.get("crates")
    if not isinstance(old_crates, dict) or not isinstance(new_crates, dict):
        return None
    ignore_top = {"crates", "_doc"}
    if {k: v for k, v in old.items() if k not in ignore_top} != {k: v for k, v in new.items() if k not in ignore_top}:
        return None
    diff_keys = {k for k in old_crates.keys() | new_crates.keys() if old_crates.get(k) != new_crates.get(k)}
    if not diff_keys:
        return set()
    hit = {k for k in diff_keys if k in members}
    if not hit:
        return None
    return hit


def at(repo: Path, rev: str, path: str) -> str:
    """PATH's text at REV ("" when it is not there)."""
    try:
        return fmt_changed.git(repo, "show", f"{rev}:{path}")
    except subprocess.CalledProcessError:
        return ""


def load_toml(text: str) -> dict | None:
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return None


def package_tables(doc: dict) -> dict:
    return {key: value for key, value in doc.items() if key in PACKAGE_TABLES}


def manifest_change(before: str, after: str, workspace: dict[str, str], uses: dict[str, set[str]]) -> set[str] | None:
    """The members a change to the workspace manifest reaches, or None when it can reach every member.
    Most of its changes add a member or a `[workspace.dependencies]` entry (38 of the 3,302 feat-cmux-next
    commits on 11-25..27 touched it): those reach the new members and the members using a changed entry;
    default-members and the release and custom profiles reach none. A change to any other workspace table
    (lints, the dev and test profiles, patches, workspace.package, exclude) reaches every member. The root package's own tables are left out here: a change there is the root package's own."""
    old, new = load_toml(before), load_toml(after)
    if old is None or new is None:
        return None

    def rest(doc: dict) -> dict:
        doc = {key: value for key, value in doc.items() if key not in PACKAGE_TABLES}
        # default-members only picks the packages a bare `cargo` command builds (this check always names them).
        doc["workspace"] = {key: value for key, value in (doc.get("workspace") or {}).items()
                            if key not in ("members", "default-members", "dependencies")}
        # Clippy builds with the dev profile (its log ends "Finished `dev` profile"): a release or custom
        # profile changes no unit it checks (2c789b93f17f..5af1e1c79eb2 changed only [profile.release]).
        doc["profile"] = {name: value for name, value in (doc.get("profile") or {}).items() if name in CHECK_PROFILES}
        return doc

    if rest(old) != rest(new):
        return None
    reached: set[str] = set()
    old_ws, new_ws = old.get("workspace") or {}, new.get("workspace") or {}
    added = set(new_ws.get("members") or []) - set(old_ws.get("members") or [])
    for path, name in workspace.items():
        relative = path[len(ROOT) + 1:] if path.startswith(f"{ROOT}/") else ""
        if relative and any(fnmatch.fnmatchcase(relative, pattern.rstrip("/")) for pattern in added):
            reached.add(name)
    old_deps, new_deps = old_ws.get("dependencies") or {}, new_ws.get("dependencies") or {}
    for key in old_deps.keys() | new_deps.keys():
        if old_deps.get(key) != new_deps.get(key):
            reached |= uses.get(key, set())
    return reached


def lock_graph(doc: dict) -> tuple[dict[tuple, tuple], dict[tuple, set[tuple]]]:
    """Each Cargo.lock entry, (name, version, source), with what decides its build (checksum and
    dependencies), and each entry's users."""
    entries = doc.get("package") or []
    keys = [(entry["name"], entry.get("version", ""), entry.get("source", "")) for entry in entries]
    by_name: dict[str, list[tuple]] = defaultdict(list)
    for key in keys:
        by_name[key[0]].append(key)
    state: dict[tuple, tuple] = {}
    users: dict[tuple, set[tuple]] = defaultdict(set)
    for key, entry in zip(keys, entries):
        dependencies = entry.get("dependencies") or []
        state[key] = (entry.get("checksum", ""), tuple(sorted(dependencies)))
        for dependency in dependencies:
            name, _, rest = dependency.partition(" ")
            version = rest.split(" ")[0]
            for target in by_name.get(name, ()):
                if not version or target[1] == version:
                    users[target].add(key)
    return state, users


def lock_change(before: str, after: str, members: set[str]) -> set[str] | None:
    """The members a Cargo.lock change reaches: each whose own entry changed (a dependency added or dropped)
    or that uses, directly or through other crates, an entry added, removed or changed (a version bump, a
    new checksum). None when either lock cannot be read or its format changed. 74 of the 3,302
    feat-cmux-next commits on 11-25..27 touched the lock, so nearly every post-merge window did."""
    old, new = load_toml(before), load_toml(after)
    if old is None or new is None:
        return None
    if {k: v for k, v in old.items() if k != "package"} != {k: v for k, v in new.items() if k != "package"}:
        return None
    old_state, old_users = lock_graph(old)
    new_state, new_users = lock_graph(new)
    changed = {key for key in old_state.keys() | new_state.keys() if old_state.get(key) != new_state.get(key)}
    seen, queue = set(changed), deque(changed)
    while queue:
        key = queue.popleft()
        for user in old_users.get(key, set()) | new_users.get(key, set()):
            if user not in seen:
                seen.add(user)
                queue.append(user)
    return {name for name, _, source in seen if not source and name in members}


def narrowed(repo: Path, base: str, paths: list[str], workspace: dict[str, str],
             uses: dict[str, set[str]]) -> set[str] | None:
    """The members the change's edits to the workspace manifest and Cargo.lock reach (none when it has
    neither), or None when one of them can reach every member."""
    reached: set[str] = set()
    if MANIFEST in paths:
        found = manifest_change(at(repo, base, MANIFEST), at(repo, "HEAD", MANIFEST), workspace, uses)
        if found is None:
            return None
        reached |= found
    if LOCKFILE in paths:
        found = lock_change(at(repo, base, LOCKFILE), at(repo, "HEAD", LOCKFILE), set(workspace.values()))
        if found is None:
            return None
        reached |= found
    return reached


def root_package_changed(repo: Path, base: str) -> bool:
    """Whether the root package's own tables in the workspace manifest differ from the base's."""
    old, new = load_toml(at(repo, base, MANIFEST)), load_toml(at(repo, "HEAD", MANIFEST))
    return old is None or new is None or package_tables(old) != package_tables(new)


def with_dependents(changed: set[str], dependents: dict[str, set[str]]) -> set[str]:
    """`changed` and every member that depends on one of them, directly or through others."""
    seen, queue = set(changed), deque(changed)
    while queue:
        for user in dependents.get(queue.popleft(), ()):
            if user not in seen:
                seen.add(user)
                queue.append(user)
    return seen


SEED_MARKER = ".cmux-clippy-workspace-seed"
# cargo-hakari's workspace-hack member (cmux-tui/.config/hakari.toml): the workspace's unified dependency features.
HACK = "cmux-workspace-hack"
# crates/acpmux/build.rs `test_shards`: the four in-crate #[cfg(test)] shards of acpmux.
ACPMUX_TEST_SHARDS = ("hub", "server", "cli", "rest")
# Written beside the target's seed marker when the clippy step consumes it: the panic ratchet's run after it, in the
# same job, lints the same resolve (ratchet_scope: `workspace`, or `hack` for the selection plus HACK), and consumes
# this in turn.
SEED_SCOPE = ".cmux-clippy-workspace-scope"


def seeded_scope(packages: list[str], skipped: list[str], hack: bool = False) -> list[str]:
    """The cargo package arguments for a clippy run over a target the base's whole-workspace build seeded.

    SEED_MARKER in CARGO_TARGET_DIR (scripts/ci/clippy-base-seed.sh restore writes it) says the target holds
    cmux-tui-clippy-seed.yml's `--workspace` build; this run consumes it, so a reused slot later lints `-p` as
    before (members other changes touched since its seed would all recheck under `--workspace`). Cargo (1.95, no
    stable `resolver.feature-unification = "workspace"`) resolves features for the packages a command names, so a
    `-p` subset (and `--workspace --exclude`) builds some shared dependencies with other features than the seed did
    (bitflags 2, once_cell, num-traits, schemars 1 for the acpmux set) and rebuilds them and everything above them:
    44 crates from serde_core up, 13 of the 25 minutes at one job, on #48371 (jobs 141514423210, 141529081388,
    141538072537, each to the step limit). `--workspace` is the seed's own resolve: a member the change does not
    reach stays Fresh, so cargo rechecks only the changed members and their dependents, the same set `-p` names.
    A base red the run skips stays out (`--exclude`): cargo caches no failed unit, so it would recompile and fail.

    With the workspace-hack member (HACK, cargo-hakari's), the selection names it too: it depends on every shared
    dependency with the workspace's unified features, so `-p` over the selection plus HACK resolves what the seed's
    `--workspace` did, and cargo checks only the selection. `--workspace` checked every member in the same graph
    (dependents' test targets too): after #68986 the step's median went 850 s to 1,227 s, 77 of 217 jobs failed, and
    seeded runs took 12 to 35 min of cargo, with killed compilers in 4 of 12 sampled (jobs 141614199298,
    141623898236, 141630802534), against about 12 min for `-p` (job 141501601792).

    Consuming the marker leaves SEED_SCOPE for the panic ratchet's run after it (ratchet_scope); a run without the
    marker clears it."""
    target = os.environ.get("CARGO_TARGET_DIR", "")
    marker = Path(target) / SEED_MARKER if target else None
    if marker is None or not marker.is_file():
        if target:
            (Path(target) / SEED_SCOPE).unlink(missing_ok=True)
        return packages
    (Path(target) / SEED_SCOPE).write_text("hack\n" if hack else "workspace\n")
    # CMUX_CLIPPY_SEED_MARKER_KEEP=1: the caller runs this command again (cmux-next-fast-gates.yml reruns it at -j1
    # after a SIGKILL) and removes the marker itself. Consumed here, the rerun saw no marker and linted `-p`: other
    # dependency features than the seed, 135 units at one job, the step's 25-min cap (job 141608623019, #68584).
    if os.environ.get("CMUX_CLIPPY_SEED_MARKER_KEEP") != "1":
        marker.unlink(missing_ok=True)
    if hack:
        print("cmux-tui-clippy-changed: the target holds the base's whole-workspace seed: the selection plus "
              f"{HACK} keeps its dependency features", flush=True)
        return packages if HACK in packages else [*packages, "-p", HACK]
    print("cmux-tui-clippy-changed: the target holds the base's whole-workspace seed: --workspace keeps its "
          "dependency features (the members this change does not reach stay Fresh)", flush=True)
    return ["--workspace", *[arg for name in skipped for arg in ("--exclude", name)]]


# The targets a dependent the change does not touch is checked with (split_targets): its production code, and its
# examples so cargo turns dev-dependency features on as `--all-targets` does (ratchet_targets' reason).
DEPENDENT_TARGETS = ["--lib", "--bins", "--examples"]
# The test and bench targets of changed members, run after the unified production pass in split_targets.
OWN_TEST_TARGETS = ["--tests", "--benches"]
RATCHET_HANDOFF_VERSION = 1
RATCHET_HANDOFF_JSONL = ".cmux-clippy-ratchet-handoff.jsonl"
RATCHET_HANDOFF_STDERR = ".cmux-clippy-ratchet-handoff.stderr"
RATCHET_HANDOFF_META = ".cmux-clippy-ratchet-handoff.meta.json"


def ratchet_handoff_dir() -> Path | None:
    """The target directory holding a one-shot production JSONL handoff from the clippy step to --panic-ratchet,
    or None when CARGO_TARGET_DIR is unset or fusion is disabled via CMUX_CLIPPY_FUSE_RATCHET=0."""
    if os.environ.get("CMUX_CLIPPY_FUSE_RATCHET", "1") == "0":
        return None
    target = os.environ.get("CARGO_TARGET_DIR", "")
    return Path(target) if target else None


def clear_ratchet_handoff(target_dir: Path | None) -> None:
    """Remove any previous one-shot ratchet handoff files in TARGET_DIR."""
    if target_dir is None:
        return
    for name in (RATCHET_HANDOFF_META, RATCHET_HANDOFF_JSONL, RATCHET_HANDOFF_STDERR):
        try:
            (target_dir / name).unlink(missing_ok=True)
        except OSError:
            pass


def rust_tree_clean(repo: Path) -> bool:
    """Whether cmux-tui/ has no uncommitted tracked or untracked changes (fail closed on git errors)."""
    try:
        done = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=normal", "--", ROOT],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0 and done.stdout == ""


def prod_handoff_spec(command: list[str], flags: list[str]) -> tuple[list[str], list[str]] | None:
    """(packages, targets) when COMMAND is a production-only clippy JSON command whose flags match the panic ratchet,
    else None. Only a command with no test/bench targets can hand off JSON to --panic-ratchet."""
    if not flags or "--message-format=json" not in command or "--" not in command:
        return None
    if any(flag in command for flag in ("--all-targets", "--tests", "--benches")):
        return None
    sep = command.index("--")
    if command[sep + 1:] != [*flags, *CAP_LINTS]:
        return None
    if "--lib" in command and "--bins" in command and "--examples" in command:
        targets = ["--lib", "--bins", "--examples"]
        first_target = command.index("--lib")
    elif "--bins" in command and "--examples" in command and "--lib" not in command:
        targets = ["--bins", "--examples"]
        first_target = command.index("--bins")
    else:
        return None
    if "--workspace" in command:
        first_pkg = command.index("--workspace")
    elif "-p" in command:
        first_pkg = command.index("-p")
    else:
        return None
    if first_target <= first_pkg or command[first_target:first_target + len(targets)] != targets:
        return None
    pkg_slice = command[first_pkg:first_target]
    packages: list[str] = []
    idx = 0
    while idx < len(pkg_slice):
        if pkg_slice[idx] == "--features" and idx + 1 < len(pkg_slice):
            idx += 2
            continue
        if pkg_slice[idx].startswith("--features="):
            idx += 1
            continue
        packages.append(pkg_slice[idx])
        idx += 1
    if not packages:
        return None
    return packages, targets


def jsonl_build_finished_ok(path: Path) -> bool:
    """Whether PATH ends with a Cargo `build-finished` record reporting `success: true`."""
    finished = None
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("{") and "build-finished" in line[:48]:
                    try:
                        item = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(item, dict) and item.get("reason") == "build-finished":
                        finished = bool(item.get("success"))
    except OSError:
        return False
    return finished is True


def try_reuse_ratchet_handoff(repo: Path, target_dir: Path | None, packages: list[str], targets: list[str],
                              flags: list[str], out: Path, cargo_log: Path) -> bool:
    """Consume a one-shot production JSONL handoff from Pass 1 into OUT and CARGO_LOG when every invariant matches
    EXACTLY (fail closed: any mismatch, dirty tree, HEAD change, or incomplete JSON returns False)."""
    if target_dir is None:
        return False
    meta_path = target_dir / RATCHET_HANDOFF_META
    jsonl_path = target_dir / RATCHET_HANDOFF_JSONL
    stderr_path = target_dir / RATCHET_HANDOFF_STDERR
    if os.environ.get("ACPMUX_TEST_SHARD"):
        clear_ratchet_handoff(target_dir)
        return False
    if not meta_path.is_file():
        return False
    try:
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        if not isinstance(meta, dict) or meta.get("version") != RATCHET_HANDOFF_VERSION:
            return False
        head = fmt_changed.git(repo, "rev-parse", "HEAD").strip()
        if (meta.get("head") != head
                or meta.get("packages") != packages
                or meta.get("targets") != targets
                or meta.get("flags") != flags
                or meta.get("cap_lints") != CAP_LINTS
                or not rust_tree_clean(repo)
                or not jsonl_path.is_file()
                or not stderr_path.is_file()
                or not jsonl_build_finished_ok(jsonl_path)):
            return False
        shutil.copyfile(jsonl_path, out)
        shutil.copyfile(stderr_path, cargo_log)
        return True
    except (OSError, ValueError, subprocess.CalledProcessError):
        return False
    finally:
        clear_ratchet_handoff(target_dir)


def split_targets(command: list[str], changed: set[str], *, repo: Path | None = None,
                  fuse_ratchet: bool = False) -> list[list[str]]:
    """COMMAND as the cargo commands to run: one, or for a `-p` run over the seeded target with the workspace-hack
    (when untouched dependents exist, or when fuse_ratchet is enabled for non-hack leaf crates), two:
      1. ALL selected members (and the hack) with DEPENDENT_TARGETS (`--lib --bins --examples`), unifying
         changed + dependents' features once and producing the exact production JSON the panic ratchet needs.
      2. The members in CHANGED (and the hack) with OWN_TEST_TARGETS (`--tests --benches`) plus any workspace
         `--features` that Part 0 enabled via untouched dependents (preventing Cargo from recompiling changed
         crates and their deps under a second feature hash), skipped if none of the remaining members are in CHANGED.
    A `--workspace` run, a run without the hack (two `-p` resolves would build shared dependencies twice), or a
    hack-only run stays one command."""
    if "--workspace" in command or "--all-targets" not in command or "-p" not in command:
        return [command]
    first = command.index("-p")
    names, i = [], first
    while i + 1 < len(command) and command[i] == "-p":
        names.append(command[i + 1])
        i += 2
    head, tail = command[:first], command[i:]
    if HACK not in names:
        return [command]
    users = [name for name in names if name not in changed and name != HACK]
    own = [name for name in names if name in changed]
    own_non_hack = [name for name in own if name != HACK]
    if not users and not (fuse_ratchet and own_non_hack):
        return [command]
    own_pkgs = [*own, *([] if HACK in own else [HACK])] if own else []
    extra0 = part0_extra_features(own_pkgs, names, repo) if own_pkgs else []
    feat0_args = ["--features", ",".join(extra0)] if extra0 else []
    prod = [*head, *[arg for name in names for arg in ("-p", name)], *feat0_args,
            *[arg for part in tail for arg in (DEPENDENT_TARGETS if part == "--all-targets" else [part])]]
    if not own:
        return [prod]
    own_args = [arg for name in own_pkgs for arg in ("-p", name)]
    extra = part1_extra_features(own_pkgs, names, repo) if users else []
    feat_args = ["--features", ",".join(extra)] if extra else []
    own_tests = [*head, *own_args, *feat_args,
                 *[arg for part in tail for arg in (OWN_TEST_TARGETS if part == "--all-targets" else [part])]]
    return [prod, own_tests]


def run_split(command: list[str], changed: set[str], cwd: Path, repo: Path, text: list[str] | None = None,
              hidden: frozenset[str] = frozenset(), soft: bool = True,
              handoff_dir: Path | None = None, handoff_flags: list[str] = (),
              fuse_ratchet: bool = False) -> ClippyRun:
    """run_clippy over split_targets(COMMAND): one result, the first failing exit code and every command's
    diagnostics. After a command with compile errors (or a killed compiler) the next is not run: cargo caches no
    failed unit and test targets would rebuild the failing production code only to fail again. When Part 0 is a
    production-only pass and HANDOFF_DIR is set, stream its raw JSONL/stderr into a one-shot handoff so a following
    --panic-ratchet reuses it with 0 cargo invocations."""
    parts = split_targets(command, changed, repo=repo, fuse_ratchet=fuse_ratchet)
    runs: list[ClippyRun] = []
    for index, part in enumerate(parts):
        if len(parts) > 1:
            print(" ".join(part), flush=True)
        part_text: list[str] = []
        spec = (prod_handoff_spec(part, list(handoff_flags))
                if index == 0 and handoff_dir is not None and not os.environ.get("ACPMUX_TEST_SHARD")
                else None)
        if spec is not None:
            pid = os.getpid()
            tmp_jsonl = handoff_dir / f"{RATCHET_HANDOFF_JSONL}.tmp.{pid}"
            tmp_stderr = handoff_dir / f"{RATCHET_HANDOFF_STDERR}.tmp.{pid}"
            tmp_meta = handoff_dir / f"{RATCHET_HANDOFF_META}.tmp.{pid}"
            finished: list[bool] = []
            try:
                handoff_dir.mkdir(parents=True, exist_ok=True)
                with tmp_jsonl.open("w", encoding="utf-8") as jh, tmp_stderr.open("w", encoding="utf-8") as sh:
                    run = run_clippy(warnings_soft(part, repo) if soft else part, cwd, repo, part_text, hidden,
                                     jsonl_out=jh, stderr_out=sh, finished_out=finished)
                if (run.rc == 0 and not run.lock and not run.compile_errors
                        and finished and finished[-1] is True and rust_tree_clean(repo)):
                    meta = {
                        "version": RATCHET_HANDOFF_VERSION,
                        "head": fmt_changed.git(repo, "rev-parse", "HEAD").strip(),
                        "packages": spec[0],
                        "targets": spec[1],
                        "flags": list(handoff_flags),
                        "cap_lints": list(CAP_LINTS),
                    }
                    tmp_meta.write_text(json.dumps(meta, sort_keys=True) + "\n", encoding="utf-8")
                    os.replace(tmp_jsonl, handoff_dir / RATCHET_HANDOFF_JSONL)
                    os.replace(tmp_stderr, handoff_dir / RATCHET_HANDOFF_STDERR)
                    os.replace(tmp_meta, handoff_dir / RATCHET_HANDOFF_META)
            except (OSError, subprocess.CalledProcessError):
                pass
            finally:
                for tmp_file in (tmp_jsonl, tmp_stderr, tmp_meta):
                    try:
                        tmp_file.unlink(missing_ok=True)
                    except OSError:
                        pass
        else:
            run = run_clippy(warnings_soft(part, repo) if soft else part, cwd, repo, part_text, hidden)
        if text is not None:
            text.extend(part_text)
        runs.append(run)
        if (run.compile_errors or (run.rc and killed_units(part_text))) and index + 1 < len(parts):
            print("cmux-tui-clippy-changed: production targets fail to compile; test/bench check is not run",
                  flush=True)
            break
    files = [path for run in runs for path in run.red_files]
    lints, seen = [], set()
    for lint in (lint for run in runs for lint in run.lints):
        key = (lint["code"], lint["file"], lint["line"], lint["column"], lint["message"])
        if key not in seen:
            seen.add(key)
            lints.append(lint)
    return ClippyRun(next((run.rc for run in runs if run.rc), 0), list(dict.fromkeys(files)),
                     next((run.lock for run in runs if run.lock), None), lints,
                     sum(run.compile_errors for run in runs), sum(run.lint_errors for run in runs))


def acpmux_shard_features(command: list[str], text: list[str]) -> list[str] | None:
    """Extra `--features acpmux/...` flags from `acpmux`'s compiler-artifact JSON in TEXT, or None when
    COMMAND included other members (or `--workspace`) and no `acpmux` artifact was recorded to recover unified
    features (fail closed: never drop `hub-carrier`/`test-support` enabled by dependents)."""
    found: set[str] | None = None
    for line in text:
        if '"compiler-artifact"' not in line or "acpmux" not in line:
            continue
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if item.get("reason") != "compiler-artifact":
            continue
        if artifact_package(str(item.get("package_id", ""))) == "acpmux":
            if found is None:
                found = set()
            found.update(item.get("features") or [])
    if found is not None:
        extra = sorted(feature for feature in found if feature != "default")
        return ["--features", ",".join(f"acpmux/{feature}" for feature in extra)] if extra else []
    if "--workspace" in command:
        return None
    named = [b for a, b in zip(command, command[1:]) if a == "-p"]
    if named and set(named) <= {"acpmux", HACK}:
        return []
    return None


def acpmux_lib_test_command(command: list[str], use_hack: bool,
                            feature_args: tuple[str, ...] | list[str] = ()) -> list[str] | None:
    """The cargo clippy command for `acpmux (lib test)` alone (`--lib --profile test`), keeping HACK and any
    unified `acpmux` features when the original resolve used them so dependencies stay Fresh and feature-gated
    tests are never skipped."""
    if "--all-targets" not in command:
        return None
    if "--workspace" in command:
        start = command.index("--workspace")
    elif "-p" in command:
        start = command.index("-p")
    else:
        return None
    all_targets = command.index("--all-targets")
    if all_targets <= start:
        return None
    head, tail = command[:start], command[all_targets + 1:]
    pkgs = ["-p", "acpmux", *(["-p", HACK] if use_hack else [])]
    return [*head, *pkgs, *feature_args, "--lib", "--profile", "test", *tail]


def only_acpmux_lib_test_killed(text: list[str]) -> bool:
    """True only when every killed process in TEXT was SIGKILL on `acpmux (lib test)` and no other crate/target
    has a `could not compile` line (fail closed: never erase another unit's kill or failure)."""
    kills = 0
    for index, line in enumerate(text):
        if (match := KILLED.search(line)) and "process didn't exit successfully" in line:
            kills += 1
            if match.group(2) != "SIGKILL":
                return False
            matched_unit = None
            for earlier in reversed(text[max(0, index - 4):index]):
                if unit := KILLED_UNIT.match(earlier.strip()):
                    matched_unit = f"{unit.group(1)} ({unit.group(2)})"
                    break
            if matched_unit != "acpmux (lib test)":
                return False
    if kills == 0:
        return False
    for line in text:
        stripped = line.strip()
        if stripped.startswith("error: could not compile "):
            unit = KILLED_UNIT.match(stripped)
            if not unit or f"{unit.group(1)} ({unit.group(2)})" != "acpmux (lib test)":
                return False
    return True


def run_sharded_acpmux_lib_test(command: list[str], prior: ClippyRun, cwd: Path, repo: Path,
                                hidden: frozenset[str], use_hack: bool,
                                feature_args: list[str]) -> tuple[ClippyRun, list[str]] | None:
    """Retry a SIGKILLed `acpmux (lib test)` one ACPMUX_TEST_SHARD at a time at -j1, merging its diagnostics with
    PRIOR (the other targets that already finished under --keep-going). Returns None when COMMAND has no sharded form.
    Note: `ACPMUX_TEST_SHARD` sets `cfg(acpmux_test_shard)` (which allows unused/dead_code in shared test helpers per
    crates/acpmux/src/lib.rs); production lints remain covered by PRIOR."""
    shard_cmd = acpmux_lib_test_command(command, use_hack, feature_args)
    if shard_cmd is None:
        return None
    print(f"cmux-tui-clippy-changed: acpmux (lib test) was killed at -j1 (memory); retrying its lib tests by "
          f"ACPMUX_TEST_SHARD ({', '.join(ACPMUX_TEST_SHARDS)})", flush=True)
    shard_text: list[str] = []
    runs: list[ClippyRun] = []
    for shard in ACPMUX_TEST_SHARDS:
        print(f"ACPMUX_TEST_SHARD={shard} {' '.join(shard_cmd)}", flush=True)
        env = {**os.environ, "ACPMUX_TEST_SHARD": shard, "CARGO_BUILD_JOBS": "1"}
        part_text: list[str] = []
        run = run_clippy(warnings_soft(shard_cmd, repo), cwd, repo, part_text, hidden, env=env)
        shard_text.extend(part_text)
        runs.append(run)
        if run.rc and killed_units(part_text):
            break
    files = list(dict.fromkeys([*prior.red_files, *(path for run in runs for path in run.red_files)]))
    lints, seen = [], set()
    for lint in [*prior.lints, *(lint for run in runs for lint in run.lints)]:
        key = (lint["code"], lint["file"], lint["line"], lint["column"], lint["message"])
        if key not in seen:
            seen.add(key)
            lints.append(lint)
    merged = ClippyRun(
        next((run.rc for run in runs if run.rc), 0),
        files,
        prior.lock or next((run.lock for run in runs if run.lock), None),
        lints,
        prior.compile_errors + sum(run.compile_errors for run in runs),
        prior.lint_errors + sum(run.lint_errors for run in runs),
    )
    return merged, shard_text


def ratchet_scope(packages: list[str], skipped: list[str]) -> list[str]:
    """The panic ratchet's cargo package arguments: the clippy step's own, so its run finds the clippy step's units
    Fresh. When that step linted the seeded target as `--workspace` (SEED_SCOPE, seeded_scope), a `-p` ratchet run
    resolved other dependency features and rebuilt ~52 dependency units and ~52 members after it, in 20 of the 24
    seeded pool clippy-changed steps that reached the ratchet on 2026-11-30 01:25-05:00Z (3m48s of job 34a58e9c);
    after an unseeded `-p` clippy step the ratchet rebuilt none in all 32. The run's JSON then holds every member's
    messages, and panic_ratchet keeps only those a `-p` run would have built (ratchet_reach)."""
    target = os.environ.get("CARGO_TARGET_DIR", "")
    handoff = Path(target) / SEED_SCOPE if target else None
    if handoff is None or not handoff.is_file():
        return packages
    seeded = handoff.read_text(encoding="utf-8", errors="replace").strip()
    if os.environ.get("CMUX_CLIPPY_SEED_MARKER_KEEP") != "1":
        handoff.unlink(missing_ok=True)
    if seeded == "hack":
        print(f"cmux-tui-clippy-changed: the clippy step linted this target as the selection plus {HACK} (its base "
              "seed): the panic ratchet lints the same resolve", flush=True)
        return packages if HACK in packages else [*packages, "-p", HACK]
    print("cmux-tui-clippy-changed: the clippy step linted this target as --workspace (its base seed): the panic "
          "ratchet lints the same resolve and judges only the selected packages and the members they build",
          flush=True)
    return ["--workspace", *[arg for name in skipped for arg in ("--exclude", name)]]


def ratchet_reach(repo: Path, selected: list[str]) -> set[str]:
    """The workspace members `cargo clippy -p SELECTED --lib --bins --examples` builds, so lints in: the selected
    packages, the members their normal and build dependencies reach, and for a selected package with an example
    the members its dev-dependencies reach (an example builds with them)."""
    meta = json.loads(subprocess.run(["cargo", "metadata", "--format-version", "1", "--no-deps"],
                                     cwd=repo / ROOT, check=True, stdout=subprocess.PIPE, text=True).stdout)
    ids = set(meta["workspace_members"])
    packages = [package for package in meta["packages"] if package["id"] in ids]
    by_dir = {Path(package["manifest_path"]).resolve().parent: package["name"] for package in packages}
    normal: dict[str, set[str]] = defaultdict(set)
    dev: dict[str, set[str]] = defaultdict(set)
    examples = set()
    for package in packages:
        if any("example" in target.get("kind", []) for target in package.get("targets", [])):
            examples.add(package["name"])
        for dependency in package["dependencies"]:
            member = by_dir.get(Path(dependency["path"]).resolve()) if dependency.get("path") else None
            if member and member != package["name"]:
                (dev if dependency.get("kind") == "dev" else normal)[package["name"]].add(member)
    reach = set(selected)
    todo = [*selected, *(member for name in selected if name in examples for member in dev[name])]
    while todo:
        name = todo.pop()
        reach.add(name)
        todo.extend(member for member in normal[name] if member not in reach)
    return reach


def keep_packages(path: Path, only: set[str]) -> None:
    """Drop from the cargo JSON at PATH the artifacts and messages of packages outside ONLY (other lines stay)."""
    kept: list[str] = []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("{") and '"package_id"' in line:
                    match = _PACKAGE_ID_RE.search(line)
                    if match is not None and line.rstrip("\r\n").endswith("}"):
                        package = artifact_package(match.group(1))
                    else:
                        try:
                            package = artifact_package(json.loads(line).get("package_id", ""))
                        except (json.JSONDecodeError, AttributeError):
                            package = None
                    if package is not None and package not in only:
                        continue
                kept.append(line)
    except OSError:
        return
    with path.open("w", encoding="utf-8") as handle:
        handle.writelines(kept)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path)
    parser.add_argument("--base", default="")
    parser.add_argument("--panic-ratchet", type=Path, metavar="JSONL",
                        help="run the panic ratchet on the selected packages, writing clippy's JSON here")
    parser.add_argument("--autofixed-ok", default="", metavar="HEAD_SHA",
                        help="the pull request head: a red the PR autofix repairs passes as autofixed")
    parser.add_argument("--size-out", type=Path, metavar="FILE",
                        help="write how many packages would be linted (the whole workspace counts every member) and exit "
                             "without linting: the workflow sizes the compile step's time bound from it")
    parser.add_argument("--selected-out", type=Path, metavar="FILE",
                        help="with --size-out: also write the member names that would be linted, one a line (the whole "
                             "workspace lists every member): the workflow sizes the first pass's jobs from it")
    parser.add_argument("--compare-base", action="store_true",
                        help="with --panic-ratchet: lint the base too; a count the base reaches is the base's red")
    parser.add_argument("--lints-on-changed-lines", action="store_true",
                        help="fail on a lint whose primary span is on a line the change adds or edits (git diff "
                             "--base..HEAD); lints on lines it does not touch stay warnings (cmux-next fast gates)")
    parser.add_argument("--report-changed-lines-verdict", action="store_true",
                        help="also print a single changed-lines-verdict line (pass/fail) without changing exit status, "
                             "so fast-gates compile-rust can reuse this clippy-changed run (also via "
                             "CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT=1)")
    parser.add_argument("--seed-members", default="", metavar="NAME,...",
                        help="cmux-tui-clippy-seed.yml: lint these members and their dependents as a pull request "
                             "touching them would, to put that selection's dependency units in the seed (never fails)")
    args = parser.parse_args(argv)
    repo = (args.repo or Path(fmt_changed.git(Path.cwd(), "rev-parse", "--show-toplevel").strip())).resolve()
    known = fmt_changed.packages(repo)
    flags = ratchet_flags(repo)
    args_for_lint, hidden = lint_args(flags), flag_lints(flags)
    try:
        workspace, dependents, libs, uses, requires, borrowed = workspace_of(repo)
    except subprocess.CalledProcessError:
        print("::error title=cmux-tui clippy::`cargo metadata --no-deps` failed in cmux-tui (its error is above); "
              "fix the manifest it names")
        return 1
    if args.seed_members:
        return seed_selection(repo, args.seed_members, workspace, dependents, args_for_lint, hidden)
    base = args.base.strip()
    paths = fmt_changed.changed(repo, base)
    compare = base if args.compare_base and paths is not None else ""
    ratchet_inputs_changed = False
    baseline_reached: set[str] | None = set()
    if args.panic_ratchet and base and set(base) != {"0"}:
        try:
            all_changed = [path for path in fmt_changed.git(repo, "diff", "--name-only", "-z", base, "HEAD").split("\0") if path]
            if any(path in ALWAYS_WHOLE_RATCHET for path in all_changed):
                ratchet_inputs_changed = True
            elif BASELINE_PATH in all_changed:
                baseline_reached = baseline_change(at(repo, base, BASELINE_PATH), at(repo, "HEAD", BASELINE_PATH),
                                                   set(workspace.values()))
                if baseline_reached is None:
                    ratchet_inputs_changed = True
        except subprocess.CalledProcessError:
            ratchet_inputs_changed = True
    reached = None if paths is None else narrowed(repo, base, paths, workspace, uses)
    if reached is not None and baseline_reached:
        reached = reached | baseline_reached
    skipped: list[str] = []
    excluded: list[str] = []
    # The members the change touches: they keep every target; the dependents they pull in do not (split_targets).
    touched_members: set[str] = set()
    base_reds: dict[str, dict] = {}
    verdict_sha = ""
    if paths is None or reached is None or ratchet_inputs_changed or any(path in EVERY_MEMBER for path in paths):
        if args.panic_ratchet:
            return panic_ratchet(repo, ["--workspace"], True, "the whole cmux-tui workspace", args.panic_ratchet, compare,
                                 libs)
        command = ["cargo", "clippy", "--locked", "--keep-going", "--workspace", *args_for_lint]
        scope = "the whole cmux-tui workspace"
    else:
        # The workspace manifest is the root package's manifest too: it is the root package's change only when
        # the package's own tables differ (narrowed() read the workspace's).
        own = [path for path in paths if path != MANIFEST or root_package_changed(repo, base)]
        touched = fmt_changed.touched(own, known, fmt_changed.manifest_dirs(repo, base))
        for path in sorted(touched - workspace.keys()):
            print(f"cmux-tui-clippy-changed: {path} is not a cmux-tui workspace member (cmux-tui.yml lints it)")
        changed = {workspace[path] for path in touched if path in workspace}
        if via_sources := sorted(borrowers(own, borrowed) - changed):
            print(f"cmux-tui-clippy-changed: {', '.join(via_sources)} build(s) the changed sources from another "
                  f"member's directory")
            changed |= set(via_sources)
        own_changed = set(changed)
        if via_manifest := sorted(reached - changed):
            print(f"cmux-tui-clippy-changed: the workspace manifest or Cargo.lock change reaches {', '.join(via_manifest)}")
        changed |= reached
        if not args.panic_ratchet and (outside := path_dependency_manifests(paths, workspace, requires)) \
                and lock_reached_by_path(repo, outside):
            return 1
        if not changed:
            print("cmux-tui-clippy-changed: no cmux-tui workspace package changed")
            return 0
        selected = sorted(with_dependents(changed, dependents))
        if users := [name for name in selected if name not in changed]:
            print(f"cmux-tui-clippy-changed: {', '.join(users)} depend on {', '.join(sorted(changed))}")
        # A member this change does not touch that the base already fails to compile (the recorded verdict) is
        # not linted again: it would only fail the step, after the whole run, with a base red (32% of the 60 failed
        # clippy-changed steps sampled on 2026-11-27 ended so, ~12 min each). The members it touches still are.
        base_reds, verdict_sha = trusted_base_reds(repo, base, workspace)
        if skipped := base_red_skips(selected, changed, base_reds, dependents):
            selected = [name for name in selected if name not in skipped]
            print(f"cmux-tui-clippy-changed: {', '.join(skipped)} already fail(s) to compile on the base "
                  f"{base[:12]} (verdict recorded at {verdict_sha[:12]}) and this change does not touch them: "
                  f"not linted", flush=True)
            if not selected:
                report_base_red_skips(skipped, base_reds, dependents, base, verdict_sha, "", True)
                return 0
        packages = [arg for name in selected for arg in ("-p", name)]
        # Under a seeded `--workspace` resolve every base red stays out, not only the selected ones (base_red_outside).
        excluded = sorted({*skipped, *base_red_outside(selected, changed, base_reds, dependents)})
        if args.panic_ratchet:
            if (scope_args := ratchet_scope(packages, excluded)) != packages:
                return panic_ratchet(repo, scope_args, True, ", ".join(selected), args.panic_ratchet, compare, libs,
                                     only=ratchet_reach(repo, selected))
            return panic_ratchet(repo, packages, any(name in libs for name in selected), ", ".join(selected),
                                 args.panic_ratchet, compare, libs)
        command = ["cargo", "clippy", "--locked", "--keep-going", *seeded_scope(packages, excluded, HACK in workspace.values()), *args_for_lint]
        scope = ", ".join(selected)
        touched_members = own_changed
    if args.size_out:
        names = sorted(set(workspace.values())) if scope.startswith("the whole") else list(selected)
        args.size_out.write_text(f"{len(workspace) if scope.startswith('the whole') else len(selected)}\n")
        if args.selected_out:
            args.selected_out.write_text("".join(f"{name}\n" for name in names))
        return 0
    handoff_dir = ratchet_handoff_dir()
    fuse_ratchet = bool(handoff_dir is not None and not args.lints_on_changed_lines and flags)
    print(f"cmux-tui-clippy-changed: linting {scope}", flush=True)
    if len(split_targets(command, touched_members, repo=repo, fuse_ratchet=fuse_ratchet)) == 1:
        print(" ".join(command), flush=True)
    # From cmux-tui/ so rustup uses its rust-toolchain.toml pin and cargo its workspace.
    if raw_target := os.environ.get("CARGO_TARGET_DIR", ""):
        clear_ratchet_handoff(Path(raw_target))
    text: list[str] = []
    lint_started = time.monotonic()
    result = run_split(command, touched_members, repo / ROOT, repo, text, hidden,
                       handoff_dir=handoff_dir, handoff_flags=flags, fuse_ratchet=fuse_ratchet)
    if (result.rc and not result.lock and not result.compile_errors
            and os.environ.get("CARGO_BUILD_JOBS") == "1"
            and not os.environ.get("ACPMUX_TEST_SHARD")
            and only_acpmux_lib_test_killed(text)):
        feature_args = acpmux_shard_features(command, text)
        if feature_args is not None:
            use_hack = (any(a == "-p" and b == HACK for a, b in zip(command, command[1:]))
                        or ("--workspace" in command and HACK in workspace.values() and HACK not in excluded))
            recovered = run_sharded_acpmux_lib_test(command, result, repo / ROOT, repo, hidden, use_hack, feature_args)
            if recovered is not None:
                result, text = recovered
    lint_seconds = time.monotonic() - lint_started
    report_lints(result.lints, scope, args.lints_on_changed_lines)
    if paths is None and (verdict_out := os.environ.get("CMUX_CLIPPY_VERDICT_OUT")):
        # cmux-tui-clippy-seed.yml on feat-cmux-next: the whole workspace's verdict, which pull requests read.
        write_verdict(repo, Path(verdict_out), result, workspace, requires)
    killed = killed_units(text) if result.rc else []
    if killed and not result.compile_errors:
        # A unit the kernel killed (SIGKILL: the runner ran out of memory) is no lint and no code error: the
        # autofix below cannot repair it, and its `clippy --fix` rebuilt every unit for ~23 min until the job's
        # 40-min cap cancelled it with no verdict and no cache save (141020758253, 2026-11-28).
        print(f"::error title=cmux-tui clippy::the compiler was killed ({killed[0]}) on "
              f"{', '.join(killed[1:]) or 'a unit'} for {scope}: the runner ran out of memory, not a code error. "
              f"Rerun the job; the autofix was not tried (it cannot repair a kill)")
        if skipped:
            report_base_red_skips(skipped, base_reds, dependents, base, verdict_sha, scope, False)
        return KILLED_RC
    if result.rc and not killed and not result.lock and args.autofixed_ok and paths is not None and autofix_fits(lint_seconds):
        clear_ratchet_handoff(handoff_dir)
        if autofixed(repo, command, paths, workspace, args.autofixed_ok, touched_members):
            return 0
    report_verdict = (
        (args.report_changed_lines_verdict or os.environ.get("CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT") == "1")
        and not args.lints_on_changed_lines
        and not args.panic_ratchet
        and paths is not None
        and bool(base)
    )
    if result.rc and result.lock:
        print(stale_lock_error("cmux-tui clippy", result.lock))
        if report_verdict:
            print("cmux-tui-clippy-changed: changed-lines-verdict: fail (stale lock)")
        return 1
    if result.rc and not result.compile_errors and result.lint_errors:
        # Cargo stopped only on lints (a level --cap-lints did not reach): a lint is never a stop.
        if args.lints_on_changed_lines and changed_line_lints(repo, base if paths is not None else "", result.lints,
                                                              scope):
            return 1
        if report_verdict:
            report_changed_lines_verdict(repo, base, result.lints)
        print(f"::warning title=cmux-tui clippy::cargo exited {result.rc} on lints only for {scope}; "
              f"lints never fail this check, so it passes (fix them forward)")
        return 0
    rc, red_files = result.rc, result.red_files
    if rc and (oops := load_isolate(repo)):
        # ci-oops fault isolation: on a pull request, an optional member (scripts/ci/oops/optional-units.json)
        # that alone fails is left out, the rest is linted again, and a CI_OOPS line asks for the follow-up.
        clear_ratchet_handoff(handoff_dir)
        def again(argv: list[str]) -> tuple[int, str]:
            nonlocal red_files
            print(" ".join(argv), flush=True)
            out: list[str] = []
            run = run_split(argv, touched_members, repo / ROOT, repo, out, hidden)
            report_lints(run.lints, scope)
            red_files = run.red_files
            lints_only = run.rc and not run.lock and not run.compile_errors and run.lint_errors
            return (0 if lints_only else run.rc), "".join(out)

        rc, _ = oops.isolated_run("cargo-member", command, runner=again, first=(rc, "".join(text)))
    if skipped:
        report_base_red_skips(skipped, base_reds, dependents, base, verdict_sha, scope, not rc)
    own_lints = 0
    if args.lints_on_changed_lines:
        own_lints = changed_line_lints(repo, base if paths is not None else "", result.lints, scope)
    if rc:
        print(f"::error title=cmux-tui clippy::clippy found compile errors in {scope}; "
              f"run `{' && '.join(' '.join(part) for part in split_targets(command, touched_members, repo=repo, fuse_ratchet=fuse_ratchet))}` in "
              f"cmux-tui and fix each error"
              f"{'' if args.lints_on_changed_lines else ' (lints alone never fail this check)'}")
        name_base_reds(repo, base if paths is not None else "", red_files)
        if report_verdict:
            print("cmux-tui-clippy-changed: changed-lines-verdict: fail (compile errors)")
        return 1
    if report_verdict:
        report_changed_lines_verdict(repo, base, result.lints)
    return 1 if own_lints else 0


HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")


def changed_lines(repo: Path, base: str) -> dict[str, set[int]]:
    """The lines BASE..HEAD adds or edits under cmux-tui/, by path relative to cmux-tui/ (renames followed, so a
    moved file counts only the lines the move edits)."""
    diff = fmt_changed.git(repo, "diff", "-U0", "-M", "--no-color", "--no-ext-diff", base, "HEAD", "--", ROOT)
    lines: dict[str, set[int]] = defaultdict(set)
    path = None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            target = line[4:]
            path = target[2:].removeprefix(f"{ROOT}/") if target.startswith("b/") else None
        elif path and (hunk := HUNK.match(line)):
            start, count = int(hunk[1]), int(hunk[2] if hunk[2] is not None else 1)
            lines[path].update(range(start, start + count))
    return lines


# The lints a change makes by deleting the last use of something: the item (or its import) is then unused on a line
# the change never touched (module docstring, "A lint the change orphans").
ORPHAN_LINTS = frozenset({"unused_imports", "dead_code"})
BACKTICKED = re.compile(r"`([^`]+)`")
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def lint_names(message: str) -> set[str]:
    """The item names a rustc unused/dead lint message quotes: `a::b::c` gives c; `{x, y}` gives x and y."""
    names = set()
    for quoted in BACKTICKED.findall(message):
        names.update(name for name in IDENTIFIER.findall(quoted.rsplit("::", 1)[-1] if "{" not in quoted else quoted)
                     if name not in {"self", "super", "crate"})
    return names


def crate_of(path: str) -> str:
    """The crate folder of a cmux-tui path relative to ROOT (`crates/acpmux/src/a.rs` gives `crates/acpmux`).

    The path is normalized first: rustc names cmux-tui-lib's sources `crates/cmux-tui-lib/../cmux-tui/src/...`."""
    parts = posixpath.normpath(path).split("/")
    return "/".join(parts[:2] if parts[0] == "crates" else parts[:1])


def orphan_names(repo: Path, base: str) -> dict[str, set[str]]:
    """Per crate folder (crate_of()), the identifiers BASE..HEAD deletes from its Rust more often than it adds back."""
    diff = fmt_changed.git(repo, "diff", "-U0", "-M", "--no-color", "--no-ext-diff", "--src-prefix=a/",
                           "--dst-prefix=b/", base, "HEAD", "--", f"{ROOT}/*.rs")
    removed: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
    added: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
    # A file's `---`/`+++` lines come before its first hunk: with -U0 a removed line that reads `-- x` is `--- x`.
    old_crate = new_crate = ""
    header = False
    for line in diff.splitlines():
        if line.startswith("diff --git "):
            header, old_crate, new_crate = True, "", ""
            continue
        if header and not line.startswith("@@"):
            if line.startswith("--- a/"):
                old_crate = crate_of(line[6:].removeprefix(f"{ROOT}/"))
            elif line.startswith("+++ b/"):
                new_crate = crate_of(line[6:].removeprefix(f"{ROOT}/"))
            continue
        header = False
        if line.startswith("-") and old_crate:
            for name in IDENTIFIER.findall(line[1:]):
                removed[old_crate][name] += 1
        elif line.startswith("+") and new_crate:
            for name in IDENTIFIER.findall(line[1:]):
                added[new_crate][name] += 1
    return {crate: {name for name, count in names.items() if count > added[crate].get(name, 0)}
            for crate, names in removed.items()}


def orphaned(lint: dict, orphans: dict[str, set[str]]) -> bool:
    names = orphans.get(crate_of(lint["file"]), set())
    return lint["code"] in ORPHAN_LINTS and bool(lint_names(lint["message"]) & names)


def _find_own_lints(repo: Path, base: str, lints: list[dict]) -> tuple[list[dict], list[str]] | None:
    """Return (own_lints, reasons) on lines BASE..HEAD adds/edits or orphans, or None if diff is unavailable."""
    if not base:
        return None
    try:
        touched = changed_lines(repo, base)
    except subprocess.CalledProcessError:
        return None
    try:
        orphans = orphan_names(repo, base) if any(lint["code"] in ORPHAN_LINTS for lint in lints) else {}
    except subprocess.CalledProcessError:
        orphans = {}
    own, why = [], []
    for lint in lints:
        if lint["file"].startswith("/"):
            continue
        if lint["line"] in touched.get(lint["file"], ()):
            own.append(lint)
            why.append("a line this change adds")
        elif orphaned(lint, orphans):
            own.append(lint)
            why.append("this change deletes its last use")
    return own, why


def report_changed_lines_verdict(repo: Path, base: str, lints: list[dict]) -> None:
    """Emit a single machine-readable changed-lines verdict line without annotations or failing the run."""
    found = _find_own_lints(repo, base, lints)
    if found is None:
        return
    own, _ = found
    if own:
        print(f"cmux-tui-clippy-changed: changed-lines-verdict: fail ({len(own)} own lint(s))")
    else:
        print(f"cmux-tui-clippy-changed: changed-lines-verdict: pass (0 own lint(s), {len(lints)} elsewhere)")


def changed_line_lints(repo: Path, base: str, lints: list[dict], scope: str) -> int:
    """Fail-level report of LINTS on lines the change adds or edits; return how many.

    Leo, 2026-11-29: "a lot of these should be deterministic/should honestly block changes from going in, like this
    is lint level stuff you would've seen block scompiles and thereforeshouldnt merge". With lints capped to warnings
    and the clippy job skipped on feat-cmux-next pull requests (Tier B), eight pull requests on 11-28..30 merged lints
    in their own new lines (#65983, #66818, #68807, #68452, #68993, #68105, #68642, #68475) and `lint (linux)` went
    red on the base. A lint on a line the change does not touch is the base's (the base still carries hundreds), so
    it stays a warning and never blocks: only the change's own lines are held to `-D warnings`."""
    if not base:
        print("cmux-tui-clippy-changed: no base, so no changed lines: lints stay warnings")
        return 0
    found = _find_own_lints(repo, base, lints)
    if found is None:
        print(f"::warning title=cmux-tui clippy::could not diff {base[:12]}..HEAD; lints stay warnings")
        return 0
    own, why = found
    for lint, reason in list(zip(own, why))[:MAX_ANNOTATIONS]:
        print(f"::error file={escape_property(f'{ROOT}/' + lint['file'])},line={lint['line']},col={lint['column']},"
              f"title={escape_property('clippy ' + lint['code'] + ' (' + reason + ')')}::"
              f"{escape_data(lint['message'])}")
    if own:
        print(f"::error title=cmux-tui clippy::{len(own)} lint(s) on lines this change adds or edits, or left unused "
              f"by uses it deletes, in {scope}; fix them (`cargo clippy --fix --all-targets -p <crate>` in cmux-tui "
              f"fixes most). Other lints on lines it does not touch are the base's and stay warnings")
    else:
        print(f"cmux-tui-clippy-changed: no lint on a line this change adds or edits ({len(lints)} elsewhere, warnings)")
    return len(own)


def seed_selection(repo: Path, names: str, workspace: dict[str, str], dependents: dict[str, set[str]],
                   args_for_lint: list[str], hidden: frozenset[str]) -> int:
    """Lint with_dependents(NAMES) with the pull request's own arguments, into the seed's target.

    Cargo resolves features for the selected packages only (resolver 2; `resolver.feature-unification =
    "workspace"` is unstable on 1.95), so a `-p` run builds every dependency whose features some unselected member
    widens (bitflags, once_cell, num-traits, parking_lot, mio, proc-macro2, ...) under another hash than the
    seed's `--workspace` run, and everything above them with it. 2026-11-29, after #68569: the fast gates' compile
    job restored the seed and still ran 111-247 Compiling/Checking units, 645-1150 s (141501530081: 47 Compiling,
    84 Checking for -p cmux-tui -p cmux-tui-lib); a selection the seed matched ran 36 s (141502761322). `cargo
    tree` on 86d8891710b3: 44 dependencies of -p cmux-tui -p cmux-tui-lib, and 34 of with_dependents(acpmux) (half
    of the sampled compile jobs), resolve other features than --workspace. Linting the common selections here puts
    their units in the seed too: correctness never rests on it (a unit that does not match is rebuilt).

    With the workspace-hack member (HACK), the selection names it too, as a seeded pull request's step does
    (seeded_scope): the units this puts in the seed are the ones that step reads. Without it the selection built
    every shared dependency under its own `-p` features, units no seeded step resolves: on 2026-12-01 each seed run
    spent the step's whole 12 min on them (runs 46522920330, 46534989188, 46562322618), and the delta that carried
    them grew to 16 GB, a 3.4 GB archive whose save hit its 6-min cap (run 46546384755), so the next seed built
    cold (run 46552994179, 38 min)."""
    known = set(workspace.values())
    wanted = {name.strip() for name in names.split(",") if name.strip()}
    if missing := sorted(wanted - known):
        print(f"cmux-tui-clippy-changed: --seed-members {', '.join(missing)} is not a workspace member; skipped")
    selected = sorted(with_dependents(wanted & known, dependents))
    if not selected:
        return 0
    if HACK in known and HACK not in selected:
        selected.append(HACK)
    command = ["cargo", "clippy", "--locked", "--keep-going", *[arg for name in selected for arg in ("-p", name)],
               *args_for_lint]
    print(f"cmux-tui-clippy-changed: seeding the selection {', '.join(selected)}", flush=True)
    print(" ".join(command), flush=True)
    result = run_clippy(warnings_soft(command, repo), repo / ROOT, repo, None, hidden)
    print(f"cmux-tui-clippy-changed: seed selection exited {result.rc} ({result.compile_errors} compile errors)")
    return 0


KILLED = re.compile(r"\(signal: (\d+), (SIG[A-Z]+)")
KILLED_UNIT = re.compile(r"^error: could not compile `([^`]+)` \(([^)]+)\)")


def killed_units(text: list[str]) -> list[str]:
    """[signal, unit, ...] when the run's compiler was killed by a signal (`process didn't exit successfully:
    ... (signal: 9, SIGKILL: kill)`), else []. The units are cargo's `could not compile` lines just before it."""
    units: list[str] = []
    signal = ""
    for index, line in enumerate(text):
        if (match := KILLED.search(line)) and "process didn't exit successfully" in line:
            signal = signal or match.group(2)
            found = None
            for earlier in reversed(text[max(0, index - 4):index]):
                if unit := KILLED_UNIT.match(earlier.strip()):
                    found = f"{unit.group(1)} ({unit.group(2)})"
                    break
            name = found or "unknown unit"
            if name not in units:
                units.append(name)
    return [signal, *units] if signal else []


# `cargo clippy --fix` runs rustc through cargo itself, so no unit the lint run built is fresh for it: it
# rebuilt every unit of the selection (23m34s in job 141020758253, after a 15.5-min lint run). The steps after
# this one (panic ratchet, frame work contracts, the R2 save) need their time too.
AUTOFIX_COST = 1.5
AUTOFIX_RESERVE_S = 10 * 60


def autofix_fits(lint_seconds: float, now: float | None = None) -> bool:
    """Whether the autofix's rebuild (AUTOFIX_COST times the lint run) still ends AUTOFIX_RESERVE_S before the
    job's cap: CLIPPY_JOB_STARTED (epoch seconds, the workflow's "Start the time budget" step) plus
    CLIPPY_JOB_MINUTES. Without them (a local run) it always fits."""
    try:
        started = int(os.environ["CLIPPY_JOB_STARTED"])
        minutes = int(os.environ["CLIPPY_JOB_MINUTES"])
    except (KeyError, ValueError):
        return True
    left = started + minutes * 60 - (time.time() if now is None else now)
    need = AUTOFIX_COST * lint_seconds + AUTOFIX_RESERVE_S
    if need <= left:
        return True
    print(f"::warning title=cmux-tui clippy::the autofix was not tried: its rebuild needs ~{need / 60:.0f} min "
          f"(the lint run took {lint_seconds / 60:.1f} min) and the job has {max(left, 0) / 60:.0f} min left; "
          f"run `scripts/cmux-next/autofix-clippy.sh` locally or let the PR autofix push it", flush=True)
    return False


def load_isolate(repo: Path):
    """The checkout's scripts/ci/oops/isolate.py (ci-oops fault isolation), or None (an older tree, a replay)."""
    path = repo / "scripts/ci/oops/isolate.py"
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location("ci_oops_isolate", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def warnings_soft(command: list[str], repo: Path) -> list[str]:
    """COMMAND through scripts/ci/warnings_policy.py when CI_WARNINGS=soft (pull requests: warnings never fail
    their compile; Leo, 2026-11-19), else as written. A replayed tree without the policy runs it as written."""
    policy = repo / "scripts/ci/warnings_policy.py"
    if os.environ.get("CI_WARNINGS", "").strip().lower() == "soft" and policy.is_file():
        return [sys.executable, str(policy), "run", "--", *command]
    return command


def is_autofix_head(repo: Path, head: str) -> bool:
    """Whether the pull request head is a PR autofix commit (its Autofix-Run trailer); unreadable counts as one."""
    try:
        if subprocess.run(["git", "-C", str(repo), "cat-file", "-e", f"{head}^{{commit}}"],
                          capture_output=True).returncode:
            fmt_changed.git(repo, "fetch", "--no-tags", "--quiet", "--depth=1", "origin", head)
        return "\nAutofix-Run: " in "\n" + fmt_changed.git(repo, "log", "-1", "--format=%B", head)
    except subprocess.CalledProcessError:
        return True


def autofixed(repo: Path, command: list[str], paths: list[str], workspace: dict[str, str], head: str,
              changed: set[str] = frozenset()) -> bool:
    """Apply the PR autofix's clippy repair to the pull request's own files and lint again (see --autofixed-ok)."""
    if not re.fullmatch(r"[0-9a-f]{40}", head) or is_autofix_head(repo, head):
        return False
    own = {path for path in paths if path.startswith(f"{ROOT}/") and path.endswith(".rs")}
    names, directories = set(), set()
    for path in own:
        for directory in sorted(workspace, key=len, reverse=True):
            if path.startswith(f"{directory}/"):
                names.add(workspace[directory])
                directories.add(directory)
                break
    if not names:
        return False
    packages = [arg for name in sorted(names) for arg in ("-p", name)]
    print("cmux-tui-clippy-changed: red; applying the PR autofix's clippy repair to this change's own files",
          flush=True)
    cwd = repo / ROOT
    try:
        subprocess.run(["cargo", "clippy", "--fix", "--allow-dirty", "--allow-staged", "--locked", "--all-targets",
                        *packages], cwd=cwd, check=True, stdout=subprocess.DEVNULL)
        extra = [path for directory in sorted(directories) for path in fmt_changed.it_test_files(repo, directory)]
        subprocess.run(["cargo", "fmt", *packages, *(["--", *extra] if extra else [])], cwd=cwd, check=True)
    except subprocess.CalledProcessError:
        fmt_changed.git(repo, "checkout", "--quiet", "--", ROOT)
        return False
    edited = [path for path in fmt_changed.git(repo, "diff", "--name-only", "-z", "--", ROOT).split("\0") if path]
    if outside := [path for path in edited if path not in paths]:
        fmt_changed.git(repo, "checkout", "--quiet", "--", *outside)  # the push leaves these (pr-autofix-apply.sh)
    fixed = [path for path in edited if path in paths]
    rc = run_split(command, changed, cwd, repo, soft=False)[0] if fixed else 1
    fmt_changed.git(repo, "checkout", "--quiet", "--", ROOT)
    if rc:
        print("cmux-tui-clippy-changed: the PR autofix's repair leaves lints; they are this change's to fix")
        return False
    print(f"::notice title=cmux-tui clippy (autofixed)::clippy was red only on machine-applicable lints in "
          f"{', '.join(fixed)}; the PR autofix pushes the fix as its own commit, linted strictly there")
    return True


class ClippyRun(NamedTuple):
    rc: int
    red_files: list[str]  # the files compile errors point at (relative to cmux-tui), in order
    lock: str | None  # the lockfile cargo refused to update under --locked
    lints: list[dict]  # each lint diagnostic once: code, level, file, line, column, message
    compile_errors: int  # error diagnostics that are not lints (an E code or none), summaries aside
    lint_errors: int  # error diagnostics that are lints (a level --cap-lints did not reach)


# The JSON lines that name a unit Cargo built or found fresh (its 16-hex hash is in the paths).
UNIT_REASONS = ("compiler-artifact", "build-script-executed")


def run_clippy(command: list[str], cwd: Path, repo: Path, text: list[str] | None = None,
               hidden: frozenset[str] = frozenset(), env: dict[str, str] | None = None,
               jsonl_out=None, stderr_out=None, finished_out: list[bool] | None = None) -> ClippyRun:
    """Run clippy (`--message-format=json`) with each diagnostic's rendered text and cargo's own lines
    passed to stderr as they come, and sort what it said into lints and compile errors. TEXT, when given,
    collects every raw line (ci-oops fault isolation reads cargo's `could not compile` lines from it).
    A warning whose code is in HIDDEN (the ratchet's lints, which the run turns on only to share the ratchet's
    fingerprint) is neither printed nor counted; the ratchet judges those."""
    files: list[str] = []
    files_set: set[str] = set()
    lints: list[dict] = []
    seen: set[tuple] = set()
    lock = None
    compile_errors = lint_errors = 0
    # CMUX_CARGO_UNITS_OUT (the clippy seed writer): append Cargo's artifact lines, fresh units included, so
    # cargo-target-delta.sh pack can tell the units this run used from the ones it only carried (CARGO_DELTA_UNITS).
    units_path = os.environ.get("CMUX_CARGO_UNITS_OUT")
    units = open(units_path, "a", encoding="utf-8") if units_path else None
    process = subprocess.Popen(command, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, errors="replace", env=env)
    assert process.stdout is not None
    for line in process.stdout:
        if text is not None:
            text.append(line)
        item = None
        if line.startswith("{"):
            if (line.startswith(_SKIP_CARGO_JSON_PREFIXES)
                    and '"compiler-message"' not in line
                    and line.rstrip("\r\n").endswith("}")):
                if jsonl_out is not None:
                    jsonl_out.write(line)
                if finished_out is not None and "build-finished" in line[:48]:
                    try:
                        bf = json.loads(line)
                    except ValueError:
                        bf = None
                    if isinstance(bf, dict) and bf.get("reason") == "build-finished":
                        finished_out.append(bool(bf.get("success")))
                continue
            try:
                item = json.loads(line)
            except ValueError:
                item = None
        if units is not None and isinstance(item, dict) and item.get("reason") in UNIT_REASONS:
            units.write(line if line.endswith("\n") else line + "\n")
        if not isinstance(item, dict):
            sys.stderr.write(line)
            if stderr_out is not None:
                stderr_out.write(line)
            if (path := red_file(line)) and path not in files_set:
                files_set.add(path)
                files.append(path)
            lock = lock or stale_lock(line, repo)
            # cargo's own errors (a build script that failed, a linker error): never a lint, so never excused.
            if CARGO_ERROR.match(line) and not ERROR_SUMMARY.match(line[len("error: "):]):
                compile_errors += 1
            continue
        if jsonl_out is not None:
            jsonl_out.write(line)
        if finished_out is not None and item.get("reason") == "build-finished":
            finished_out.append(bool(item.get("success")))
        if item.get("reason") != "compiler-message":
            continue
        message = item.get("message") or {}
        level = message.get("level") or ""
        code = (message.get("code") or {}).get("code") or ""
        if code in hidden and level == "warning":
            continue
        if rendered := message.get("rendered"):
            sys.stderr.write(rendered if rendered.endswith("\n") else rendered + "\n")
        span = next((s for s in message.get("spans") or [] if s.get("is_primary")), None)
        is_lint = bool(code) and not COMPILE_ERROR_CODE.match(code)
        if level.startswith("error"):
            if is_lint:
                lint_errors += 1
            elif span is not None or not ERROR_SUMMARY.match(message.get("message") or ""):
                compile_errors += 1
                if span is not None and (path := span.get("file_name")) and path not in files_set:
                    files_set.add(path)
                    files.append(path)
        if is_lint and span is not None:
            lint = {"code": code, "level": level, "file": span.get("file_name") or "?",
                    "line": span.get("line_start") or 1, "column": span.get("column_start") or 1,
                    "message": message.get("message") or ""}
            key = (lint["code"], lint["file"], lint["line"], lint["column"], lint["message"])
            if key not in seen:
                seen.add(key)
                lints.append(lint)
    sys.stderr.flush()
    if units is not None:
        units.close()
    return ClippyRun(process.wait(), files, lock, lints, compile_errors, lint_errors)


def escape_data(text: str) -> str:
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def escape_property(text: str) -> str:
    return escape_data(text).replace(":", "%3A").replace(",", "%2C")


def report_lints(lints: list[dict], scope: str, own_lines_block: bool = False) -> None:
    """Each lint as a `::warning file=` annotation (the first MAX_ANNOTATIONS) and a step-summary list.
    A lint never fails the check, except one on a line the change adds or edits under --lints-on-changed-lines
    (changed_line_lints() reports those as errors); the rest are reported here and fixed forward."""
    if not lints:
        return
    if own_lines_block:
        never, heading = ("lints on lines this change does not touch never fail this check",
                          "not blocking unless on a line this change adds or edits")
    else:
        never, heading = "lints never fail this check", "not blocking"
    for lint in lints[:MAX_ANNOTATIONS]:
        path = f"{ROOT}/{lint['file']}" if not lint["file"].startswith("/") else lint["file"]
        print(f"::warning file={escape_property(path)},line={lint['line']},col={lint['column']},"
              f"title={escape_property('clippy ' + lint['code'])}::{escape_data(lint['message'])}")
    print(f"cmux-tui-clippy-changed: {len(lints)} lint(s) in {scope}, reported as warnings ({never})")
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    rows = [f"- `{ROOT}/{lint['file']}:{lint['line']}` {lint['code']}: {lint['message']}".replace("\n", " ")
            for lint in lints[:200]]
    more = f"\n- ... and {len(lints) - 200} more (the job log has them all)" if len(lints) > 200 else ""
    with open(summary_path, "a", encoding="utf-8") as handle:
        handle.write(f"### clippy: {len(lints)} lint(s), {heading}\n\n{never[0].upper() + never[1:]}; fix them "
                     f"forward (`cargo clippy --fix` in cmux-tui).\n\n" + "\n".join(rows) + more + "\n")


def red_file(line: str) -> str | None:
    """The file of a diagnostic's `-->` line, or None."""
    rest = line.strip()
    if not rest.startswith("--> "):
        return None
    location = rest[4:].strip()
    # path:line:col; a Windows drive or a colon in the path keeps all but the last two fields.
    parts = location.rsplit(":", 2)
    return parts[0] if len(parts) == 3 and parts[1].isdigit() else None


def name_base_reds(repo: Path, base: str, red_files: list[str]) -> None:
    """Say which red files the change does not touch, and the base commit that last changed each.

    #40242 merged to feat-cmux-next with eight clippy errors in cmux-tui/src/cli/ext*.rs; every
    pull request that touched cmux-tui then failed this step with a message naming its own
    packages, and four of them were read as the pull request's own red. A red file outside the
    diff is the base's: the fix is a base-red pull request, not a change to this one."""
    if not base or set(base) == {"0"} or not red_files:
        return
    try:
        changed = {path for path in fmt_changed.git(repo, "diff", "--name-only", "-z", base, "HEAD").split("\0") if path}
    except subprocess.CalledProcessError:
        return
    outside = [path for path in red_files if f"{ROOT}/{path}" not in changed]
    for path in outside:
        try:
            last = fmt_changed.git(repo, "log", "-1", "--format=%h %s", base, "--", f"{ROOT}/{path}").strip()
        except subprocess.CalledProcessError:
            last = ""
        since = f" (last changed on the base by {last})" if last else ""
        print(f"::error title=cmux-tui clippy (base red)::{ROOT}/{path} is red and this change does not touch it: "
              f"most likely the base {base[:12]} already fails here{since}. Then fix it on the base branch in its own "
              f"pull request and update this one once that lands (a lint this change causes in an untouched file, "
              f"through an API it changed, is this change's to fix)")
    if outside and len(outside) == len(red_files):
        print("cmux-tui-clippy-changed: every clippy error is in a file this change does not touch: likely a base red")
        if verdict := os.environ.get("CMUX_CLIPPY_BASE_RED_FILE"):
            Path(verdict).write_text("base red\n", encoding="utf-8")


VERDICT_VERSION = 1


def tree_oids(repo: Path, rev: str, paths: list[str]) -> dict[str, str]:
    """Each path's blob or tree id at REV (a path REV lacks is left out), from one `git ls-tree`, keyed by the path
    as asked. git answers a path with `..` in it under its normal form: cmux-tui-lib's sources are
    `crates/cmux-tui-lib/../cmux-tui/src/...`, so keyed by git's spelling every red file of it read as absent, its
    verdict kept no `file_oids`, and the unchanged-red-files rule never held for it (2026-11-29: the `rings` E0063
    and `cmux_view_rows` E0433 base reds linted in full on every step)."""
    asked: dict[str, list[str]] = {}
    for path in paths:
        asked.setdefault(posixpath.normpath(path), []).append(path)
    out = fmt_changed.git(repo, "ls-tree", "-z", "--full-tree", rev, "--", *asked)
    oids = {}
    for entry in out.split("\0"):
        if "\t" in entry:
            meta, path = entry.split("\t", 1)
            for name in asked.get(path, [path]):
                oids[name] = meta.split()[2]
    return oids


def package_inputs(package: str, workspace: dict[str, str], requires: dict[str, set[str]]) -> list[str]:
    """What one member's clippy result rests on: its directory, its path dependencies' directories (through any
    member), the workspace manifest and lockfile, and the workspace-wide inputs (EVERY_MEMBER)."""
    by_name = {name: path for path, name in workspace.items()}
    dirs, seen, queue = {by_name[package]}, {package}, deque([package])
    while queue:
        for path in requires.get(queue.popleft(), ()):
            dirs.add(path)
            if (name := workspace.get(path)) and name not in seen:
                seen.add(name)
                queue.append(name)
    return sorted(dirs | {MANIFEST, LOCKFILE} | EVERY_MEMBER)


def owner_of(path: str, workspace: dict[str, str], others: set[str]) -> tuple[str, str] | None:
    """The member owning PATH (relative to cmux-tui, as cargo names it) and PATH relative to the member, or None
    for a file of no member: outside them, or in a path dependency that is not one (OTHERS, such as vendor/)."""
    full = f"{ROOT}/{path}"
    for where in sorted(set(workspace) | others, key=len, reverse=True):
        if full.startswith(where + "/"):
            return (workspace[where], full[len(where) + 1:]) if where in workspace else None
    return None


def write_verdict(repo: Path, out: Path, result: ClippyRun, workspace: dict[str, str],
                  requires: dict[str, set[str]]) -> None:
    """Record the whole-workspace run's verdict for the commit it linted (cmux-tui-clippy-seed.yml saves it), so a
    pull request on this base can leave out a member the base already fails to compile (trusted_base_reds()).
    Each red member keeps the ids of everything its result rests on (package_inputs()): a later base with the same
    ids has the same red. A red file no member owns, a compile error with no file, or a stale lock is no verdict
    (`complete: false`), and nothing is ever left out on it."""
    red: dict[str, dict] = {}
    complete = not result.lock
    others = {path for paths in requires.values() for path in paths} - set(workspace)
    if result.rc and result.compile_errors:
        if not result.red_files:
            complete = False
        for path in result.red_files:
            owner = owner_of(path, workspace, others)
            if owner is None:
                complete = False
                continue
            name, inside = owner
            row = red.setdefault(name, {"files": [], "lib": False})
            row["files"].append(f"{ROOT}/{path}")
            # A library source or build script that fails takes every member using it down with it.
            if inside == "build.rs" or (inside.startswith("src/") and inside != "src/main.rs"
                                        and not inside.startswith("src/bin/")):
                row["lib"] = True
    head = fmt_changed.git(repo, "rev-parse", "HEAD").strip()
    if complete:
        for name, row in red.items():
            inputs = package_inputs(name, workspace, requires)
            oids = tree_oids(repo, head, inputs)
            row["inputs"] = {path: oids.get(path) for path in inputs}
            # The red files' own ids: the red holds on a later base while they are unchanged (trusted_base_reds()).
            files = tree_oids(repo, head, sorted(set(row["files"])))
            row["file_oids"] = {path: files.get(path) for path in sorted(set(row["files"]))}
    doc = {"version": VERDICT_VERSION, "sha": head, "complete": complete, "red": red if complete else {}}
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"cmux-tui-clippy-changed: verdict for {head[:12]} written to {out}: "
          + (f"red in {', '.join(sorted(red))}" if red else "green" if complete else "no verdict (unattributed red)"))


def _is_ancestor_deepening(repo: Path, sha: str, base: str) -> bool:
    """Whether SHA is an ancestor of BASE; on a shallow checkout (e.g. Blacksmith overflow),
    deepen commit history only (--filter=tree:0, zero blobs/trees) before giving up."""
    if not sha:
        return False
    check = ["git", "-C", str(repo), "merge-base", "--is-ancestor", sha, base]
    if subprocess.run(check, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        return True
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        return False
    shallow = subprocess.run(["git", "-C", str(repo), "rev-parse", "--is-shallow-repository"],
                             capture_output=True, text=True)
    if shallow.returncode != 0 or shallow.stdout.strip() != "true":
        return False
    remote = os.environ.get("CMUX_CLIPPY_VERDICT_REMOTE", "").strip()
    if not remote:
        if subprocess.run(["git", "-C", str(repo), "remote", "get-url", "origin"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
            return False
        remote = "origin"
    for _ in range(2):
        try:
            res = subprocess.run(
                ["git", "-C", str(repo), "fetch", "--no-tags", "--no-recurse-submodules",
                 "--quiet", "--filter=tree:0", "--deepen=200", remote, base],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
            )
        except (OSError, subprocess.SubprocessError):
            break
        if res.returncode != 0:
            break
        if subprocess.run(check, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            return True
    return False


def trusted_base_reds(repo: Path, base: str, workspace: dict[str, str]) -> tuple[dict[str, dict], str]:
    """The members the base fails to compile, from the recorded verdict at $CMUX_CLIPPY_BASE_VERDICT (write_verdict(),
    for the base or an earlier feat-cmux-next commit), and that verdict's commit. A member counts only when every
    input its recorded result rests on has the same id at the base, so an older commit's verdict holds exactly
    where nothing it depends on changed since. A missing, unreadable or incomplete verdict trusts none."""
    where = os.environ.get("CMUX_CLIPPY_BASE_VERDICT", "")
    if not where or not base or set(base) == {"0"}:
        return {}, ""
    try:
        doc = json.loads(Path(where).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}, ""
    if not isinstance(doc, dict) or doc.get("version") != VERDICT_VERSION or doc.get("complete") is not True:
        return {}, ""
    sha = str(doc.get("sha") or "")
    # A verdict from after the base (the newest one, read while a PR's base is older) says nothing of the base: the
    # red it records may have landed after it, and its file ids match the base's whenever the red's own files are
    # older than both. clippy-base-seed.sh reads the newest at or before the base; this keeps any other one out.
    if not sha or not _is_ancestor_deepening(repo, sha, base):
        print(f"cmux-tui-clippy-changed: the verdict at {sha[:12] or '?'} is not at or before the base "
              f"{base[:12]}; trusting none of it", flush=True)
        return {}, ""
    members = set(workspace.values())
    trusted: dict[str, dict] = {}
    candidates = [
        (name, row, inputs)
        for name, row in (doc.get("red") or {}).items()
        if name in members and isinstance(row, dict)
        and isinstance((inputs := row.get("inputs")), dict) and inputs
    ]
    if not candidates:
        return trusted, sha
    all_inputs = sorted({path for _, _, inputs in candidates for path in inputs})
    batched_inputs: dict[str, str] | None
    try:
        batched_inputs = tree_oids(repo, base, all_inputs)
    except subprocess.CalledProcessError:
        batched_inputs = None
    mismatched: list[tuple[str, dict]] = []
    for name, row, inputs in candidates:
        if batched_inputs is not None:
            now = batched_inputs
        else:
            try:
                now = tree_oids(repo, base, sorted(inputs))
            except subprocess.CalledProcessError:
                continue
        if all(now.get(path) == oid for path, oid in inputs.items()):
            trusted[name] = row
            continue
        mismatched.append((name, row))
    if mismatched:
        all_files = sorted({
            path
            for _, row in mismatched
            if isinstance((files := row.get("file_oids")), dict) and files and all(files.values())
            for path in files
        })
        batched_files: dict[str, str] | None = None
        if all_files:
            try:
                batched_files = tree_oids(repo, base, all_files)
            except subprocess.CalledProcessError:
                batched_files = None
        # The member's inputs are every directory it depends on, so on a busy base they move within minutes of
        # the seed (cmux-tui-lib's ~30 times an hour) and the exact match above never held: on 2026-11-29 the
        # `rings` E0063 base red in cmux-tui/src/cli/app/try_cmd/daemon_updates_tests.rs failed 109 of 147
        # clippy-changed steps in 3.8 h (17.6 job-h), each after ~580 s, though the verdict recorded it. A red
        # whose own files are unchanged at the base still stands there: the files that fail are the same, and a
        # fix that leaves them alone (a revert of what they call) is caught by the next seed, which replaces this
        # verdict one seed run later (cmux-tui-clippy-seed.yml, SEED_INTERVAL_MINUTES).
        for name, row in mismatched:
            files = row.get("file_oids")
            if isinstance(files, dict) and files and all(files.values()):
                if batched_files is not None:
                    at_base = batched_files
                else:
                    try:
                        at_base = tree_oids(repo, base, sorted(files))
                    except subprocess.CalledProcessError:
                        at_base = {}
                if all(at_base.get(path) == oid for path, oid in files.items()):
                    print(f"cmux-tui-clippy-changed: the verdict at {sha[:12]} has {name} red; its inputs changed "
                          f"before the base {base[:12]} but its red files did not, so it is red there too", flush=True)
                    trusted[name] = row
                    continue
            print(f"cmux-tui-clippy-changed: the verdict at {sha[:12]} has {name} red, but its inputs changed "
                  f"before the base {base[:12]}; linting it", flush=True)
    return trusted, sha


def base_red_reach(changed: set[str], reds: dict[str, dict], dependents: dict[str, set[str]]) -> set[str]:
    """Every member this change does not touch that the base already fails to compile: a recorded red member, or a
    user of a recorded red member's library."""
    roots = {name for name in reds if name not in changed}
    return (set(roots) | with_dependents({name for name in roots if reds[name].get("lib")}, dependents)) - changed


def base_red_skips(selected: list[str], changed: set[str], reds: dict[str, dict],
                   dependents: dict[str, set[str]]) -> list[str]:
    """The selected members this change does not touch that the base already fails to compile: a recorded red
    member, or a user of a recorded red member's library. A member the change touches is always linted."""
    return sorted(set(selected) & base_red_reach(changed, reds, dependents))


def base_red_outside(selected: list[str], changed: set[str], reds: dict[str, dict],
                     dependents: dict[str, set[str]]) -> list[str]:
    """The base reds this change neither touches nor selects. A `-p` run never builds them; a seeded `--workspace`
    run (seeded_scope) does, since the base moved them after the seed, and cargo caches no failed unit, so it
    rechecks each and fails on the base's red: the base red of 16:16-18:18Z 2026-11-30 (#68156) failed
    cmux-next-fast-gates.yml compile jobs on changes that never reached that crate (job 142022365354, 838 s). They are
    left out with `--exclude` like a selected base red."""
    return sorted(base_red_reach(changed, reds, dependents) - set(selected))


def report_base_red_skips(skipped: list[str], reds: dict[str, dict], dependents: dict[str, set[str]],
                          base: str, sha: str, scope: str, passed: bool | None) -> None:
    """The base-red notice for the members left out, then the verdict on the members this change reaches."""
    left = set(skipped)
    for name in sorted(reds):
        reached = name in left or bool(left & with_dependents({name}, dependents))
        if not reached:
            continue
        for path in reds[name].get("files", []):
            print(f"::warning title=cmux-tui clippy (base red)::{path} is red and this change does not touch it: "
                  f"the base {base[:12]} already fails here (recorded at {sha[:12]}), so this check did not lint "
                  f"{', '.join(skipped)}. Fix it on the base branch in its own pull request")
    if passed is None:
        return
    print(f"cmux-tui-clippy-changed: verdict for the members this change reaches ({scope or 'none'}): "
          f"{'pass' if passed else 'FAIL'}; not linted (red on the base): {', '.join(skipped)}", flush=True)


RED_CRATE = re.compile(r"^  ([A-Za-z0-9_.-]+): clippy::[a-z_]+ [0-9]+ > ")


def still_red(ratchet_out: str, packages: list[str], libs: set[str] | None) -> tuple[list[str], bool] | None:
    """The `-p` arguments and lib flag for the crates the ratchet's --untouched-is-base pass still names red, or
    None (lint every selected package at the base, as before) when it names none, names a crate the run did not
    select, or the caller did not say which packages have a library."""
    if libs is None:
        return None
    crates = sorted({m.group(1) for line in ratchet_out.splitlines() if (m := RED_CRATE.match(line))})
    if not crates:
        return None
    selected = set(packages[1::2]) if packages and packages[0] == "-p" else None
    if selected is not None and not set(crates) <= selected:
        return None
    return [arg for crate in crates for arg in ("-p", crate)], any(crate in libs for crate in crates)


def artifact_package(package_id: str) -> str:
    """The package name in a cargo JSON `package_id`: `name 1.0 (path+file://...)` on older cargo,
    `path+file:///.../dir#1.0` or `path+file:///.../dir#name@1.0` on newer."""
    if not package_id.startswith(("path+", "registry+", "git+", "sparse+")):
        return package_id.split(" ", 1)[0]
    location, _, fragment = package_id.rpartition("#")
    if "@" in fragment:
        return fragment.split("@", 1)[0]
    return location.rstrip("/").rsplit("/", 1)[-1]


def head_features(clippy_json: Path, crates: list[str]) -> list[str] | None:
    """`--no-default-features --features ...` that give each of `crates` the features cargo unified for it in the
    head run, or None when the run names no artifact for one of them. Linting a crate alone resolves only its own
    defaults: cmux#45686 (2026-11-28) linted acpmux with cmux-tui (hub-carrier) and cmux-tui-core (test-support),
    then linted the base with `-p acpmux` alone, so the base counted fewer hits (indexing_slicing 788 vs the head's
    870) and the hits a dependent's features compile read as the change's."""
    found: dict[str, set[str]] = {}
    crates_set = set(crates)
    try:
        with clippy_json.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if '"compiler-artifact"' not in line:
                    continue
                match = _PACKAGE_ID_RE.search(line)
                if match is not None and artifact_package(match.group(1)) not in crates_set:
                    continue
                try:
                    message = json.loads(line)
                except json.JSONDecodeError:
                    continue
                name = artifact_package(str(message.get("package_id", "")))
                if name in crates_set:
                    found.setdefault(name, set()).update(message.get("features") or [])
    except OSError:
        return None
    if crates_set - found.keys():
        return None
    wanted = sorted(f"{crate}/{feature}" for crate in crates for feature in found[crate])
    return ["--no-default-features", *(["--features", ",".join(wanted)] if wanted else [])]


def ratchet_targets(has_lib):
    """The panic ratchet's cargo targets: production code, plus examples so cargo unifies features as --all-targets did
    (see the module docstring); the ratchet skips example messages."""
    return ["--lib", "--bins", "--examples"] if has_lib else ["--bins", "--examples"]


def panic_ratchet(repo: Path, packages: list[str], has_lib: bool, scope: str, out: Path, compare: str = "",
                  libs: set[str] | None = None, only: set[str] | None = None) -> int:
    """Lint the production targets of `packages` with the ratchet's flags into `out`, then let
    the ratchet judge them. Cargo refuses `--lib` when no selected package has a library.
    With `compare` (a base commit) a HEAD the baseline already passes is green as it stands:
    the base run only excuses counts over the baseline, so it cannot change that verdict. Only
    a red HEAD lints the base too, into `<out>.base`, and the ratchet then charges HEAD only for
    counts the base does not reach. On a green PR that skips one lint of the changed packages
    (80 s of the job's 6 min on #37445, run 42334950081).
    An optional member the clippy step before it left out (ci-oops, CMUX_OOPS_DROPPED_CARGO_MEMBER) is left out here
    too: it does not compile, and the ratchet keeps its baseline row.
    With `only` (a `--workspace` run, ratchet_scope) the JSON keeps just those packages' artifacts and messages, so
    the ratchet judges what the `-p` run would have."""
    if (oops := load_isolate(repo)) and (gone := oops.dropped_from_env("cargo-member")):
        print(f"cmux-tui-clippy-changed: leaving out {', '.join(gone)} (ci-oops: it does not compile on this pull "
              "request; the clippy step filed its follow-up)", flush=True)
        packages = oops.without("cargo-member", packages, gone)
        if packages is None:
            print("cmux-tui-clippy-changed: no package left for the panic ratchet", flush=True)
            return 0
    ratchet = repo / RATCHET
    flags = subprocess.run([sys.executable, str(ratchet), "--flags"], check=True,
                           stdout=subprocess.PIPE, text=True).stdout.split()
    targets = ratchet_targets(has_lib)
    command = ["cargo", "clippy", "--locked", *packages, *targets, "--message-format=json", "--", *flags, *CAP_LINTS]
    out.parent.mkdir(parents=True, exist_ok=True)
    # Cargo's stderr is kept beside the JSON so the ratchet can name a stale lockfile as the cause.
    cargo_log = out.with_name(out.name + ".stderr")
    judge = [sys.executable, str(ratchet), "--repo", str(repo), "--clippy-json", str(out),
             "--cargo-log", str(cargo_log)]
    print(f"cmux-tui-clippy-changed: panic ratchet on {scope}", flush=True)
    lock = None
    if try_reuse_ratchet_handoff(repo, ratchet_handoff_dir(), packages, targets, flags, out, cargo_log):
        print("cmux-tui-clippy-changed: reusing production clippy JSON from the clippy step (0s cargo)", flush=True)
    else:
        print(" ".join(command), flush=True)
        stderr_lines: list[str] = []
        with out.open("w", encoding="utf-8") as handle, cargo_log.open("w", encoding="utf-8") as log:
            process = subprocess.Popen(command, cwd=repo / ROOT, stdout=handle, stderr=subprocess.PIPE,
                                       text=True, errors="replace")
            assert process.stderr is not None
            for line in process.stderr:
                sys.stderr.write(line)
                log.write(line)
                stderr_lines.append(line)
                lock = lock or stale_lock(line, repo)
            sys.stderr.flush()
            cargo_rc = process.wait()
        if cargo_rc and (killed := killed_units(stderr_lines)):
            print(f"::error title=cmux-tui panic ratchet::the compiler was killed ({killed[0]}) on "
                  f"{', '.join(killed[1:]) or 'a unit'} for {scope}: the runner ran out of memory, not a code error.")
            return KILLED_RC
    if only is not None:
        keep_packages(out, only)
    # The ratchet refuses a run with no build-finished success line, so a failed build is red there.
    if compare:
        strict = subprocess.run(judge, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if strict.returncode == 0:
            print(strict.stdout, end="", flush=True)
            print(f"cmux-tui-clippy-changed: HEAD passes the baseline, so the base {compare} is not linted", flush=True)
            return 0
        # A count over the baseline with every hit in a file this change never touched is the base's own drift
        # (a crate that merged over its row, or with none): the base run could only excuse it. Linting the base
        # cost ~5 min a job (run 45929462416: 20 crates over, none touched); only a hit in a touched file needs it.
        untouched = subprocess.run([*judge, "--untouched-is-base", "--diff-base", compare],
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if untouched.returncode == 0:
            print(untouched.stdout, end="", flush=True)
            print(f"cmux-tui-clippy-changed: every count over the baseline is in files this change does not touch, "
                  f"so the base {compare} is not linted", flush=True)
            return 0
        base_out = out.with_name(out.name + ".base")
        head = fmt_changed.git(repo, "rev-parse", "HEAD").strip()
        # Only the crates still red after the untouched pass read the base run, so the base lints just those
        # (their dependents are never judged against it). Before, it linted every selected package again:
        # 1.5-2.8 min in 9 of 40 sampled clippy-changed steps (2026-11-27), mostly dependents such as cmux-tui
        # that a change to acpmux reaches but whose counts the base run never excused. The final judge keeps
        # --untouched-is-base, so a crate the base run now leaves out is judged as the untouched pass judged it.
        base_command = command
        base_scope = scope
        red = still_red(untouched.stdout, packages, libs)
        # The narrowed lint keeps the head run's unified features, else it lints every selected package as before.
        features = head_features(out, red[0][1::2]) if red is not None else None
        if red is not None and features is not None:
            red_packages, red_has_lib = red
            targets = ratchet_targets(red_has_lib)
            base_command = ["cargo", "clippy", "--locked", *red_packages, *features, *targets,
                            "--message-format=json", "--", *flags, *CAP_LINTS]
            base_scope = ", ".join(red_packages[1::2])
            judge += ["--untouched-is-base", "--diff-base", compare]
        print(f"cmux-tui-clippy-changed: HEAD is over the baseline; panic ratchet on {base_scope} at the base {compare}",
              flush=True)
        print(" ".join(base_command), flush=True)
        fmt_changed.git(repo, "checkout", "--quiet", "--detach", compare)
        base_stderr_lines: list[str] = []
        base_cargo_rc = 0
        try:
            with base_out.open("w", encoding="utf-8") as handle:
                base_proc = subprocess.Popen(base_command, cwd=repo / ROOT, stdout=handle, stderr=subprocess.PIPE,
                                             text=True, errors="replace")
                assert base_proc.stderr is not None
                for line in base_proc.stderr:
                    sys.stderr.write(line)
                    base_stderr_lines.append(line)
                sys.stderr.flush()
                base_cargo_rc = base_proc.wait()
        finally:
            fmt_changed.git(repo, "checkout", "--quiet", "--detach", head)
        if base_cargo_rc and (killed := killed_units(base_stderr_lines)):
            print(f"::error title=cmux-tui panic ratchet::the compiler was killed ({killed[0]}) on "
                  f"{', '.join(killed[1:]) or 'a unit'} for {base_scope} at base {compare}: the runner ran out of memory, not a code error.")
            return KILLED_RC
        if only is not None and base_command is command:
            keep_packages(base_out, only)
        judge += ["--base-clippy-json", str(base_out)]
    rc = subprocess.run(judge).returncode
    if rc and lock:
        print(stale_lock_error("cmux-tui panic ratchet", lock))
    elif rc:
        print(f"::error title=cmux-tui panic ratchet::the panic ratchet is red for {scope}; "
              f"its log above names each new hit (plans/cmux-next/rust-panic-free.md)")
    return 1 if rc else 0

if __name__ == "__main__":
    sys.exit(main())
