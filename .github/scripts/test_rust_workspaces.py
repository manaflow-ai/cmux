#!/usr/bin/env python3
"""Behavior tests for the every-Cargo-workspace PR check (rust-workspaces.py).

Workspaces beside cmux-tui's (optchat-chief, the FFI and host crates with a
[workspace] of their own, the cloud server, ...) had no PR clippy or tests.
These tests drive the list check, the planner and the runner on a scratch
repository with a fake cargo that records its calls.
"""

from __future__ import annotations

import json
import multiprocessing
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest


SCRIPT = Path(__file__).with_name("rust-workspaces.py")
FAKE_CARGO = """#!/usr/bin/env bash
# The script's probes are not logged: `nextest --version` says nextest is installed only under FAKE_NEXTEST=1, and
# `metadata` prints nothing, which the script reads as "may have a library" and so runs the doctests.
[[ "$1 $2" == "nextest --version" ]] && { [[ -n "${FAKE_NEXTEST:-}" ]]; exit; }
[[ "$1" == "metadata" ]] && exit 0
printf '%s|%s\\n' "$PWD" "$*" >> "$CARGO_LOG"
[[ "$*" == *--no-tests=fail* ]] && exit "${FAKE_KNOWN_RED:-0}"
if [[ "$1" == "${FAIL_SUBCOMMAND:-none}" ]]; then
  [[ -n "${STALE_LOCK:-}" ]] && echo "error: cannot update the lock file $PWD/Cargo.lock because --locked was passed to prevent this" >&2
  exit 101
fi
exit 0
"""
LIST = """
[[workspace]]
root = "ws"
covered_by = ".github/workflows/ws.yml"

[[workspace]]
root = "ws/crates/own"
run = true

[[workspace]]
root = "solo"
run = true
args = ["--features", "x"]

[[workspace]]
root = "ws/vendor/up"
skip = "vendored"

[[workspace]]
root = "term"
run = true

[[workspace]]
root = "vws"
run = true
inputs = ["docs/vws-protocol.json"]

[[workspace]]
root = "solo/tool"
run = true

[[workspace]]
root = "vws/side"
run = true
"""


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class RustWorkspacesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._template_tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls._template_tmp.cleanup)
        troot = Path(cls._template_tmp.name)
        repo = troot / "repo"

        def write(rel: str, text: str) -> None:
            target = repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)

        # ws: a workspace whose members inherit path dependencies from it.
        write("ws/Cargo.toml", '[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/own", "vendor/up"]\n\n'
                   '[workspace.dependencies]\na = { path = "crates/a" }\nc = { path = "crates/c" }\n')
        write("ws/crates/a/Cargo.toml", '[package]\nname = "a"\n')
        write("ws/crates/a/src/lib.rs", "pub fn a() {}\n")
        write("ws/crates/b/Cargo.toml", '[package]\nname = "b"\n\n[dependencies]\na = { workspace = true }\n\n'
                   '[dev-dependencies]\nc = { workspace = true }\n')
        write("ws/crates/b/src/lib.rs", "pub fn b() {}\n")
        write("ws/crates/c/Cargo.toml", '[package]\nname = "c"\n')
        write("ws/crates/c/src/lib.rs", "pub fn c() {}\n")
        # own: a crate inside ws's tree with a workspace of its own, using a by path.
        write("ws/crates/own/Cargo.toml", '[package]\nname = "own"\n\n[workspace]\n\n[dependencies]\na = { path = "../a" }\n')
        write("ws/crates/own/src/lib.rs", "pub fn own() {}\n")
        write("ws/crates/own/Cargo.lock", "# lock\n")
        # up: excluded from ws without a [workspace] of its own, so it is one.
        write("ws/vendor/up/Cargo.toml", '[package]\nname = "up"\n')
        # solo: a package outside every workspace, using b (and through it a).
        write("solo/Cargo.toml", '[package]\nname = "solo"\n\n[target.\'cfg(unix)\'.dependencies]\nb = { path = "../ws/crates/b" }\n')
        # solo embeds a schema and a skill file, and a sibling's file through concat!.
        write("solo/src/main.rs", 'const S: &str = include_str!("../../schemas/s.json");\n'
                   'const K: &str = include_str!("../skills/k/SKILL.md");\n'
                   'const P: &str = include_str!(concat!("../../proto/v1_", "x.json"));\nfn main() {}\n')
        write("solo/skills/k/SKILL.md", "---\nname: k\n---\n")
        write("solo/README.md", "solo\n")
        write("schemas/s.json", "{}\n")
        write("proto/v1_x.json", "{}\n")
        # own's tests read fixtures from the tree through CARGO_MANIFEST_DIR.
        write("ws/crates/own/tests/t.rs", 'let dir = Path::new(env!("CARGO_MANIFEST_DIR"))\n    .join("../../../fixtures");\n')
        write("fixtures/f.json", "{}\n")
        # term's build script reads a token file through a const; its tests name a
        # "../" path that does not exist, which must not count.
        write("term/build.rs", 'const TOKENS: &str = "../tokens/t.json";\nconst NOPE: &str = "../escape";\nfn main() {}\n')
        write("tokens/t.json", "{}\n")
        # vws: a virtual workspace (no [package] at its root) with a lockfile and toolchain pin.
        write("vws/Cargo.toml", '[workspace]\nmembers = ["m"]\nexclude = ["side"]\n')
        # Inside run entries' trees but workspaces of their own: solo/tool has a [workspace] (as
        # cmux-tui/crates/cmux-app-ffi does inside cmux-tui), vws/side is in vws's `exclude`.
        write("solo/tool/Cargo.toml", '[package]\nname = "tool"\n\n[workspace]\n')
        write("solo/tool/src/lib.rs", 'const T: &str = include_str!("../../../tokens/t.json");\n')
        write("vws/side/Cargo.toml", '[package]\nname = "side"\n')
        write("vws/side/src/lib.rs", "pub fn side() {}\n")
        write("vws/Cargo.lock", "# lock\n")
        write("vws/rust-toolchain.toml", '[toolchain]\nchannel = "1.91.0"\n')
        write("vws/m/Cargo.toml", '[package]\nname = "m"\n')
        write("docs/vws-protocol.json", "{}\n")
        write("docs/other.md", "other\n")
        # term: uses the ghostty-vt-sys crate.
        write("term/Cargo.toml", '[package]\nname = "term"\n\n[dependencies]\nghostty-vt-sys = { path = "../gvs" }\n')
        write("gvs/Cargo.toml", '[package]\nname = "ghostty-vt-sys"\n\n[workspace]\n')
        write(".github/workflows/ws.yml", "on:\n  pull_request:\n# lints ws\n")
        write(".github/rust-workspaces.toml", LIST + '\n[[workspace]]\nroot = "gvs"\nskip = "test"\n')
        def tgit(*args: str) -> str:
            return subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t",
                 "-c", "commit.gpgsign=false", *args],
                check=True, capture_output=True, text=True, timeout=60,
            ).stdout

        tgit("init", "-q")
        hooks = repo / ".git" / "hooks"
        if hooks.is_dir():
            shutil.rmtree(hooks)
        tgit("add", ".")
        tgit("commit", "-qm", "base")
        cls._base = tgit("rev-parse", "HEAD").strip()
        cls._template_repo = repo
        cls._bin_dir = troot / "bin"
        cls._bin_dir.mkdir()
        (cls._bin_dir / "cargo").write_text(FAKE_CARGO)
        (cls._bin_dir / "cargo").chmod(0o755)
        if cls is RustWorkspacesTests:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        shutil.copytree(self._template_repo, self.repo)
        self.base = self._base
        self.log = self.tmp / "cargo.log"
        self.env = {**os.environ, "PATH": f"{self._bin_dir}:{os.environ['PATH']}", "CARGO_LOG": str(self.log)}

    def write(self, path: str, text: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
             "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True,
        ).stdout

    def head(self) -> str:
        return self.git("rev-parse", "HEAD").strip()

    def change(self, path: str, text: str = "// changed\n") -> None:
        self.write(path, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "change")

    def script(self, *args: str, env: dict | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, str(SCRIPT), *args, "--repo", str(self.repo)],
                              env=env or self.env, capture_output=True, text=True)

    def planned(self, base: str | None = None) -> list[str]:
        result = self.script("plan", "--base", self.base if base is None else base)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [job["root"] for job in json.loads(result.stdout)]

    # check

    @_fork_case("RustWorkspacesTests")
    def test_a_list_naming_every_workspace_passes(self) -> None:
        result = self.script("check")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("RustWorkspacesTests")
    def test_a_workspace_listed_as_run_and_skip_fails_the_check(self) -> None:
        path = ".github/rust-workspaces.toml"
        original = (self.repo / path).read_text()
        self.write(path, original + '\n[[workspace]]\nroot = "solo"\nskip = "separate benchmark gate"\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("solo is listed more than once", result.stdout)
        self.write(path, original)
        result = self.script("check")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("RustWorkspacesTests")
    def test_a_new_workspace_without_an_entry_fails_the_check(self) -> None:
        self.change("tools/new/Cargo.toml", '[package]\nname = "new"\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("tools/new is a Cargo workspace with no entry", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_a_cargo_fuzz_workspace_needs_no_entry(self) -> None:
        self.change("cmux-tui/crates/fast/fuzz/Cargo.toml", '[package]\nname = "fast-fuzz"\n\n[workspace]\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.change("tools/fuzz/Cargo.toml", '[package]\nname = "other-fuzz"\n\n[workspace]\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("tools/fuzz is a Cargo workspace with no entry", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_an_entry_that_is_not_a_workspace_fails_the_check(self) -> None:
        self.change(".github/rust-workspaces.toml", LIST + '\n[[workspace]]\nroot = "gvs"\nskip = "t"\n'
                    '\n[[workspace]]\nroot = "ws/crates/a"\nrun = true\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("'ws/crates/a' in .github/rust-workspaces.toml is not a Cargo workspace root", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_a_covered_by_workflow_must_name_the_root(self) -> None:
        self.change(".github/workflows/ws.yml", "# lints something else\n")
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("ws: .github/workflows/ws.yml does not exist or does not name ws", result.stdout)

    def covered(self, on: str, caller: str = "") -> str:
        self.write(".github/workflows/ws.yml", f"on:\n{on}\njobs: {{}}  # ws\n")
        self.change(".github/workflows/caller.yml",
                    f"on:\n{caller}\njobs:\n  ws:\n    uses: ./.github/workflows/ws.yml\n" if caller else "on: push\n")
        return self.script("check").stdout

    @_fork_case("RustWorkspacesTests")
    def test_a_workflow_only_a_person_starts_covers_nothing(self) -> None:
        # cmux-tui's `cargo test --workspace` was in a dispatch-only workflow: 6,700 tests ran nowhere for months.
        by_hand = "runs only when a person starts it"
        self.assertIn(by_hand, self.covered("  workflow_dispatch:\n    inputs:\n      push:\n        type: string"))
        self.assertIn(by_hand, self.covered("  workflow_call:\n  workflow_dispatch:"))
        self.assertIn(by_hand, self.covered("  workflow_call:", caller="  workflow_dispatch:"))
        self.assertNotIn(by_hand, self.covered("  workflow_call:", caller="  push:\n    branches: [main]"))
        self.assertNotIn(by_hand, self.covered("  workflow_dispatch:\n  schedule:\n    - cron: '0 1 * * *'"))

    @_fork_case("RustWorkspacesTests")
    def test_a_skip_reason_may_not_lean_on_a_workflow_only_a_person_starts(self) -> None:
        listed = self.repo / ".github/rust-workspaces.toml"
        self.write(".github/workflows/hand.yml", "on: workflow_dispatch\n")
        self.change(".github/rust-workspaces.toml",
                    listed.read_text().replace('skip = "vendored"', 'skip = "vendored; hand.yml runs its tests"'))
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("ws/vendor/up: its reason names hand.yml, which runs only when", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_an_entry_needs_exactly_one_way_of_being_checked(self) -> None:
        self.change(".github/rust-workspaces.toml", LIST.replace('args = ["--features", "x"]', 'skip = "both"')
                    + '\n[[workspace]]\nroot = "gvs"\nskip = "t"\n')
        result = self.script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("solo needs exactly one of", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_a_key_a_merge_left_twice_fails_check_and_plan_naming_file_and_line(self) -> None:
        # cmux#58656: a merge left `url.workspace = true` twice in one Cargo.toml; cargo said
        # "duplicate key" and these steps died in a traceback. Every bad manifest gets one line.
        self.write("ws/crates/a/Cargo.toml", '[package]\nname = "a"\n\n[dependencies]\nurl.workspace = true\n'
                   'serde.workspace = true\nurl.workspace = true\n')
        self.change("ws/crates/c/Cargo.toml", '[package]\nname = "c"\nname = "c"\n')
        for args in (("check",), ("plan", "--base", self.base)):
            result = self.script(*args)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertIn("::error file=ws/crates/a/Cargo.toml,line=7,title=Cargo.toml does not parse::", result.stdout)
            self.assertIn("::error file=ws/crates/c/Cargo.toml,line=3,", result.stdout)

    # plan

    @_fork_case("RustWorkspacesTests")
    def test_a_change_plans_every_workspace_using_it_by_path(self) -> None:
        # own uses a directly; solo uses b, which uses a (inherited from ws's manifest).
        self.change("ws/crates/a/src/lib.rs")
        self.assertEqual(self.planned(), ["ws/crates/own", "solo"])

    @_fork_case("RustWorkspacesTests")
    def test_a_path_dependency_manifest_change_plans_its_consumers(self) -> None:
        # Cargo metadata changes can invalidate a consumer's standalone lockfile
        # even when the dependency source itself is untouched.
        self.change("ws/crates/a/Cargo.toml", '[package]\nname = "a"\n\n[dependencies]\nserde = "1"\n')
        self.assertEqual(self.planned(), ["ws/crates/own", "solo"])

    @_fork_case("RustWorkspacesTests")
    def test_a_dev_dependency_of_a_dependency_does_not_reach_further(self) -> None:
        # b's tests use c, but solo only builds b's library.
        self.change("ws/crates/c/src/lib.rs")
        self.assertEqual(self.planned(), [])

    @_fork_case("RustWorkspacesTests")
    def test_a_change_inside_a_workspace_plans_only_it(self) -> None:
        self.change("solo/src/main.rs")
        self.assertEqual(self.planned(), ["solo"])

    @_fork_case("RustWorkspacesTests")
    def test_the_manifest_a_dependency_inherits_from_plans_its_users(self) -> None:
        self.change("ws/Cargo.toml", '[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/own", "vendor/up"]\n\n'
                    '[workspace.dependencies]\na = { path = "crates/a", features = ["f"] }\nc = { path = "crates/c" }\n')
        # Both reach ws's members (own through a, solo through b and a).
        self.assertEqual(self.planned(), ["ws/crates/own", "solo"])

    @_fork_case("RustWorkspacesTests")
    def test_a_file_outside_every_workspace_and_its_reads_plans_nothing(self) -> None:
        self.change("docs/other.md", "more\n")
        self.assertEqual(self.planned(), [])

    @_fork_case("RustWorkspacesTests")
    def test_any_file_in_a_workspace_plans_it_markdown_too(self) -> None:
        # A skill file is code here (include_str!), so no suffix is ignored.
        self.change("solo/skills/k/SKILL.md", "---\nname: broken\n")
        self.assertEqual(self.planned(), ["solo"])

    @_fork_case("RustWorkspacesTests")
    def test_a_virtual_workspaces_lockfile_or_toolchain_pin_plans_it(self) -> None:
        for path in ("vws/Cargo.lock", "vws/rust-toolchain.toml"):
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, "# bumped\n")
                self.assertEqual(self.planned(), ["vws"])

    @_fork_case("RustWorkspacesTests")
    def test_files_read_from_elsewhere_in_the_tree_plan_their_readers(self) -> None:
        cases = {
            "schemas/s.json": ["solo"],          # include_str! relative to the source file
            "proto/v1_y.json": ["solo"],         # a concat! prefix: its directory
            "fixtures/f.json": ["ws/crates/own"],  # CARGO_MANIFEST_DIR joined with a path
            "docs/vws-protocol.json": ["vws"],   # the entry's inputs
            "tokens/t.json": ["term", "solo/tool"],  # a "../" const naming a tracked file; include_str!
        }
        for path, planned in cases.items():
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, "{\"v\": 2}\n")
                self.assertEqual(self.planned(), planned)

    @_fork_case("RustWorkspacesTests")
    def test_reads_only_plans_a_workspace_only_for_a_file_it_reads_from_elsewhere(self) -> None:
        # A pull request into feat-cmux-next skips this workflow's jobs (affected-jobs.json pull_request_skip), so
        # #53827 changed DaemonLanePolicy.swift, which a cmux-next-ios/rust test include_str!s, and landed with that
        # test red. --reads-only is what such a pull request still runs: the readers of a file it changes.
        cases = {
            "schemas/s.json": ["solo"],              # include_str! relative to the source file
            "proto/v1_y.json": ["solo"],             # a concat! prefix: its directory
            "fixtures/f.json": ["ws/crates/own"],    # CARGO_MANIFEST_DIR joined with a path
            "tokens/t.json": ["term", "solo/tool"],  # a "../" const naming a tracked file; include_str!
            "docs/vws-protocol.json": [],            # an entry's inputs: the push runs them
            "solo/src/main.rs": [],                  # a workspace's own file: the push runs it
            "ws/crates/a/src/lib.rs": [],            # a path dependency's file: the push runs it
            ".github/rust-workspaces.toml": [],      # the planner's own files: its own job tests them
        }
        for path, planned in cases.items():
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, "// changed\n" if path.endswith(".rs") else "{\"v\": 2}\n"
                            if path.endswith(".json") else LIST + "\n# changed\n")
                result = self.script("plan", "--base", self.base, "--reads-only")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual([job["root"] for job in json.loads(result.stdout)], planned)

    def mw(self) -> None:
        """mw: a workspace whose root is a package (as cmux-next-ios/rust is) with members p (reads data/p.json from
        outside its tree), q (uses p), r (independent, reads data/r.json) and t (uses q only in its tests)."""
        self.write("mw/Cargo.toml", '[package]\nname = "mw"\n\n[workspace]\nmembers = ["p", "q", "r", "t"]\n')
        self.write("mw/src/lib.rs", 'const R: &str = include_str!("../../data/root.json");\n')
        self.write("mw/p/Cargo.toml", '[package]\nname = "p"\n')
        self.write("mw/p/tests/t.rs", 'const P: &str = include_str!("../../../data/p.json");\n')
        self.write("mw/q/Cargo.toml", '[package]\nname = "q"\n\n[dependencies]\np = { path = "../p" }\n')
        self.write("mw/q/src/lib.rs", "pub fn q() {}\n")
        self.write("mw/r/Cargo.toml", '[package]\nname = "r"\n')
        self.write("mw/r/src/lib.rs", 'const R: &str = include_str!("../../../data/r.json");\n')
        self.write("mw/t/Cargo.toml", '[package]\nname = "t"\n\n[dev-dependencies]\nq = { path = "../q" }\n')
        self.write("data/p.json", "{}\n")
        self.write("data/r.json", "{}\n")
        self.write("data/root.json", "{}\n")
        listed = self.repo / ".github/rust-workspaces.toml"
        self.change(".github/rust-workspaces.toml", listed.read_text() + '\n[[workspace]]\nroot = "mw"\nrun = true\n')
        self.base = self.head()

    @_fork_case("RustWorkspacesTests")
    def test_reads_only_checks_only_the_packages_that_read_the_change_and_their_users(self) -> None:
        # CMUX-1165 (Leo: "Yes, we can go deeper into tests and such"): a pull request changing a file one
        # cmux-next-ios/rust member's test include_str!s ran clippy and the tests of all eight members.
        self.mw()
        cases = {
            "data/p.json": "p q t",      # p reads it; q uses p; t uses q in its tests
            "data/r.json": "r",          # r alone
            "data/root.json": "mw",      # the root package's own source, not its members'
        }
        for path, packages in cases.items():
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, "{\"v\": 2}\n")
                result = self.script("plan", "--base", self.base, "--reads-only")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual([(job["root"], job["packages"]) for job in json.loads(result.stdout)],
                                 [("mw", packages)])

    @_fork_case("RustWorkspacesTests")
    def test_a_full_plan_checks_the_whole_workspace(self) -> None:
        # The push and the post-merge batch plan without --reads-only: every package, as before.
        self.mw()
        self.change("data/p.json", "{\"v\": 2}\n")
        result = self.script("plan", "--base", self.base)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([job["packages"] for job in json.loads(result.stdout) if job["root"] == "mw"], [""])

    @_fork_case("RustWorkspacesTests")
    def test_run_with_packages_selects_them_instead_of_the_workspace(self) -> None:
        self.mw()
        result = self.script("run", "mw", "--packages", "p q", env={**self.env, "FAKE_NEXTEST": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ("mw", "clippy -p p -p q --all-targets -- -D warnings"),
            ("mw", "nextest run -p p -p q --no-tests=pass"),
            ("mw", "test -p p -p q --doc"),
        ])

    @_fork_case("RustWorkspacesTests")
    def test_a_dependencys_own_tests_reads_are_not_its_users_inputs(self) -> None:
        # cmux-action-catalog's tests join CARGO_MANIFEST_DIR with "../../.." (the repository root) and then a path:
        # read as a read of the whole tree, every change planned cmux-app-ffi, the cloud server and three more
        # workspaces that use it by path, whose `cargo test --workspace` never builds a dependency's tests.
        self.write("ws/crates/a/tests/root.rs", 'let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");\n'
                   'let menu = root.join("menus/main.json");\n')
        self.write("ws/crates/a/benches/b.rs", 'const B: &str = include_str!("../../../../bench/data.json");\n')
        self.write("bench/data.json", "{}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "a reads the tree in its own tests and benches")
        for path in ("docs/other.md", "bench/data.json"):
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, "changed\n")
                self.assertEqual(self.planned(), [])
        # A dependency's own sources and build script still count: they are built into the workspace.
        self.base = self.head()
        self.write("ws/crates/a/src/lib.rs", 'const D: &str = include_str!("../../../../bench/data.json");\n')
        self.git("add", "-A")
        self.git("commit", "-qm", "a embeds the file")
        self.base = self.head()
        self.change("bench/data.json", "{\"v\": 3}\n")
        self.assertEqual(self.planned(), ["ws/crates/own", "solo"])

    @_fork_case("RustWorkspacesTests")
    def test_a_root_reference_reads_what_its_comment_lists(self) -> None:
        # CARGO_MANIFEST_DIR/../../.. is the repository root: unannotated, every path reaches its reader (five
        # workspaces ran on 325 of 327 merged PRs, 2026-11-17); `// affected-reads:` names what it reads.
        root = 'let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");\n'
        cases = (("", "README.md", ["ws/crates/own"]),
                 ("// affected-reads: fixtures/f.json\n", "README.md", []),
                 ("// affected-reads: fixtures/f.json\n", "fixtures/f.json", ["ws/crates/own"]),
                 ("// affected-reads: none\n", "README.md", []),
                 ("// affected-reads: fixtures/gone.json\n", "README.md", ["ws/crates/own"]))  # stale: every path
        for i, (note, path, planned) in enumerate(cases):
            with self.subTest(note=note, path=path):
                self.change("ws/crates/own/tests/t.rs", f"// case {i}\n{note}{root}")
                self.base = self.head()
                self.change(path, f"changed {i}\n")
                self.assertEqual(self.planned(), planned)

    @_fork_case("RustWorkspacesTests")
    def test_root_reads_resolves_tracked_paths_on_sparse_checkout(self) -> None:
        # Sparse plan checkouts omit non-Rust files from the worktree; root_reads must resolve tracked
        # affected-reads targets via git ls-files instead of falling back to ".".
        root = 'let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");\n'
        self.change("ws/crates/own/tests/t.rs", f"// sparse\n// affected-reads: fixtures/f.json\n{root}")
        self.base = self.head()
        self.change("README.md", "changed\n")
        (self.repo / "fixtures/f.json").unlink()
        self.assertEqual(self.planned(), [])
        self.base = self.head()
        self.change("fixtures/f.json", "changed\n")
        (self.repo / "fixtures/f.json").unlink()
        self.assertEqual(self.planned(), ["ws/crates/own"])

    @_fork_case("RustWorkspacesTests")
    def test_no_usable_base_or_a_list_change_plans_every_run_entry(self) -> None:
        everything = ["ws/crates/own", "solo", "term", "vws", "solo/tool", "vws/side"]
        for base in ("", "0" * 40, "f" * 40):
            with self.subTest(base=base):
                self.assertEqual(self.planned(base), everything)
        self.change(".github/rust-workspaces.toml", LIST + '\n[[workspace]]\nroot = "gvs"\nskip = "changed"\n')
        self.assertEqual(self.planned(), everything)

    @_fork_case("RustWorkspacesTests")
    def test_a_path_inherited_two_hops_away_plans_its_users(self) -> None:
        """solo uses b, b inherits a from ws, and a inherits `far` from ws's [workspace.dependencies], a path outside
        ws's tree: a change to far is solo's (the cmux#41767 review's class: `{ workspace = true }` resolved through
        the dependency's own workspace, not the user's)."""
        self.write("ws/Cargo.toml", (self.repo / "ws/Cargo.toml").read_text() + 'far = { path = "../far" }\n')
        self.write("ws/crates/a/Cargo.toml", '[package]\nname = "a"\n\n[dependencies]\nfar = { workspace = true }\n')
        self.write("far/Cargo.toml", '[package]\nname = "far"\n\n[workspace]\n')
        self.write("far/src/lib.rs", "pub fn far() {}\n")
        self.git("add", ".")
        self.git("commit", "-qm", "far")
        for path in ("far/src/lib.rs", "far/Cargo.toml"):
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, (self.repo / path).read_text() + ("\n# changed\n" if path.endswith(".toml")
                                                                     else "// changed\n"))
                planned = self.planned()
                self.assertIn("solo", planned)
                self.assertIn("ws/crates/own", planned)

    @_fork_case("RustWorkspacesTests")
    def test_a_patched_crates_own_paths_plan_the_workspace_that_patches_it(self) -> None:
        """vws patches pz by path (as cmux-next-ios/rust patches smoltcp), and pz inherits q from its own
        workspace's [workspace.dependencies]: a change to q is vws's, like one to pz."""
        self.write("vws/Cargo.toml", (self.repo / "vws/Cargo.toml").read_text()
                   + '\n[patch.crates-io]\npz = { path = "../pz" }\n')
        self.write("pz/Cargo.toml", '[package]\nname = "pz"\n\n[workspace]\n\n[workspace.dependencies]\n'
                   'q = { path = "../q" }\n\n[dependencies]\nq = { workspace = true }\n')
        self.write("q/Cargo.toml", '[package]\nname = "q"\n\n[workspace]\n')
        self.write("q/src/lib.rs", "pub fn q() {}\n")
        self.git("add", ".")
        self.git("commit", "-qm", "patch")
        for path in ("q/src/lib.rs", "q/Cargo.toml", "pz/Cargo.toml"):
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, (self.repo / path).read_text() + ("\n# changed\n" if path.endswith(".toml")
                                                                     else "// changed\n"))
                self.assertIn("vws", self.planned())

    @_fork_case("RustWorkspacesTests")
    def test_a_file_read_from_inside_a_nested_workspace_plans_its_reader(self) -> None:
        """solo include_str!s a file inside solo/tool, a workspace of its own under solo's tree: a change to that file
        is solo's too, since an explicit file read crosses the nested boundary (cmux#41767 review F2: read_paths
        dropped it as lexically under solo, and owns() then gave the change to solo/tool alone)."""
        self.write("solo/src/main.rs", (self.repo / "solo/src/main.rs").read_text()
                   + 'const D: &str = include_str!("../tool/data.txt");\n')
        self.write("solo/tool/data.txt", "data\n")
        self.git("add", ".")
        self.git("commit", "-qm", "read")
        self.base = self.head()
        self.change("solo/tool/data.txt", "changed\n")
        planned = self.planned()
        self.assertIn("solo", planned)
        self.assertIn("solo/tool", planned)

    @_fork_case("RustWorkspacesTests")
    def test_a_change_in_a_nested_workspace_plans_only_it(self) -> None:
        """A Cargo.toml below a workspace with a [workspace] of its own, or in its `exclude`, is another workspace:
        a change there is not the outer one's (the cmux#41742 review's F1 class)."""
        cases = {
            "solo/tool/src/lib.rs": ["solo/tool"],
            "solo/tool/Cargo.toml": ["solo/tool"],
            "vws/side/src/lib.rs": ["vws/side"],
            "vws/side/Cargo.toml": ["vws/side"],
        }
        for path, planned in cases.items():
            with self.subTest(path=path):
                self.base = self.head()
                self.change(path, (self.repo / path).read_text() + ("\n# changed\n" if path.endswith(".toml")
                                                                     else "// changed\n"))
                self.assertEqual(self.planned(), planned)

    @_fork_case("RustWorkspacesTests")
    def test_a_member_beside_the_root_plans_the_root(self) -> None:
        # As cmux-app-ffi's workspace takes in ../cmux-rd-ffi: a member named with "../" and no path dependency on it.
        self.write("sib/root/Cargo.toml", '[package]\nname = "root"\n\n[workspace]\nmembers = ["../mem"]\n')
        self.write("sib/mem/Cargo.toml", '[package]\nname = "mem"\nworkspace = "../root"\n')
        self.write("sib/mem/src/lib.rs", "pub fn mem() {}\n")
        self.write(".github/rust-workspaces.toml", (self.repo / ".github/rust-workspaces.toml").read_text()
                   + '\n[[workspace]]\nroot = "sib/root"\nrun = true\n')
        self.git("add", ".")
        self.git("commit", "-qm", "sibling member")
        self.base = self.head()
        self.change("sib/mem/src/lib.rs")
        self.assertEqual(self.planned(), ["sib/root"])
        self.assertEqual(self.script("check").returncode, 0)

    @_fork_case("RustWorkspacesTests")
    def test_a_member_beside_the_root_inherits_its_path_dependencies(self) -> None:
        # cmux#42082 review F1: mem sits under ws's tree, but names sib/root as its workspace; its
        # `{ workspace = true }` dependency resolves from sib/root's [workspace.dependencies], not ws's.
        self.write("sib/root/Cargo.toml", '[package]\nname = "root"\n\n[workspace]\nmembers = ["../../ws/crates/mem"]\n\n'
                   '[workspace.dependencies]\nlib = { path = "../lib" }\n')
        self.write("sib/lib/Cargo.toml", '[package]\nname = "lib"\n\n[workspace]\n')
        self.write("sib/lib/src/lib.rs", "pub fn lib() {}\n")
        self.write("ws/crates/mem/Cargo.toml", '[package]\nname = "mem"\nworkspace = "../../../sib/root"\n\n'
                   '[dependencies]\nlib = { workspace = true }\n')
        self.write(".github/rust-workspaces.toml", (self.repo / ".github/rust-workspaces.toml").read_text()
                   + '\n[[workspace]]\nroot = "sib/root"\nrun = true\n\n[[workspace]]\nroot = "sib/lib"\nskip = "test"\n')
        self.git("add", ".")
        self.git("commit", "-qm", "inherited path")
        self.base = self.head()
        self.change("sib/lib/src/lib.rs")
        self.assertIn("sib/root", self.planned())

    @_fork_case("RustWorkspacesTests")
    def test_a_nested_workspaces_reads_are_not_the_outer_ones(self) -> None:
        # solo/tool's source reads tokens/t.json; solo does not.
        self.change("tokens/t.json", "{\"v\": 3}\n")
        self.assertNotIn("solo", self.planned())

    @_fork_case("RustWorkspacesTests")
    def test_a_workspace_using_ghostty_vt_sys_is_planned_with_ghostty(self) -> None:
        self.change("gvs/src/lib.rs")
        result = self.script("plan", "--base", self.base)
        self.assertEqual(json.loads(result.stdout), [{"root": "term", "name": "term", "shard": "", "ghostty": True, "apt": "", "packages": ""}])

    # run

    def calls(self) -> list[tuple[str, str]]:
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        return [(Path(cwd).name, args) for cwd, args in (line.split("|", 1) for line in lines)]

    @_fork_case("RustWorkspacesTests")
    def test_run_lints_every_target_then_tests_in_the_workspace(self) -> None:
        result = self.script("run", "solo")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ("solo", "clippy --workspace --all-targets --features x -- -D warnings"),
            ("solo", "test --workspace --features x"),
        ])

    @_fork_case("RustWorkspacesTests")
    def test_with_nextest_the_tests_run_side_by_side_then_the_doctests(self) -> None:
        result = self.script("run", "ws/crates/own", env={**self.env, "FAKE_NEXTEST": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ("own", "clippy --locked --workspace --all-targets -- -D warnings"),
            ("own", "nextest run --locked --workspace --no-tests=pass"),
            ("own", "test --locked --workspace --doc"),
        ])

    @_fork_case("RustWorkspacesTests")
    def test_with_nextest_a_test_jobs_entry_runs_nextest_as_is(self) -> None:
        # cmux-next-ios/rust (test_jobs = 4) asked nextest for --no-run --message-format=json-render-diagnostics,
        # which nextest refuses (post-merge batch run 46246862008, job 141296532519).
        listed = self.repo / ".github/rust-workspaces.toml"
        listed.write_text(listed.read_text().replace('root = "ws/crates/own"\nrun = true\n',
                                                     'root = "ws/crates/own"\nrun = true\ntest_jobs = 4\n', 1))
        result = self.script("run", "ws/crates/own", env={**self.env, "FAKE_NEXTEST": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ("own", "clippy --locked --workspace --all-targets -- -D warnings"),
            ("own", "nextest run --locked --workspace --no-tests=pass"),
            ("own", "test --locked --workspace --doc"),
        ])

    RED = '[[test]]\npackage = "p"\nname = "m::red"\nwhy = "w"\nowner = "o"\nsince = "2026-12-25"\n'

    def parts(self, red: str = "") -> None:
        """mw in three parts, with RED as its known reds."""
        self.mw()
        listed = self.repo / ".github/rust-workspaces.toml"
        self.write("mw/red.toml", red)
        self.write("mw/Cargo.lock", "# lock\n")
        self.change(".github/rust-workspaces.toml", listed.read_text().replace(
            'root = "mw"\nrun = true\n',
            'root = "mw"\nrun = true\nclippy = false\nshards = 3\nprofile = "fast-test"\nknown_red = "mw/red.toml"\n'))
        self.base = self.head()

    def planned_parts(self, *flags: str) -> list[tuple[str, str, str]]:
        result = self.script("plan", "--base", self.base, *flags)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [(job["name"], job["shard"], job["packages"]) for job in json.loads(result.stdout)
                if job["root"] == "mw"]

    @_fork_case("RustWorkspacesTests")
    def test_a_pull_request_tests_the_packages_it_changes_and_their_users_in_parts(self) -> None:
        self.parts()
        self.change("mw/p/src/lib.rs")
        self.assertEqual(self.planned_parts("--reads-only"), [
            ("mw:1-of-3", "1/3", "p q t"), ("mw:2-of-3", "2/3", "p q t"), ("mw:3-of-3", "3/3", "p q t")])
        # After the merge: every package.
        self.assertEqual(self.planned_parts(), [("mw:1-of-3", "1/3", ""), ("mw:2-of-3", "2/3", ""),
                                                ("mw:3-of-3", "3/3", "")])

    @_fork_case("RustWorkspacesTests")
    def test_a_changed_lock_tests_every_package_and_an_unrelated_file_none(self) -> None:
        self.parts()
        self.change("mw/Cargo.lock", "# newer\n")
        self.assertEqual([part[2] for part in self.planned_parts("--reads-only")], ["", "", ""])
        self.base = self.head()
        self.change("docs/other.md")
        self.assertEqual(self.planned_parts("--reads-only"), [])
        self.assertEqual(self.planned_parts(), [])

    @_fork_case("RustWorkspacesTests")
    def test_a_package_built_from_another_ones_folder_owns_those_sources(self) -> None:
        # cmux-tui-lib's sources are in crates/cmux-tui/src: a change there tested the binaries, not the library.
        self.parts()
        self.write("mw/lib/Cargo.toml", '[package]\nname = "lib"\n\n[lib]\npath = "../r/src/main.rs"\n')
        self.write("mw/r/src/main.rs", "")
        self.write("mw/r/Cargo.toml", '[package]\nname = "r"\n\n[dependencies]\nlib = { path = "../lib" }\n')
        self.change("mw/Cargo.toml", '[package]\nname = "mw"\n\n[workspace]\nmembers = ["p", "q", "r", "t", "lib"]\n')
        for path, packages in (("mw/r/src/main.rs", "lib r"), ("mw/r/tests/t.rs", "r")):
            self.base = self.head()
            self.change(path)
            self.assertEqual({part[2] for part in self.planned_parts("--reads-only")}, {packages})

    @_fork_case("RustWorkspacesTests")
    def test_a_new_member_is_in_the_parts_without_an_entry(self) -> None:
        self.parts()
        self.write("mw/new/Cargo.toml", '[package]\nname = "new"\n')
        self.write("mw/new/src/lib.rs", "")
        self.change("mw/Cargo.toml", '[package]\nname = "mw"\n\n[workspace]\nmembers = ["p", "q", "r", "t", "new"]\n')
        self.base = self.head()
        self.change("mw/new/src/lib.rs")
        self.assertEqual({part[2] for part in self.planned_parts("--reads-only")}, {"new"})

    @_fork_case("RustWorkspacesTests")
    def test_a_package_that_walks_every_file_runs_after_the_merge_not_on_each_pull_request(self) -> None:
        # Five of cmux-tui's packages do: every one of 119 pull requests ran its tests, 58 without a file in it.
        self.parts()
        self.change("mw/t/tests/scan.rs", 'let all = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");\n')
        self.base = self.head()
        self.change("docs/other.md")
        self.assertEqual(self.planned_parts("--reads-only"), [])
        self.assertEqual({part[2] for part in self.planned_parts()}, {"t"})
        self.base = self.head()
        self.change("mw/r/src/lib.rs")
        self.assertNotIn("t", {name for part in self.planned_parts("--reads-only") for name in part[2].split()})
        self.assertEqual({part[2] for part in self.planned_parts()}, {""})

    @_fork_case("RustWorkspacesTests")
    def test_packages_another_workflow_tests_are_left_out_and_it_must_test_them(self) -> None:
        self.parts()
        listed = self.repo / ".github/rust-workspaces.toml"
        flow = ".github/workflows/other.yml"
        self.change(flow, "on:\n  push:\njobs:\n  t:\n    steps:\n      - run: cargo test -p q -p tt\n")
        entry = 'known_red = "mw/red.toml"\n'
        self.change(".github/rust-workspaces.toml", listed.read_text().replace(
            entry, entry + f'elsewhere = {{ workflow = "{flow}", packages = ["q"] }}\n'))
        self.assertEqual(self.script("check").returncode, 0)
        self.base = self.head()
        self.change("mw/p/src/lib.rs")
        self.assertEqual({part[2] for part in self.planned_parts("--reads-only")}, {"p t"})
        self.script("run", "mw", "--shard", "2/3", env={**self.env, "FAKE_NEXTEST": "1"})
        self.assertIn("nextest run --locked --workspace --exclude q --cargo-profile", self.calls()[0][1])
        self.change(".github/rust-workspaces.toml", listed.read_text().replace('["q"]', '["q", "t", "gone"]'))
        said = self.script("check").stdout
        self.assertIn(f"elsewhere names t, which {flow} does not test", said)
        self.assertIn("elsewhere names gone, which is no package of it", said)
        self.change(flow, "on:\n  workflow_dispatch:\n")
        self.assertIn("runs only when a person starts it", self.script("check").stdout)

    @_fork_case("RustWorkspacesTests")
    def test_a_part_runs_its_share_without_the_known_reds_and_the_first_checks_those(self) -> None:
        self.parts(self.RED)
        env = {**self.env, "FAKE_NEXTEST": "1", "FAKE_KNOWN_RED": "100"}
        share = ("nextest run --locked --workspace --cargo-profile fast-test --profile ci --partition hash:{}/3 "
                 "--no-tests=pass -E not ((package(=p) & test(=m::red)))")
        listed = ("nextest run --locked -p p --cargo-profile fast-test --profile ci --no-tests=fail "
                  "-E (package(=p) & test(=m::red))")
        result = self.script("run", "mw", "--shard", "2/3", env=env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [("mw", share.format(2))])
        self.log.unlink()
        result = self.script("run", "mw", "--shard", "1/3", env=env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [("mw", share.format(1)), ("mw", "test --locked --workspace --profile fast-test --doc"),
                                        ("mw", listed)])

    @_fork_case("RustWorkspacesTests")
    def test_a_known_red_that_passes_again_or_is_gone_fails_the_first_part(self) -> None:
        self.parts(self.RED)
        for code, says, runs in (("0", "passes again, 3 times in a row: take it off the list (o)", 3),
                                 ("4", "does not exist any more", 1), ("101", "gave no verdict", 1)):
            with self.subTest(code=code):
                self.log.unlink(missing_ok=True)
                result = self.script("run", "mw", "--shard", "1/3",
                                     env={**self.env, "FAKE_NEXTEST": "1", "FAKE_KNOWN_RED": code})
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(says, result.stdout)
                self.assertEqual(sum("--no-tests=fail" in args for _, args in self.calls()), runs)

    @_fork_case("RustWorkspacesTests")
    def test_a_part_without_nextest_is_red(self) -> None:
        self.parts()
        result = self.script("run", "mw", "--shard", "1/3")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [])

    @_fork_case("RustWorkspacesTests")
    def test_the_known_reds_only_get_fewer_and_each_says_why_and_who(self) -> None:
        self.parts(self.RED)
        self.change("mw/red.toml", self.RED + self.RED.replace("m::red", "m::other"))
        result = self.script("check", "--base", self.base)
        self.assertEqual(result.returncode, 1)
        self.assertIn("mw/red.toml: m::other is new on the list, which only gets shorter", result.stdout)
        self.change("mw/red.toml", self.RED.replace('owner = "o"', 'owner = ""'))
        self.assertIn("mw/red.toml: m::red needs owner", self.script("check").stdout)
        self.change("mw/red.toml", "")
        self.assertEqual(self.script("check", "--base", self.base).returncode, 0)

    @_fork_case("RustWorkspacesTests")
    def test_run_is_locked_when_the_workspace_tracks_a_lockfile(self) -> None:
        result = self.script("run", "ws/crates/own")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ("own", "clippy --locked --workspace --all-targets -- -D warnings"),
            ("own", "test --locked --workspace"),
        ])

    @_fork_case("RustWorkspacesTests")
    def test_a_clippy_red_still_runs_the_tests_and_fails(self) -> None:
        result = self.script("run", "solo", env={**self.env, "FAIL_SUBCOMMAND": "clippy"})
        self.assertEqual(result.returncode, 1)
        self.assertEqual([args.split()[0] for _, args in self.calls()], ["clippy", "test"])
        self.assertIn("::error title=solo clippy::", result.stdout)
        self.assertIn("solo: red (clippy)", result.stdout)

    @_fork_case("RustWorkspacesTests")
    def test_a_stale_lock_is_named_as_the_cause_and_an_ordinary_red_is_not(self) -> None:
        stale = self.script("run", "ws/crates/own", env={**self.env, "FAIL_SUBCOMMAND": "clippy", "STALE_LOCK": "1"})
        self.assertEqual(stale.returncode, 1)
        self.assertIn("--locked was passed", stale.stderr)  # cargo's own line still reaches the log
        said = stale.stdout + stale.stderr
        self.assertIn("stale Cargo.lock: ws/crates/own/Cargo.lock does not match its manifests on this ref", said)
        self.assertIn("scripts/cmux-next/cargo-locks.py fix", said)
        self.assertIn("::error title=ws/crates/own clippy::a stale Cargo.lock in ws/crates/own", stale.stdout)
        self.assertNotIn("` failed in ws/crates/own", stale.stdout)
        self.assertEqual([args.split()[0] for _, args in self.calls()], ["clippy", "test"])
        red = self.script("run", "ws/crates/own", env={**self.env, "FAIL_SUBCOMMAND": "clippy"})
        self.assertEqual(red.returncode, 1)
        self.assertIn("` failed in ws/crates/own", red.stdout)
        self.assertNotIn("stale Cargo.lock", red.stdout + red.stderr)

    @_fork_case("RustWorkspacesTests")
    def test_run_refuses_a_root_that_is_not_a_run_entry(self) -> None:
        result = self.script("run", "ws")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])


class ShortTmpdirTests(unittest.TestCase):
    """/tmp on a shared pool VM vanished for a moment under a neighbour's cleanup: mkdtemp raised
    FileNotFoundError and the run crashed with a Traceback (the 11-26/27 false reds)."""

    def load(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("rust_workspaces_under_test", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_a_scratch_directory_that_cannot_be_made_at_first_is_retried(self) -> None:
        from unittest import mock
        module = self.load()
        real, calls = tempfile.mkdtemp, []

        def flaky(*args, **kwargs):
            calls.append(kwargs.get("dir"))
            if len(calls) <= 2:
                raise FileNotFoundError(2, "No such file or directory", "/tmp/rw.x")
            return real(*args, **kwargs)

        with mock.patch.object(module.tempfile, "mkdtemp", flaky), mock.patch.object(module.time, "sleep"):
            with module.short_tmpdir() as path:
                self.assertTrue(Path(path).is_dir())
                self.assertEqual(calls[:2], ["/tmp", "/dev/shm"])
        self.assertFalse(Path(path).exists())


class LockCheckGateTests(unittest.TestCase):
    """cmux#67155 bumped cmux-rd-host to 0.2.11 without cmux-tui/Cargo.lock and passed: the lock check was gated on
    the tier, which the post-merge tier (RFD 0013) makes none on a pull request. feat-cmux-next and every base merge
    (cmux#64369) went red under --locked. The check is gated on the diff (a manifest or lock changed) alone."""

    WORKFLOW = Path(__file__).resolve().parents[1] / "workflows" / "rust-workspaces.yml"

    def steps(self) -> dict[str, str]:
        found, name = {}, None
        for line in self.WORKFLOW.read_text().splitlines():
            stripped = line.strip()
            if stripped.startswith("- name:"):
                name = stripped[len("- name:"):].strip()
            elif name and stripped.startswith("if:"):
                found[name] = stripped[len("if:"):].strip()
                name = None
        return found

    def test_the_lock_check_runs_on_every_manifest_change_whatever_the_tier(self) -> None:
        steps = self.steps()
        for name in ("Set up pinned Rust (lock check)", "Every Cargo.lock matches its manifests"):
            self.assertIn(name, steps, f"{name}: step or its if: is gone")
            self.assertIn("steps.diff.outputs.locks", steps[name], name)
            self.assertNotIn("steps.tier", steps[name], f"{name}: a tier of none must not skip the lock check")

    def test_a_change_to_this_workflow_runs_these_tests(self) -> None:
        self.assertIn(r"workflows/rust-workspaces\.yml", self.WORKFLOW.read_text())


_FORK_CLASSES["RustWorkspacesTests"] = RustWorkspacesTests


if __name__ == "__main__":
    unittest.main()
