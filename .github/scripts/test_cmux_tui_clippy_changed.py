#!/usr/bin/env python3
"""Behavior tests for the changed-package cmux-tui clippy check.

PR CI never ran cmux-tui.yml (dispatch only), so #23163 and #23372 landed clippy
reds in cmux-tui/crates/cmux-tui/tests/ and broke base clippy. cmux-tui-clippy-changed.py
runs `cargo clippy --all-targets --cap-lints warn` on each workspace package a change
touches and on the members depending on it, and fails only on compile errors (a lint is a
`::warning` annotation, never a red); these tests drive it on a scratch
repository with a fake cargo that answers `cargo metadata` from the test's
workspace and records its other calls. With --panic-ratchet it runs the panic
ratchet on the same packages (only cmux-tui.yml ran it, so #27935 landed two
acpmux indexing_slicing hits); a fake ratchet records how it is called.
"""

from __future__ import annotations

import importlib.util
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


SCRIPT = Path(__file__).with_name("cmux-tui-clippy-changed.py")
RATCHET = Path(__file__).resolve().parents[2] / "scripts/cmux-next/rust_panic_ratchet.py"
_SPEC = importlib.util.spec_from_file_location("cmux_tui_clippy_changed", SCRIPT)
assert _SPEC and _SPEC.loader
MODULE = importlib.util.module_from_spec(_SPEC)
sys.modules[_SPEC.name] = MODULE
_SPEC.loader.exec_module(MODULE)
# The head run's artifact for pkg-a, with the features cargo unified for it across the selection.
PKG_A_ARTIFACTS = json.dumps({"reason": "compiler-artifact", "package_id": "path+file:///w/cmux-tui/crates/a#pkg-a@0.1.0",
                              "target": {"name": "pkg_a", "kind": ["lib"]}, "features": ["extra", "default"]})
FAKE_CARGO = """#!/usr/bin/env bash
if [[ "$1" == metadata ]]; then
  [[ -n "${METADATA_FAILS:-}" ]] && { echo "error: failed to parse manifest" >&2; exit 101; }
  if [[ " $* " == *" --locked "* ]]; then
    printf 'metadata --locked\\n' >> "$METADATA_LOG"
    [[ -n "${STALE_LOCK:-}" ]] && { echo "error: cannot update the lock file $PWD/Cargo.lock because --locked was passed to prevent this" >&2; exit 101; }
    exit 0
  fi
  cat "$CARGO_METADATA"
  exit
fi
printf '%s\\n' "$*" >> "$CARGO_LOG"
[[ -n "${SHARD_LOG:-}" ]] && printf '%s\\n' "${ACPMUX_TEST_SHARD:-unset}" >> "$SHARD_LOG"
if [[ -n "${STALE_LOCK:-}" ]]; then
  case "$STALE_LOCK" in
    create) echo "error: cannot create the lock file $PWD/Cargo.lock because --locked was passed to prevent this" >&2 ;;
    needs) echo "error: the lock file $PWD/Cargo.lock needs to be updated but --locked was passed to prevent this" >&2 ;;
    *) echo "error: cannot update the lock file $PWD/Cargo.lock because --locked was passed to prevent this" >&2 ;;
  esac
  exit 101
fi
[[ -n "${HEAD_LOG:-}" ]] && git rev-parse HEAD >> "$HEAD_LOG"
# The PR autofix's repair: `clippy --fix` rewrites FIX_FILE (a path from the repository root) and, when
# FIXABLE is set, the lint passes afterwards; `fmt` changes nothing.
if [[ "$1" == fmt ]]; then exit 0; fi
if [[ " $* " == *" --fix "* ]]; then
  [[ -n "${FIX_FILE:-}" ]] && echo "// fixed" >> "$(git rev-parse --show-toplevel)/$FIX_FILE"
  [[ -n "${FIX_OUTSIDE:-}" ]] && echo "// fixed" >> "$(git rev-parse --show-toplevel)/$FIX_OUTSIDE"
  exit 0
fi
if [[ -n "${FIXABLE:-}" && -n "${FIX_FILE:-}" ]] && grep -q '// fixed' "$(git rev-parse --show-toplevel)/$FIX_FILE"; then
  exit 0
fi
# A clippy lint as cargo --message-format=json prints it: a warning (capped), or an error that cargo stopped on.
lint_json() {
  printf '{"reason":"compiler-message","message":{"level":"%s","code":{"code":"clippy::needless_return"},"message":"unneeded `return` statement","rendered":"%s: unneeded `return` statement\\\\n  --> crates/a/src/lib.rs:3:5\\\\n","spans":[{"is_primary":true,"file_name":"crates/a/src/lib.rs","line_start":3,"column_start":5}]}}\\n' "$1" "$1"
}
summary_json() {
  printf '{"reason":"compiler-message","message":{"level":"error","code":null,"message":"aborting due to 1 previous error","rendered":"error: aborting due to 1 previous error\\\\n","spans":[]}}\\n'
}
# A ratchet lint (on in the clippy run only to share the ratchet's fingerprint) and the same code as an error.
ratchet_json() {
  printf '{"reason":"compiler-message","message":{"level":"%s","code":{"code":"clippy::unwrap_used"},"message":"used `unwrap()` on a `Result` value","rendered":"%s: used `unwrap()` on a `Result` value\\\\n  --> crates/a/src/lib.rs:7:9\\\\n","spans":[{"is_primary":true,"file_name":"crates/a/src/lib.rs","line_start":7,"column_start":9}]}}\\n' "$1" "$1"
}
case "${CLIPPY_JSON:-}" in
  killed)
    echo 'error: could not compile `pkg-b` (lib test); 1 warning emitted' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name pkg_b' (signal: 9, SIGKILL: kill)" >&2
    exit 101 ;;
  killed-acpmux)
    if [[ -z "${ACPMUX_TEST_SHARD:-}" ]]; then
      [[ -n "${ACPMUX_ARTIFACT:-}" ]] && printf '%s\\n' "$ACPMUX_ARTIFACT"
      echo 'error: could not compile `acpmux` (lib test); 1 warning emitted' >&2
      echo "Caused by:" >&2
      echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 9, SIGKILL: kill)" >&2
      exit 101
    fi
    if [[ "${ACPMUX_TEST_SHARD}" == "${SHARD_COMPILE_FAIL:-}" ]]; then
      printf '{"reason":"compiler-message","message":{"level":"error","code":{"code":"E0425"},"message":"cannot find value `x` in this scope","rendered":"error[E0425]: cannot find value `x` in this scope\\\\n  --> crates/acpmux/src/lib.rs:1:9\\\\n","spans":[{"is_primary":true,"file_name":"crates/acpmux/src/lib.rs","line_start":1,"column_start":9}]}}\\n'
      summary_json; echo '{"reason":"build-finished","success":false}'; exit 101
    fi
    if [[ "${ACPMUX_TEST_SHARD}" == "${SHARD_KILLED:-}" ]]; then
      echo 'error: could not compile `acpmux` (lib test)' >&2
      echo "Caused by:" >&2
      echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 9, SIGKILL: kill)" >&2
      exit 101
    fi
    if [[ "${ACPMUX_TEST_SHARD}" == "${SHARD_LINT:-}" ]]; then
      printf '{"reason":"compiler-message","message":{"level":"warning","code":{"code":"clippy::needless_return"},"message":"unneeded `return` statement","rendered":"warning: unneeded `return` statement\\\\n  --> crates/acpmux/src/lib.rs:1:1\\\\n","spans":[{"is_primary":true,"file_name":"crates/acpmux/src/lib.rs","line_start":1,"column_start":1}]}}\\n'
    fi
    echo '{"reason":"build-finished","success":true}'; exit 0 ;;
  killed-acpmux-and-other)
    echo 'error: could not compile `acpmux` (lib test)' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 9, SIGKILL: kill)" >&2
    echo 'error: could not compile `pkg-b` (lib test)' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name pkg_b' (signal: 9, SIGKILL: kill)" >&2
    exit 101 ;;
  killed-acpmux-and-unmatched)
    echo 'error: could not compile `acpmux` (lib test)' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 9, SIGKILL: kill)" >&2
    echo "noise 1" >&2; echo "noise 2" >&2; echo "noise 3" >&2; echo "noise 4" >&2; echo "noise 5" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name other' (signal: 9, SIGKILL: kill)" >&2
    exit 101 ;;
  killed-acpmux-and-other-failed)
    echo 'error: could not compile `acpmux` (lib test)' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 9, SIGKILL: kill)" >&2
    echo 'sccache: wrapper error on pkg-b' >&2
    echo 'error: could not compile `pkg-b` (lib)' >&2
    exit 101 ;;
  killed-acpmux-sigsegv)
    echo 'error: could not compile `acpmux` (lib test)' >&2
    echo "Caused by:" >&2
    echo "  process didn't exit successfully: 'clippy-driver rustc --crate-name acpmux' (signal: 11, SIGSEGV: invalid memory reference)" >&2
    exit 101 ;;
  ratchet) ratchet_json warning; lint_json warning; echo '{"reason":"build-finished","success":true}'; exit 0 ;;
  warn) lint_json warning; lint_json warning; echo '{"reason":"build-finished","success":true}'; exit 0 ;;
  orphan)
    printf '{"reason":"compiler-message","message":{"level":"warning","code":{"code":"unused_imports"},"message":"unused import: `inner::in_dev_bundle`","rendered":"warning: unused import: `inner::in_dev_bundle`\\\\n  --> crates/a/src/lib.rs:1:9\\\\n","spans":[{"is_primary":true,"file_name":"crates/a/src/lib.rs","line_start":1,"column_start":9}]}}\\n'
    echo '{"reason":"build-finished","success":true}'; exit 0 ;;
  build-script) lint_json error; echo "error: failed to run custom build command for pkg-a v0.1.0" >&2; exit 101 ;;
  deny) lint_json error; summary_json; echo "error: could not compile pkg-a (lib) due to 1 previous error" >&2; echo '{"reason":"build-finished","success":false}'; exit 101 ;;
  compile)
    lint_json warning
    printf '{"reason":"compiler-message","message":{"level":"error","code":{"code":"E0425"},"message":"cannot find value `x` in this scope","rendered":"error[E0425]: cannot find value `x` in this scope\\\\n  --> crates/a/src/lib.rs:1:9\\\\n","spans":[{"is_primary":true,"file_name":"crates/a/src/lib.rs","line_start":1,"column_start":9}]}}\\n'
    summary_json; echo '{"reason":"build-finished","success":false}'; exit 101 ;;
esac
for arg in "$@"; do
  if [[ "$arg" == "${FAIL_PACKAGE:-none}" ]]; then
    echo "error[E0425]: cannot find value x in this scope"
    [[ -n "${FAIL_FILE:-}" ]] && echo "   --> ${FAIL_FILE}:12:5" >&2
    exit 101
  fi
  if [[ "$arg" == --message-format=json ]]; then
    [[ -n "${ARTIFACTS:-}" ]] && printf '%s\\n' "$ARTIFACTS"
    echo '{"reason":"build-finished","success":true}'
  fi
done
"""
# The repository's own ratchet answers --flags and records every other call.
FAKE_RATCHET = """import os, sys
if sys.argv[1:] == ["--flags"]:
    print("-W clippy::unwrap_used -W clippy::indexing_slicing")
    sys.exit(0)
with open(os.environ["RATCHET_LOG"], "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\\n")
if "--untouched-is-base" in sys.argv and "--base-clippy-json" not in sys.argv:
    sys.stdout.write(os.environ.get("RATCHET_UNTOUCHED_OUT", ""))
    sys.exit(int(os.environ.get("RATCHET_UNTOUCHED_RC", os.environ.get("RATCHET_RC", "0"))))
sys.exit(int(os.environ.get("RATCHET_RC", "0")))
"""


# After `--` the clippy run passes the ratchet's flags and cap exactly as the ratchet's run does, so the
# ratchet's lib and bin units are fresh in the shared target (clippy keeps its arguments in each unit's fingerprint).
def lock(serde: str = "1.0.1", itoa: str = "1.0.0", version: int = 4, b_deps: tuple = ("serde",)) -> str:
    """The scratch workspace's Cargo.lock: pkg-b uses serde, which uses itoa; pkg-c uses pkg-a; pkg-d uses pkg-c."""
    registry = '"registry+https://github.com/rust-lang/crates.io-index"'
    deps = {"cmux-root": [], "pkg-a": [], "pkg-b": list(b_deps), "pkg-c": ["pkg-a"], "pkg-d": ["pkg-c"]}
    out = [f"version = {version}\n"]
    for name, uses in deps.items():
        out.append(f'\n[[package]]\nname = "{name}"\nversion = "0.1.0"\n'
                   + (f"dependencies = [{', '.join(repr(u).replace(chr(39), chr(34)) for u in uses)}]\n" if uses else ""))
    out.append(f'\n[[package]]\nname = "serde"\nversion = "{serde}"\nsource = {registry}\nchecksum = "s{serde}"\n'
               f'dependencies = ["itoa"]\n')
    out.append(f'\n[[package]]\nname = "itoa"\nversion = "{itoa}"\nsource = {registry}\nchecksum = "i{itoa}"\n')
    return "".join(out)


MANIFEST = ('[package]\nname = "cmux-root"\n\n[workspace]\nmembers = ["crates/a", "crates/b", "crates/c", "crates/d"]\n'
            'exclude = ["crates/ffi"]\n\n[workspace.dependencies]\nserde = "1"\n\n[workspace.lints.clippy]\nall = "warn"\n'
            '\n[profile.dev]\nopt-level = 1\n\n[profile.release]\nlto = true\n')


SHARED = ["--", "-W", "clippy::unwrap_used", "-W", "clippy::indexing_slicing", "--cap-lints", "warn"]
LINT = ["--all-targets", "--message-format=json", *SHARED]
PANIC = ["--message-format=json", *SHARED]
# A dependent the change does not touch: its production code and examples, not its tests or benches (split_targets).
DEPENDENT = ["--lib", "--bins", "--examples", "--message-format=json", *SHARED]
# Changed members' test and bench targets, run after the unified production pass in split_targets.
OWN_TESTS = ["--tests", "--benches", "--message-format=json", *SHARED]


_FORK_CLASSES = {}
_FORK_METHODS = {}
_FORK_RESULTS = {}
_FORK_STARTED = set()


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.setdefault(cls_name, []).append((cls_name, fn.__name__))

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


def _ensure_fork_pool(cls_name):
    methods = _FORK_METHODS.get(cls_name)
    if cls_name in _FORK_STARTED or not methods or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(methods), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED.add(cls_name)
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, methods)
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


class ClippyChangedTests(unittest.TestCase):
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

        # The workspace root is a package too, as in the real tree.
        write("cmux-tui/Cargo.toml", '[package]\nname = "cmux-root"\n\n[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/ffi"]\n')
        write("cmux-tui/Cargo.lock", lock())
        write("cmux-tui/src/main.rs", "fn main() {}\n")
        write("cmux-tui/crates/a/Cargo.toml", '[package]\nname = "pkg-a"\n')
        write("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n")
        write("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t() {}\n")
        write("cmux-tui/crates/b/Cargo.toml", '[package]\nname = "pkg-b"\n')
        write("cmux-tui/crates/b/src/lib.rs", "pub fn b() {}\n")
        # pkg-c uses pkg-a in its tests only, and pkg-d uses pkg-c.
        write("cmux-tui/crates/c/Cargo.toml", '[package]\nname = "pkg-c"\n')
        write("cmux-tui/crates/c/src/lib.rs", "pub fn c() {}\n")
        write("cmux-tui/crates/d/Cargo.toml", '[package]\nname = "pkg-d"\n')
        write("cmux-tui/crates/d/src/lib.rs", "pub fn d() {}\n")
        # Its own workspace, outside the cmux-tui workspace members.
        write("cmux-tui/crates/ffi/Cargo.toml", '[package]\nname = "ffi"\n\n[workspace]\n')
        write("cmux-tui/crates/ffi/src/lib.rs", "pub fn f() {}\n")
        write("cmux-tui/vendor/up/Cargo.toml", '[package]\nname = "up"\n')
        write("cmux-tui/vendor/up/src/lib.rs", "pub fn u() {}\n")
        write("README.md", "readme\n")
        write("scripts/cmux-next/rust_panic_ratchet.py", FAKE_RATCHET)
        write("scripts/cmux-next/rust-panic-baseline.json", "{}\n")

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
        cargo = cls._bin_dir / "cargo"
        cargo.write_text(FAKE_CARGO)
        cargo.chmod(0o755)
        if cls is ClippyChangedTests:
            _ensure_fork_pool("ClippyChangedTests")

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        shutil.copytree(self._template_repo, self.repo)
        self.base = self._base
        self.log = self.tmp / "cargo.log"
        self.metadata = self.tmp / "metadata.json"
        self.members = {"": "cmux-root", "crates/a": "pkg-a", "crates/b": "pkg-b", "crates/c": "pkg-c", "crates/d": "pkg-d"}
        self.uses = {"pkg-c": [("crates/a", "dev")], "pkg-d": [("crates/c", None)], "cmux-root": [("vendor/up", None)]}
        # The root package is a binary only; the crates are libraries.
        self.kinds = {"cmux-root": ["bin"]}
        self.ratchet_log = self.tmp / "ratchet.log"
        self.env = {**os.environ, "PATH": f"{self._bin_dir}:{os.environ['PATH']}", "CARGO_LOG": str(self.log),
                    "CARGO_METADATA": str(self.metadata), "RATCHET_LOG": str(self.ratchet_log),
                    "METADATA_LOG": str(self.tmp / "metadata-locked.log")}
        self.env.pop("CARGO_TARGET_DIR", None)

    def write_metadata(self) -> None:
        """`cargo metadata --no-deps` for the members and path dependencies the test declares."""
        root = self.repo / "cmux-tui"
        packages = [{
            "id": f"path+file://{root / path}#{name}",
            "name": name,
            "manifest_path": str(root / path / "Cargo.toml"),
            # Each also uses a registry crate, which has no path.
            "dependencies": [{"name": dep, "kind": kind, "path": str(root / dep)} for dep, kind in self.uses.get(name, [])]
            + [{"name": "serde", "kind": None, "source": "registry+https://github.com/rust-lang/crates.io-index"}],
            "targets": [{"name": name, "kind": [kind]} for kind in self.kinds.get(name, ["lib"])],
        } for path, name in self.members.items()]
        self.metadata.write_text(json.dumps({"packages": packages, "workspace_members": [p["id"] for p in packages]}))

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

    def change(self, path: str, text: str = "pub fn changed() {}\n") -> None:
        self.write(path, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "change")

    def run_check(self, *args: str, fail: str | None = None, env_extra: dict | None = None) -> subprocess.CompletedProcess[str]:
        self.write_metadata()
        env = {**self.env, **(env_extra or {})}
        if fail:
            env["FAIL_PACKAGE"] = fail
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--repo", str(self.repo), *args],
            env=env, capture_output=True, text=True,
        )

    def calls(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [line.split() for line in self.log.read_text().splitlines()]

    def ratchet_calls(self) -> list[list[str]]:
        if not self.ratchet_log.exists():
            return []
        return [line.split() for line in self.ratchet_log.read_text().splitlines()]

    def judged(self, out: Path) -> list[str]:
        """The arguments the wrapper passes the ratchet for the clippy JSON at OUT (cargo's stderr beside it)."""
        return ["--repo", str(self.repo.resolve()), "--clippy-json", str(out), "--cargo-log", f"{out}.stderr"]

    def run_ratchet(self, *args: str, rc: int = 0) -> tuple[subprocess.CompletedProcess[str], Path]:
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check(*args, "--panic-ratchet", str(out), env_extra={"RATCHET_RC": str(rc)})
        return result, out

    def head(self) -> str:
        return self.git("rev-parse", "HEAD").strip()

    @_fork_case("ClippyChangedTests")
    def test_autofixed_ok_passes_a_red_the_autofix_repairs_and_leaves_the_tree_clean(self) -> None:
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_FILE": "cmux-tui/crates/b/src/lib.rs", "FIXABLE": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("(autofixed)", result.stdout)
        self.assertIn(["clippy", "--fix", "--allow-dirty", "--allow-staged", "--locked", "--all-targets", "-p", "pkg-b"],
                      self.calls())
        self.assertEqual(self.git("status", "--porcelain"), "")

    @_fork_case("ClippyChangedTests")
    def test_autofixed_ok_still_fails_a_red_the_fix_leaves(self) -> None:
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_FILE": "cmux-tui/crates/b/src/lib.rs"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("this change's to fix", result.stdout)
        self.assertEqual(self.git("status", "--porcelain"), "")

    @_fork_case("ClippyChangedTests")
    def test_autofixed_ok_does_not_count_a_fix_outside_the_change(self) -> None:
        # Only a file the change does not own would be fixed: the push leaves it, so the red stays.
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_OUTSIDE": "cmux-tui/crates/a/src/lib.rs", "FIXABLE": "1"})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.git("status", "--porcelain"), "")

    @_fork_case("ClippyChangedTests")
    def test_a_killed_compiler_fails_fast_without_the_autofix(self) -> None:
        # 141020758253: clippy-driver was SIGKILLed (out of memory); the autofix's `clippy --fix` then rebuilt
        # every unit until the 40-min cap cancelled the job with no verdict and no cache save.
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(),
                                env_extra={"CLIPPY_JSON": "killed", "FIX_FILE": "cmux-tui/crates/b/src/lib.rs",
                                           "FIXABLE": "1"})
        self.assertEqual(result.returncode, 137)
        self.assertIn("killed (SIGKILL) on pkg-b (lib test)", result.stdout)
        self.assertFalse(any("--fix" in call for call in self.calls()))

    def add_acpmux_and_hack(self) -> None:
        self.write("cmux-tui/crates/acpmux/Cargo.toml", '[package]\nname = "acpmux"\n')
        self.write("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() {}\n")
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "acpmux and hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/acpmux"] = "acpmux"
        self.members["crates/hack"] = "cmux-workspace-hack"

    @_fork_case("ClippyChangedTests")
    def test_killed_acpmux_lib_test_at_j1_recovers_by_sharding(self) -> None:
        # When unsharded `acpmux (lib test)` is SIGKILLed even at -j1, retry its lib-test target one
        # ACPMUX_TEST_SHARD at a time while keeping cmux-workspace-hack in the resolve so deps stay Fresh.
        self.add_acpmux_and_hack()
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        shard_log = self.tmp / "shards.log"
        self.change("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() { return; }\n")
        result = self.run_check(
            "--base", self.base, "--lints-on-changed-lines",
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1",
                       "CARGO_TARGET_DIR": str(target), "SHARD_LOG": str(shard_log)},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(shard_log.read_text().splitlines(), ["unset", "hub", "server", "cli", "rest"])
        shard_calls = self.calls()[1:]
        want_shard_call = ["clippy", "--locked", "--keep-going", "-p", "acpmux", "-p", "cmux-workspace-hack",
                           "--lib", "--profile", "test", "--message-format=json", *SHARED]
        self.assertEqual(shard_calls, [want_shard_call] * 4)

        # A changed-line lint emitted inside a sharded recovery pass still fails --lints-on-changed-lines.
        self.log.unlink()
        shard_log.unlink()
        result = self.run_check(
            "--base", self.base, "--lints-on-changed-lines",
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1",
                       "SHARD_LINT": "cli", "SHARD_LOG": str(shard_log)},
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("clippy%3A%3Aneedless_return (a line this change adds)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_killed_acpmux_lib_test_shard_compile_error_or_kill_still_fails(self) -> None:
        self.add_acpmux_and_hack()
        self.change("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() { let _ = 1; }\n")
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1", "SHARD_COMPILE_FAIL": "server"},
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("clippy found compile errors", result.stdout)

        self.log.unlink()
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1", "SHARD_KILLED": "hub"},
        )
        self.assertEqual(result.returncode, 137)
        self.assertIn("killed (SIGKILL) on acpmux (lib test)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_killed_acpmux_lib_test_only_shards_at_j1_and_only_when_sole_killed_unit(self) -> None:
        self.add_acpmux_and_hack()
        self.change("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() { let _ = 2; }\n")
        # Above -j1, fail fast so the caller's -j1 retry tries unsharded first (keeping the panic ratchet Fresh).
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "2"},
        )
        self.assertEqual(result.returncode, 137)
        self.assertIn("killed (SIGKILL) on acpmux (lib test)", result.stdout)
        self.assertEqual(len(self.calls()), 1)

        # If another unit was also killed at -j1, do not mask that failure with acpmux sharding.
        self.log.unlink()
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux-and-other", "CARGO_BUILD_JOBS": "1"},
        )
        self.assertEqual(result.returncode, 137)
        self.assertIn("pkg-b (lib test)", result.stdout)
        self.assertEqual(len(self.calls()), 1)

        # Unmatched second kill, other `could not compile` failure, or non-SIGKILL (SIGSEGV) all fail closed.
        for mode in ("killed-acpmux-and-unmatched", "killed-acpmux-and-other-failed", "killed-acpmux-sigsegv"):
            with self.subTest(mode=mode):
                self.log.unlink()
                result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": mode, "CARGO_BUILD_JOBS": "1"})
                self.assertEqual(result.returncode, 137)
                self.assertEqual(len(self.calls()), 1)

    @_fork_case("ClippyChangedTests")
    def test_killed_acpmux_shard_forwards_unified_features_and_fails_closed_without_them(self) -> None:
        self.add_acpmux_and_hack()
        self.uses["pkg-c"] = [("crates/acpmux", None)]
        self.change("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() { let _ = 3; }\n")
        # Multi-package run without an acpmux compiler-artifact: fail closed instead of dropping dependent features.
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1"})
        self.assertEqual(result.returncode, 137)
        self.assertEqual(len(self.calls()), 1)

        # With acpmux's compiler-artifact recording hub-carrier and test-support, forward them to every shard.
        self.log.unlink()
        artifact = json.dumps({
            "reason": "compiler-artifact",
            "package_id": "path+file:///w/cmux-tui/crates/acpmux#acpmux@1.0.0",
            "target": {"name": "acpmux", "kind": ["lib"]},
            "features": ["build-id", "default", "hub-carrier", "test-support"],
        })
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1", "ACPMUX_ARTIFACT": artifact},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        want_shard = ["clippy", "--locked", "--keep-going", "-p", "acpmux",
                      "--features", "acpmux/build-id,acpmux/hub-carrier,acpmux/test-support",
                      "--lib", "--profile", "test", "--message-format=json", *SHARED]
        self.assertEqual(self.calls()[1:], [want_shard] * 4)

    @_fork_case("ClippyChangedTests")
    def test_confirmed_compile_error_with_later_kill_exits_1_not_137(self) -> None:
        # Shard `hub` hits a real compile error, then shard `server` is SIGKILLed: confirmed compile error must
        # report exit 1 (red verdict), never 137 (runner fault).
        self.add_acpmux_and_hack()
        self.change("cmux-tui/crates/acpmux/src/lib.rs", "pub fn a() { let _ = 4; }\n")
        result = self.run_check(
            "--base", self.base,
            env_extra={"CLIPPY_JSON": "killed-acpmux", "CARGO_BUILD_JOBS": "1",
                       "SHARD_COMPILE_FAIL": "hub", "SHARD_KILLED": "server"},
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("clippy found compile errors", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_panic_ratchet_killed_compiler_exits_137(self) -> None:
        self.change("cmux-tui/crates/b/src/lib.rs")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra={"CLIPPY_JSON": "killed"})
        self.assertEqual(result.returncode, 137)
        self.assertIn("the compiler was killed (SIGKILL)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_acpmux_lib_test_command_rejects_inverted_arg_order(self) -> None:
        self.assertIsNone(MODULE.acpmux_lib_test_command(["cargo", "clippy", "--all-targets", "-p", "acpmux"], False))

    @_fork_case("ClippyChangedTests")
    def test_acpmux_shard_features_ignores_non_artifact_json_and_ratchet_scope_respects_keep(self) -> None:
        # A compiler-message mentioning "compiler-artifact" in rendered text must not fool feature extraction.
        fake_msg = json.dumps({
            "reason": "compiler-message",
            "package_id": "path+file:///w/cmux-tui/crates/acpmux#acpmux@1.0.0",
            "message": {"rendered": 'note: "compiler-artifact"'},
        })
        self.assertIsNone(MODULE.acpmux_shard_features(["cargo", "clippy", "-p", "acpmux", "-p", "pkg-c"], [fake_msg]))

        # CMUX_CLIPPY_SEED_MARKER_KEEP=1 keeps .cmux-clippy-workspace-scope alive across a -j1 ratchet retry.
        target = self.tmp / "keep-scope-target"
        target.mkdir()
        scope_file = target / MODULE.SEED_SCOPE
        scope_file.write_text("hack\n")
        old_target = os.environ.get("CARGO_TARGET_DIR")
        old_keep = os.environ.get("CMUX_CLIPPY_SEED_MARKER_KEEP")
        os.environ["CARGO_TARGET_DIR"] = str(target)
        os.environ["CMUX_CLIPPY_SEED_MARKER_KEEP"] = "1"
        try:
            self.assertEqual(MODULE.ratchet_scope(["-p", "pkg-a"], []), ["-p", "pkg-a", "-p", MODULE.HACK])
            self.assertTrue(scope_file.is_file())
            os.environ.pop("CMUX_CLIPPY_SEED_MARKER_KEEP", None)
            self.assertEqual(MODULE.ratchet_scope(["-p", "pkg-a"], []), ["-p", "pkg-a", "-p", MODULE.HACK])
            self.assertFalse(scope_file.is_file())
        finally:
            os.environ.pop("CARGO_TARGET_DIR", None) if old_target is None else os.environ.__setitem__("CARGO_TARGET_DIR", old_target)
            os.environ.pop("CMUX_CLIPPY_SEED_MARKER_KEEP", None) if old_keep is None else os.environ.__setitem__("CMUX_CLIPPY_SEED_MARKER_KEEP", old_keep)

    @_fork_case("ClippyChangedTests")
    def test_the_autofix_is_not_tried_past_the_job_budget(self) -> None:
        self.change("cmux-tui/crates/b/src/lib.rs")
        started = int(__import__("time").time()) - 35 * 60  # 5 of the job's 40 min left: less than the reserve
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_FILE": "cmux-tui/crates/b/src/lib.rs", "FIXABLE": "1",
                                           "CLIPPY_JOB_STARTED": str(started), "CLIPPY_JOB_MINUTES": "40"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("the autofix was not tried", result.stdout)
        self.assertFalse(any("--fix" in call for call in self.calls()))

    @_fork_case("ClippyChangedTests")
    def test_the_autofix_is_tried_inside_the_job_budget(self) -> None:
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_FILE": "cmux-tui/crates/b/src/lib.rs", "FIXABLE": "1",
                                           "CLIPPY_JOB_STARTED": str(int(__import__("time").time())),
                                           "CLIPPY_JOB_MINUTES": "40"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("(autofixed)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_autofix_fits_weighs_the_rebuild_against_the_time_left(self) -> None:
        env = {"CLIPPY_JOB_STARTED": "1000", "CLIPPY_JOB_MINUTES": "40"}
        old = {key: os.environ.get(key) for key in env}
        os.environ.update(env)
        try:
            # 141020758253: lint done 16.5 min in, after a 15.5-min run: 23.5 min left, ~33 min needed.
            self.assertFalse(MODULE.autofix_fits(15.5 * 60, now=1000 + 16.5 * 60))
            self.assertTrue(MODULE.autofix_fits(2 * 60, now=1000 + 5 * 60))
            # Without the budget (a local run) it always fits. The clippy job itself sets both, so clear them here.
            for key in env:
                os.environ.pop(key)
            self.assertTrue(MODULE.autofix_fits(10 ** 6))
        finally:
            for key, value in old.items():
                os.environ.pop(key, None) if value is None else os.environ.__setitem__(key, value)

    @_fork_case("ClippyChangedTests")
    def test_autofixed_ok_is_strict_on_an_autofix_head(self) -> None:
        self.write("cmux-tui/crates/b/src/lib.rs", "pub fn changed() {}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "chore(next): PR autofix at 0123456789ab", "-m", "Autofix-Run: https://example.invalid/1")
        result = self.run_check("--base", self.base, "--autofixed-ok", self.head(), fail="pkg-b",
                                env_extra={"FIX_FILE": "cmux-tui/crates/b/src/lib.rs", "FIXABLE": "1"})
        self.assertEqual(result.returncode, 1)
        self.assertFalse(any("--fix" in call for call in self.calls()))

    @_fork_case("ClippyChangedTests")
    def test_a_changed_integration_test_lints_its_package_with_all_targets(self) -> None:
        # #23163's shape: only a file under the package's tests/ changed.
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t2() {}\n")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_target_the_base_seed_filled_lints_the_workspace_once(self) -> None:
        # #48371: `-p` over the seed's `--workspace` build resolved other dependency features and rebuilt 44 crates,
        # past the 25 min step limit three times; `--workspace` keeps the seed's resolve.
        target = self.tmp / "seeded-target"
        target.mkdir()
        marker = target / ".cmux-clippy-workspace-seed"
        marker.write_text("inputs\n")
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t2() {}\n")
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", *LINT]])
        self.assertFalse(marker.exists())
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target)})
        self.assertEqual(self.calls()[-1], ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p",
                                            "pkg-d", *LINT])

    @_fork_case("ClippyChangedTests")
    def test_a_seeded_target_with_the_workspace_hack_lints_the_selection_and_the_hack(self) -> None:
        # The hack carries the workspace's unified features, so `-p` keeps the seed's resolve without checking every
        # member (#68986's `--workspace` took 12-35 min of cargo and killed compilers, against ~12 min for `-p`).
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/hack"] = "cmux-workspace-hack"
        verdict = self.record_verdict("crates/d/src/lib.rs")
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict),
                                                                 "CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Part 0 checks all selected members' production code (+ examples) in one unified resolve; Part 1 checks
        # only the changed member's tests and benches (pkg-c's tests stay skipped).
        self.assertEqual(self.calls(), [
            ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "cmux-workspace-hack",
             *DEPENDENT],
            ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "cmux-workspace-hack", *OWN_TESTS]])
        # The panic ratchet after it lints the same resolve (#69780's handoff), not `--workspace`.
        self.assertEqual((target / ".cmux-clippy-workspace-scope").read_text(), "hack\n")

    def seed_hack(self) -> Path:
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/hack"] = "cmux-workspace-hack"
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        return target

    @_fork_case("ClippyChangedTests")
    def test_seeded_dependents_the_change_does_not_touch_skip_their_tests(self) -> None:
        # Job 142203384937 changed acpmux and checked its 10 dependents' tests and benches too (cmux-tui's 12 test
        # targets: 5.2 of 15.5 min). Part 0 checks all selected members' lib/bins/examples in one unified resolve
        # (matching the panic ratchet's exact resolve), and Part 1 checks only the changed members' tests/benches.
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        self.change("cmux-tui/crates/d/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [
            ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
             "-p", "cmux-workspace-hack", *DEPENDENT],
            ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-d", "-p", "cmux-workspace-hack",
             *OWN_TESTS]])

    @_fork_case("ClippyChangedTests")
    def test_a_changed_member_that_fails_to_compile_stops_before_its_dependents(self) -> None:
        # Cargo caches no failed unit: when production compilation fails, skip Part 1 (--tests --benches).
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target),
                                                                 "FAIL_PACKAGE": "pkg-a"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c",
                                         "-p", "pkg-d", "-p", "cmux-workspace-hack", *DEPENDENT]])
        self.assertIn("production targets fail to compile; test/bench check is not run", result.stdout)
        self.assertIn("-p pkg-a -p cmux-workspace-hack --tests --benches", result.stdout)
        self.assertFalse((target / MODULE.RATCHET_HANDOFF_META).exists())

    @_fork_case("ClippyChangedTests")
    def test_a_dependent_that_fails_to_compile_fails_the_step(self) -> None:
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target),
                                                                 "FAIL_PACKAGE": "pkg-c"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(len(self.calls()), 1, self.calls())
        self.assertFalse((target / MODULE.RATCHET_HANDOFF_META).exists())

    @_fork_case("ClippyChangedTests")
    def test_an_unseeded_run_keeps_one_command_with_every_target(self) -> None:
        # Without the hack two `-p` commands resolve features apart and would build shared dependencies twice.
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p",
                                         "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_split_targets(self) -> None:
        hack, lint = "cmux-workspace-hack", ["--all-targets", "--", "-W", "x"]
        dep = ["--lib", "--bins", "--examples", "--", "-W", "x"]
        own_tests = ["--tests", "--benches", "--", "-W", "x"]
        cargo = ["cargo", "clippy"]
        command = [*cargo, "-p", "a", "-p", "c", "-p", hack, *lint]
        self.assertEqual(MODULE.split_targets(command, {"a"}),
                         [[*cargo, "-p", "a", "-p", "c", "-p", hack, *dep],
                          [*cargo, "-p", "a", "-p", hack, *own_tests]])
        # The hack itself changed: it is a changed member, named once.
        self.assertEqual(MODULE.split_targets([*cargo, "-p", "c", "-p", hack, *lint], {hack}),
                         [[*cargo, "-p", "c", "-p", hack, *dep],
                          [*cargo, "-p", hack, *own_tests]])
        # Every changed member left out (ci-oops dropped it): only the production run.
        self.assertEqual(MODULE.split_targets([*cargo, "-p", "c", "-p", hack, *lint], {"a"}),
                         [[*cargo, "-p", "c", "-p", hack, *dep]])
        for whole in ([*cargo, "-p", "a", "-p", hack, *lint], [*cargo, "-p", "a", "-p", "c", *lint],
                      [*cargo, "--workspace", *lint]):
            self.assertEqual(MODULE.split_targets(whole, {"a"}), [whole])

    @_fork_case("ClippyChangedTests")
    def test_a_seeded_change_to_the_workspace_hack_names_it_once(self) -> None:
        # Job 141684274763 (cmux#69312) changed only the hack and ran `-p cmux-workspace-hack -p cmux-workspace-hack`.
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/hack"] = "cmux-workspace-hack"
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.change("cmux-tui/crates/hack/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "cmux-workspace-hack", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_seeded_workspace_run_still_leaves_out_a_base_red(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict),
                                                                 "CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", "--exclude", "pkg-d",
                                         *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_seeded_workspace_run_leaves_out_a_base_red_the_change_never_reaches(self) -> None:
        # pkg-b reaches no pkg-d: a `-p` run never builds it, but a seeded `--workspace` run does, and failed on the
        # base's red (the red of 2026-11-30, #68156).
        verdict = self.record_verdict("crates/d/src/lib.rs")
        target = self.tmp / "seeded-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.change("cmux-tui/crates/b/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict),
                                                                 "CARGO_TARGET_DIR": str(target)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", "--exclude", "pkg-d",
                                         *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_compile_error_in_a_touched_package_fails_and_names_it(self) -> None:
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t2() {}\n")
        result = self.run_check("--base", self.base, fail="pkg-a")
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui clippy::clippy found compile errors", result.stdout)
        self.assertIn("pkg-a", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_lint_only_finding_passes_as_a_warning_annotation(self) -> None:
        # Leo, 2026-11-20: "Why is lint even stopping stuff instead of just being oops". A lint is reported, never a red.
        self.change("cmux-tui/crates/a/src/lib.rs")
        summary = self.tmp / "summary.md"
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "warn", "GITHUB_STEP_SUMMARY": str(summary)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)
        warnings = [line for line in result.stdout.splitlines() if line.startswith("::warning file=")]
        self.assertEqual(warnings, ["::warning file=cmux-tui/crates/a/src/lib.rs,line=3,col=5,"
                                    "title=clippy clippy%3A%3Aneedless_return::unneeded `return` statement"],
                         "one annotation per lint, the duplicate dropped")
        self.assertIn("warning: unneeded `return` statement", result.stderr, "the rendered lint stays in the log")
        text = summary.read_text()
        self.assertIn("1 lint(s), not blocking", text)
        self.assertIn("`cmux-tui/crates/a/src/lib.rs:3` clippy::needless_return", text)

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_fails_on_a_lint_on_a_line_the_change_adds(self) -> None:
        # Leo, 2026-11-29: "lint level stuff you would've seen block scompiles and thereforeshouldnt merge".
        # The fake lint is at crates/a/src/lib.rs:3; the change writes line 3.
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n\npub fn b() -> u8 { return 1; }\n")
        result = self.run_check("--base", self.base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "warn"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error file=cmux-tui/crates/a/src/lib.rs,line=3,col=5,"
                      "title=clippy clippy%3A%3Aneedless_return (a line this change adds)::", result.stdout)
        self.assertIn("1 lint(s) on lines this change adds or edits", result.stdout)
        self.assertEqual([call[1:3] for call in self.calls()][:1], [["--locked", "--keep-going"]],
                         "the clippy command is the one the check always runs (the warm target's fingerprints)")

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_passes_a_lint_on_a_line_the_change_does_not_touch(self) -> None:
        # The base's own lints never block: the change edits line 1, the lint is on line 3.
        self.write("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n\npub fn b() -> u8 { return 1; }\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base lint")
        base = self.head()
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn a2() {}\n\npub fn b() -> u8 { return 1; }\n")
        result = self.run_check("--base", base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "warn"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)
        self.assertIn("::warning file=cmux-tui/crates/a/src/lib.rs,line=3", result.stdout)
        self.assertIn("no lint on a line this change adds or edits", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_judges_a_lint_cargo_stopped_on(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n\npub fn b() -> u8 { return 1; }\n")
        result = self.run_check("--base", self.base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "deny"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("(a line this change adds)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_without_the_flag_a_lint_on_a_changed_line_still_passes(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n\npub fn b() -> u8 { return 1; }\n")
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "warn"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)

    def orphan_base(self) -> str:
        self.write("cmux-tui/crates/a/src/lib.rs", "pub use inner::in_dev_bundle;\nmod inner;\n")
        self.write("cmux-tui/crates/a/src/caller.rs", "pub fn c() -> bool {\n    in_dev_bundle()\n}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base with a caller")
        return self.head()

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_fails_on_an_import_the_change_leaves_unused(self) -> None:
        # #76577 deleted the last caller of in_dev_bundle; its import (a line #76577 never touched) went unused and
        # every -D warnings build of acpmux with hub-carrier went red on feat-cmux-next (run 48047652942).
        base = self.orphan_base()
        self.change("cmux-tui/crates/a/src/caller.rs", "pub fn c() -> bool {\n    false\n}\n")
        result = self.run_check("--base", base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "orphan"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error file=cmux-tui/crates/a/src/lib.rs,line=1,col=9,"
                      "title=clippy unused_imports (this change deletes its last use)::", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_passes_an_unused_import_the_change_does_not_orphan(self) -> None:
        # The base's own unused import: the change never mentions the name, so it stays a warning.
        base = self.orphan_base()
        self.change("cmux-tui/crates/a/src/other.rs", "pub fn other() {}\n")
        result = self.run_check("--base", base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "orphan"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_passes_a_use_the_change_only_moves(self) -> None:
        # The call moves to another file: removed once, added once, so the change orphaned nothing.
        base = self.orphan_base()
        (self.repo / "cmux-tui/crates/a/src/caller.rs").unlink()
        self.change("cmux-tui/crates/a/src/moved.rs", "pub fn moved() -> u8 {\n    if in_dev_bundle() { 1 } else { 0 }\n}\n")
        result = self.run_check("--base", base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "orphan"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_lints_on_changed_lines_passes_a_name_another_crate_deletes(self) -> None:
        # dead_code and unused_imports are judged per crate: #77258 deleted `Box::pin(` lines in acpmux only, and the
        # rule blamed it for cmux-tui's old dead `fn pin` (run 48098878355).
        base = self.orphan_base()
        self.write("cmux-tui/crates/b/src/lib.rs", "pub fn d() -> bool {\n    in_dev_bundle()\n}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "another crate names it too")
        base = self.head()
        self.change("cmux-tui/crates/b/src/lib.rs", "pub fn d() -> bool {\n    false\n}\n")
        result = self.run_check("--base", base, "--lints-on-changed-lines", env_extra={"CLIPPY_JSON": "orphan"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_crate_of_names_the_folder_rustc_compiled(self) -> None:
        self.assertEqual(MODULE.crate_of("crates/acpmux/src/hub/session.rs"), "crates/acpmux")
        self.assertEqual(MODULE.crate_of("crates/cmux-tui-lib/../cmux-tui/src/link/start_chat_cli.rs"),
                         "crates/cmux-tui")
        self.assertEqual(MODULE.crate_of("build-support/a.rs"), "build-support")

    @_fork_case("ClippyChangedTests")
    def test_lint_names_reads_the_items_a_dead_code_message_quotes(self) -> None:
        self.assertEqual(MODULE.lint_names("unused import: `app_orphan::in_dev_bundle`"), {"in_dev_bundle"})
        self.assertEqual(MODULE.lint_names("methods `prepare_turn` and `validate_prepared` are never used"),
                         {"prepare_turn", "validate_prepared"})
        self.assertEqual(MODULE.lint_names("unused imports: `self::{a, b}`"), {"a", "b"})

    @_fork_case("ClippyChangedTests")
    def test_changed_lines_follows_a_rename_and_counts_only_its_edits(self) -> None:
        self.write("cmux-tui/crates/a/src/old.rs", "".join(f"fn f{i}() {{}}\n" for i in range(20)))
        self.git("add", "-A")
        self.git("commit", "-qm", "old")
        base = self.head()
        (self.repo / "cmux-tui/crates/a/src/old.rs").unlink()
        self.change("cmux-tui/crates/a/src/new.rs",
                    "".join(f"fn f{i}() {{}}\n" if i != 4 else "fn edited() {}\n" for i in range(20)))
        self.assertEqual(dict(MODULE.changed_lines(self.repo, base)), {"crates/a/src/new.rs": {5}})

    @_fork_case("ClippyChangedTests")
    def test_the_ratchets_lints_are_neither_printed_nor_annotated_by_the_clippy_run(self) -> None:
        # The clippy run turns them on only so the ratchet's run finds its units fresh; the ratchet judges them.
        self.change("cmux-tui/crates/a/src/lib.rs")
        summary = self.tmp / "summary.md"
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "ratchet", "GITHUB_STEP_SUMMARY": str(summary)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("unwrap_used", "\n".join(line for line in result.stdout.splitlines() if line.startswith("::")))
        self.assertNotIn("unwrap()", result.stderr)
        self.assertIn("warning: unneeded `return` statement", result.stderr, "other lints still print")
        self.assertIn("1 lint(s), not blocking", summary.read_text())
        self.assertNotIn("unwrap_used", summary.read_text())

    @_fork_case("ClippyChangedTests")
    def test_the_clippy_run_and_the_ratchet_pass_clippy_the_same_arguments(self) -> None:
        # 2026-11-27, 23 pool steps: with different arguments the ratchet re-checked 155 of the 160 crates the clippy
        # step had just checked (267 s median). Leo: "cache, fast, the whole nine yards".
        self.change("cmux-tui/crates/a/src/lib.rs")
        self.assertEqual(self.run_check("--base", self.base).returncode, 0)
        self.assertEqual(self.run_ratchet("--base", self.base)[0].returncode, 0)
        lint, panic = self.calls()
        self.assertEqual(lint[lint.index("--"):], panic[panic.index("--"):])

    @_fork_case("ClippyChangedTests")
    def test_without_a_ratchet_the_clippy_run_passes_only_the_cap(self) -> None:
        (self.repo / "scripts/cmux-next/rust_panic_ratchet.py").unlink()
        self.git("add", "-A")
        self.git("commit", "-qm", "no ratchet")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                         "--all-targets", "--message-format=json", "--", "--cap-lints", "warn"]])

    @_fork_case("ClippyChangedTests")
    def test_a_lint_cargo_stopped_on_still_passes(self) -> None:
        # A level --cap-lints did not reach (an error-level lint): cargo exits non-zero, but only lints were in the way.
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "deny"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("lints never fail this check", result.stdout)
        self.assertNotIn("::error", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_cargo_error_beside_a_lint_cargo_stopped_on_fails(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "build-script"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error title=cmux-tui clippy::clippy found compile errors", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_compile_error_beside_a_lint_fails(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CLIPPY_JSON": "compile"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error title=cmux-tui clippy::clippy found compile errors in pkg-a", result.stdout)
        self.assertIn("error[E0425]: cannot find value `x` in this scope", result.stderr)
        self.assertIn("::warning file=cmux-tui/crates/a/src/lib.rs,line=3", result.stdout, "the lint is still reported")

    @_fork_case("ClippyChangedTests")
    def test_a_red_file_the_change_does_not_touch_is_named_a_base_red(self) -> None:
        # #40242's shape: the base already fails clippy in pkg-a's src/lib.rs; this change edits only a test.
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t2() {}\n")
        result = self.run_check("--base", self.base, fail="pkg-a", env_extra={"FAIL_FILE": "crates/a/src/lib.rs"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("   --> crates/a/src/lib.rs:12:5", result.stderr)
        self.assertIn("::error title=cmux-tui clippy (base red)::cmux-tui/crates/a/src/lib.rs is red and this change "
                      "does not touch it", result.stdout)
        self.assertIn(f"last changed on the base by {self.base[:7]}", result.stdout)
        self.assertIn("likely a base red", result.stdout)

    def record_verdict(self, red_file: str) -> Path:
        """The seed's whole-workspace run at HEAD, red at RED_FILE (relative to cmux-tui): its recorded verdict."""
        out = self.tmp / "verdict" / "verdict.json"
        result = self.run_check("--base", "", fail="--workspace",
                                env_extra={"FAIL_FILE": red_file, "CMUX_CLIPPY_VERDICT_OUT": str(out)})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.log.unlink()
        return out

    @_fork_case("ClippyChangedTests")
    def test_the_seed_records_which_members_its_commit_fails_to_compile(self) -> None:
        out = self.record_verdict("crates/d/src/lib.rs")
        doc = json.loads(out.read_text())
        self.assertEqual((doc["version"], doc["sha"], doc["complete"]), (1, self.base, True))
        self.assertEqual(sorted(doc["red"]), ["pkg-d"])
        row = doc["red"]["pkg-d"]
        self.assertEqual((row["files"], row["lib"]), (["cmux-tui/crates/d/src/lib.rs"], True))
        # Its own directory, its path dependencies' (pkg-c, and pkg-a through pkg-c) and the workspace-wide inputs.
        for path in ("cmux-tui/crates/d", "cmux-tui/crates/c", "cmux-tui/crates/a", "cmux-tui/Cargo.lock",
                     "cmux-tui/Cargo.toml", "scripts/cmux-next/rust-panic-baseline.json"):
            self.assertIn(path, row["inputs"])
        self.assertNotIn("cmux-tui/crates/b", row["inputs"])
        self.assertEqual(row["inputs"]["cmux-tui/crates/d"], self.git("rev-parse", "HEAD:cmux-tui/crates/d").strip())
        self.assertIsNone(row["inputs"]["cmux-tui/clippy.toml"], "an input the commit lacks is recorded as absent")

    @_fork_case("ClippyChangedTests")
    def test_a_red_no_member_owns_is_no_verdict(self) -> None:
        doc = json.loads(self.record_verdict("vendor/up/src/lib.rs").read_text())
        self.assertEqual((doc["complete"], doc["red"]), (False, {}))

    @_fork_case("ClippyChangedTests")
    def test_a_member_red_on_the_base_that_the_change_does_not_touch_is_not_linted(self) -> None:
        # 2026-11-27: 32% of failed clippy-changed steps ended in a base red after the whole ~12 min run.
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", *LINT]])
        self.assertIn("::warning title=cmux-tui clippy (base red)::cmux-tui/crates/d/src/lib.rs is red and this change "
                      "does not touch it", result.stdout)
        self.assertIn("verdict for the members this change reaches (pkg-a, pkg-c): pass; not linted (red on the base): "
                      "pkg-d", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_base_red_in_test_code_leaves_its_users_linted(self) -> None:
        verdict = self.record_verdict("crates/c/tests/it.rs")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_touched_member_red_on_the_base_is_still_linted_and_fails(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/d/tests/it.rs", "#[test]\nfn t() {}\n")
        result = self.run_check("--base", self.base, fail="pkg-d",
                                env_extra={"FAIL_FILE": "crates/d/src/lib.rs", "CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-d", *LINT]])
        self.assertIn("::error title=cmux-tui clippy (base red)::cmux-tui/crates/d/src/lib.rs", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_real_error_in_a_linted_member_still_fails_beside_a_base_red(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, fail="pkg-a",
                                env_extra={"FAIL_FILE": "crates/a/src/lib.rs", "CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui clippy::clippy found compile errors in pkg-a, pkg-c", result.stdout)
        self.assertIn("(pkg-a, pkg-c): FAIL; not linted (red on the base): pkg-d", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_an_older_verdict_holds_while_its_red_files_are_unchanged(self) -> None:
        # 2026-11-29: cmux-tui-lib's inputs moved ~30 times an hour, so the exact-input match never held and one
        # base red failed 109 of 147 clippy-changed steps after ~580 s each.
        verdict = self.record_verdict("crates/d/src/lib.rs")
        row = json.loads(verdict.read_text())["red"]["pkg-d"]
        self.assertEqual(row["file_oids"], {"cmux-tui/crates/d/src/lib.rs":
                                            self.git("rev-parse", "HEAD:cmux-tui/crates/d/src/lib.rs").strip()})
        self.change("cmux-tui/crates/c/src/lib.rs")  # pkg-d's path dependency moves on the base
        self.change("cmux-tui/crates/d/tests/it.rs", "#[test]\nfn t2() {}\n")  # and pkg-d itself, elsewhere
        base = self.head()
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t3() {}\n")
        result = self.run_check("--base", base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", *LINT]])
        self.assertIn("its red files did not, so it is red there too", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_red_file_cargo_names_through_dotdot_keeps_its_id(self) -> None:
        # cmux-tui-lib's sources are crates/cmux-tui-lib/../cmux-tui/src/...: git answers that path under its normal
        # form, so the verdict kept no file_oids for it and every step on a later base linted the `rings` red in full
        # (2026-11-29: the verdict at f2d9089fa825 recorded it; steps on e6988af93c9b and 9254d3d85951 linted ~560 s).
        verdict = self.record_verdict("crates/c/../d/src/lib.rs")
        row = json.loads(verdict.read_text())["red"]["pkg-c"]
        self.assertEqual(row["file_oids"], {"cmux-tui/crates/c/../d/src/lib.rs":
                                            self.git("rev-parse", "HEAD:cmux-tui/crates/d/src/lib.rs").strip()})
        self.change("cmux-tui/crates/c/src/lib.rs", "pub fn moved() {}\n")  # pkg-c's inputs move on the base
        base = self.head()
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn again() {}\n")
        result = self.run_check("--base", base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("its red files did not, so it is red there too", result.stdout)
        # pkg-c is left out; its red is outside src/, so its user pkg-d is still linted.
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_tree_oids_answers_each_path_as_asked(self) -> None:
        oids = MODULE.tree_oids(self.repo, "HEAD", ["cmux-tui/crates/c/../d/src/lib.rs", "cmux-tui/crates/d/src/lib.rs",
                                                    "cmux-tui/crates/missing.rs"])
        want = self.git("rev-parse", "HEAD:cmux-tui/crates/d/src/lib.rs").strip()
        self.assertEqual(oids, {"cmux-tui/crates/c/../d/src/lib.rs": want, "cmux-tui/crates/d/src/lib.rs": want})

    @_fork_case("ClippyChangedTests")
    def test_a_verdict_from_after_the_base_is_not_trusted(self) -> None:
        # 2026-11-29: 6 of 16 sampled base-red steps read a verdict newer than their base (the job took the newest).
        # A red that landed after the base is not the base's, though its files' ids can match the base's.
        self.change("cmux-tui/crates/b/src/lib.rs")
        verdict = self.record_verdict("crates/d/src/lib.rs")  # recorded at a commit after self.base
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn again() {}\n")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("is not at or before the base", result.stdout)
        self.assertNotIn("not linted (red on the base)", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_an_older_verdict_whose_inputs_changed_since_is_not_trusted(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/d/src/lib.rs", "pub fn fixed() {}\n")  # the red file itself moves on the base
        base = self.head()
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t3() {}\n")
        result = self.run_check("--base", base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                         *LINT]])
        self.assertIn("inputs changed before the base", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_an_older_verdict_holds_where_nothing_it_rests_on_changed(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/b/src/lib.rs")  # the base moves elsewhere
        base = self.head()
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn again() {}\n")
        result = self.run_check("--base", base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_leaves_out_the_members_red_on_the_base(self) -> None:
        verdict = self.record_verdict("crates/d/src/lib.rs")
        self.change("cmux-tui/crates/a/src/lib.rs")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out),
                                env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "--lib", "--bins",
                                         "--examples", *PANIC]])

    @_fork_case("ClippyChangedTests")
    def test_only_base_red_members_left_passes_without_a_lint(self) -> None:
        verdict = self.record_verdict("crates/c/src/lib.rs")
        # pkg-c's only change is a sibling crate's path it reaches through: pkg-c and pkg-d are users of pkg-a.
        self.uses["pkg-c"] = [("crates/a", None)]
        self.change("cmux-tui/crates/a/tests/journey.rs", "#[test]\nfn t4() {}\n")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(verdict)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_an_unreadable_verdict_skips_nothing(self) -> None:
        bad = self.tmp / "bad.json"
        bad.write_text("{not json")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"CMUX_CLIPPY_BASE_VERDICT": str(bad)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                         *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_base_compile_red_allows_an_independent_panic_verdict(self) -> None:
        # An unchanged test can fail compilation while changed production code introduces a panic.
        self.change("cmux-tui/crates/a/src/lib.rs")
        mark = self.tmp / "base-red"
        result = self.run_check("--base", self.base, fail="pkg-a", env_extra={
            "FAIL_FILE": "crates/a/tests/journey.rs", "CMUX_CLIPPY_BASE_RED_FILE": str(mark)})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(mark.read_text(), "base red\n")
        panic = self.run_check("--base", self.base, "--panic-ratchet", str(self.tmp / "panic.jsonl"),
                               env_extra={"RATCHET_RC": "1"})
        self.assertEqual(panic.returncode, 1, panic.stdout + panic.stderr)
        self.assertIn("the panic ratchet is red", panic.stdout)
        self.assertTrue(self.ratchet_calls())

    @_fork_case("ClippyChangedTests")
    def test_own_compile_error_does_not_mark_a_base_red(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        mark = self.tmp / "own-red"
        result = self.run_check("--base", self.base, fail="pkg-a", env_extra={
            "FAIL_FILE": "crates/a/src/lib.rs", "CMUX_CLIPPY_BASE_RED_FILE": str(mark)})
        self.assertEqual(result.returncode, 1)
        self.assertFalse(mark.exists())

    @_fork_case("ClippyChangedTests")
    def test_unattributed_cargo_failure_does_not_mark_a_base_red(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        mark = self.tmp / "unknown-red"
        result = self.run_check("--base", self.base, env_extra={
            "CLIPPY_JSON": "build-script", "CMUX_CLIPPY_BASE_RED_FILE": str(mark)})
        self.assertEqual(result.returncode, 1)
        self.assertFalse(mark.exists())

    @_fork_case("ClippyChangedTests")
    def test_a_red_file_the_change_touches_is_not_called_a_base_red(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn a2() {}\n")
        result = self.run_check("--base", self.base, fail="pkg-a", env_extra={"FAIL_FILE": "crates/a/src/lib.rs"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui clippy::", result.stdout)
        self.assertNotIn("base red", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_every_touched_member_is_linted_in_one_keep_going_run(self) -> None:
        self.write("cmux-tui/crates/b/src/lib.rs", "pub fn b2() {}\n")
        self.write("cmux-tui/src/main.rs", "fn main() { let _ = 1; }\n")
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [[
            "clippy", "--locked", "--keep-going", "-p", "cmux-root", "-p", "pkg-a", "-p", "pkg-b",
            "-p", "pkg-c", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_members_depending_on_a_changed_package_are_linted_too(self) -> None:
        # A change to pkg-a can break pkg-c's tests (a dev-dependency) and, through pkg-c, pkg-d.
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", *LINT]])
        self.assertIn("pkg-c, pkg-d depend on pkg-a", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_failing_cargo_metadata_fails_the_check_without_linting(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"METADATA_FAILS": "1"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui clippy::`cargo metadata --no-deps` failed", result.stdout)
        self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_a_package_nothing_depends_on_is_linted_alone(self) -> None:
        self.change("cmux-tui/crates/d/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_package_cargo_does_not_list_as_a_member_is_named_not_linted_here(self) -> None:
        self.change("cmux-tui/crates/ffi/src/lib.rs")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertIn("cmux-tui/crates/ffi is not a cmux-tui workspace member", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_version_bump_in_a_path_dependency_outside_the_workspace_checks_the_lock(self) -> None:
        # #67155's shape: cmux-rd-host (excluded, built by path by cmux-tui and cmux-tui-lib) went to 0.2.11 with
        # cmux-tui/Cargo.lock still at 0.2.10; this check lints no member there and passed, and every --locked
        # cmux-tui build on feat-cmux-next then stopped on the lock (cmux#67912).
        self.change("cmux-tui/vendor/up/Cargo.toml", '[package]\nname = "up"\nversion = "0.2.11"\n')
        result = self.run_check("--base", self.base, env_extra={"STALE_LOCK": "1"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error title=cmux-tui clippy (stale Cargo.lock)::cmux-tui/Cargo.lock does not match its "
                      "manifests", result.stdout)
        self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_a_path_dependency_manifest_with_a_matching_lock_passes_and_its_source_is_not_resolved(self) -> None:
        locked = self.tmp / "metadata-locked.log"
        self.change("cmux-tui/vendor/up/Cargo.toml", '[package]\nname = "up"\nversion = "0.2.11"\n')
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(locked.read_text().splitlines(), ["metadata --locked"])
        self.assertIn("no cmux-tui workspace package changed", result.stdout)
        locked.unlink()
        base = self.git("rev-parse", "HEAD").strip()
        self.change("cmux-tui/vendor/up/src/lib.rs")
        result = self.run_check("--base", base, env_extra={"STALE_LOCK": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(locked.exists())

    @_fork_case("ClippyChangedTests")
    def test_workspace_wide_inputs_lint_the_whole_workspace(self) -> None:
        # A lockfile format change, a clippy config, the toolchain pin, and a workspace lint, dev profile or patch.
        self.change("cmux-tui/Cargo.toml", MANIFEST)
        for path, text in (("cmux-tui/Cargo.lock", lock(version=5)), ("cmux-tui/clippy.toml", "msrv = \"1.91\"\n"),
                           ("cmux-tui/rust-toolchain.toml", "[toolchain]\n"), ("cmux-tui/Cargo.lock", "not = toml = [\n"),
                           ("cmux-tui/Cargo.toml", MANIFEST.replace('all = "warn"', 'all = "deny"')),
                           ("cmux-tui/Cargo.toml", MANIFEST.replace("opt-level = 1", "opt-level = 2")),
                           ("cmux-tui/Cargo.toml", MANIFEST + '\n[patch.crates-io]\nserde = { path = "vendor/up" }\n')):
            with self.subTest(path=path):
                base = self.git("rev-parse", "HEAD").strip()
                self.log.unlink(missing_ok=True)
                self.change(path, text)
                result = self.run_check("--base", base)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", *LINT]])

    # Post-merge windows: 74 of the 3,302 feat-cmux-next commits on 11-25..27 touched Cargo.lock and 38 the workspace
    # manifest, so 18 of 22 batch windows linted all 225 members (job 140499897736: 15.8 min). Read, they reach 32-79.
    @_fork_case("ClippyChangedTests")
    def test_a_lock_bump_lints_the_members_using_the_crate_and_their_dependents(self) -> None:
        # itoa is pkg-b's only through serde; nothing else uses either.
        self.change("cmux-tui/Cargo.lock", lock(itoa="1.0.9"))
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-b", *LINT]])
        self.assertIn("the workspace manifest or Cargo.lock change reaches pkg-b", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_size_out_counts_the_selection_without_linting(self) -> None:
        # The workflow sizes the compile step time bound from this count (a fixed bound killed a 10-crate fan-out).
        self.change("cmux-tui/Cargo.lock", lock(itoa="1.0.9"))
        out = self.tmp / "size"
        result = self.run_check("--base", self.base, "--size-out", str(out))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(out.read_text().strip(), "1")
        self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_selected_out_names_the_members_the_compile_would_lint(self) -> None:
        # The workflow runs the first pass at 10 GiB a rustc when acpmux is among them (its clippy peaks at 9.2 GiB).
        self.change("cmux-tui/crates/a/src/lib.rs")
        size, names = self.tmp / "size", self.tmp / "names"
        result = self.run_check("--base", self.base, "--size-out", str(size), "--selected-out", str(names))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(size.read_text().strip(), "3")
        self.assertEqual(names.read_text().split(), ["pkg-a", "pkg-c", "pkg-d"])
        self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_a_members_own_lock_entry_reaches_it_and_its_dependents(self) -> None:
        # pkg-a gained serde (its Cargo.toml changed too, so it is selected either way); pkg-c and pkg-d use pkg-a.
        text = lock().replace('name = "pkg-a"\nversion = "0.1.0"\n', 'name = "pkg-a"\nversion = "0.1.0"\ndependencies = ["serde"]\n')
        self.change("cmux-tui/Cargo.lock", text)
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_follows_the_lock_change_too(self) -> None:
        self.change("cmux-tui/Cargo.lock", lock(serde="1.0.2"))
        result, _ = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "-p", "pkg-b", "--lib", "--bins", "--examples", *PANIC]])

    @_fork_case("ClippyChangedTests")
    def test_a_new_member_lints_that_member_not_the_workspace(self) -> None:
        self.change("cmux-tui/Cargo.toml", MANIFEST)
        base = self.head()
        self.write("cmux-tui/crates/e/Cargo.toml", '[package]\nname = "pkg-e"\n')
        self.write("cmux-tui/crates/e/src/lib.rs", "pub fn e() {}\n")
        self.members["crates/e"] = "pkg-e"
        self.change("cmux-tui/Cargo.toml", MANIFEST.replace('"crates/d"]', '"crates/d", "crates/e"]'))
        result = self.run_check("--base", base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-e", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_a_workspace_dependency_change_lints_its_users(self) -> None:
        # Every scratch member uses serde (write_metadata); only pkg-b uses itoa.
        self.uses["pkg-b"] = [("itoa", None)]
        self.change("cmux-tui/Cargo.toml", MANIFEST.replace('serde = "1"', 'serde = "1"\nitoa = "1"'))
        base = self.head()
        self.change("cmux-tui/Cargo.toml", MANIFEST.replace('serde = "1"', 'serde = "1"\nitoa = { version = "1", features = ["std"] }'))
        result = self.run_check("--base", base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-b", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_default_members_and_the_release_profile_lint_nothing(self) -> None:
        # Neither changes a unit `cargo clippy -p ...` checks with the dev profile (2c789b93f17f..5af1e1c79eb2).
        self.change("cmux-tui/Cargo.toml", MANIFEST)
        base = self.head()
        self.change("cmux-tui/Cargo.toml", MANIFEST.replace("lto = true", "lto = false").replace(
            'exclude = ["crates/ffi"]', 'exclude = ["crates/ffi"]\ndefault-members = ["crates/a"]'))
        result = self.run_check("--base", base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_the_root_packages_own_tables_lint_the_root_package(self) -> None:
        self.change("cmux-tui/Cargo.toml", MANIFEST)
        base = self.head()
        self.change("cmux-tui/Cargo.toml", MANIFEST.replace('name = "cmux-root"\n', 'name = "cmux-root"\nbuild = "b.rs"\n'))
        result = self.run_check("--base", base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "cmux-root", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_no_usable_base_lints_the_whole_workspace(self) -> None:
        for base in ([], ["--base", ""], ["--base", "0" * 40], ["--base", "f" * 40]):
            with self.subTest(base=base):
                self.log.unlink(missing_ok=True)
                result = self.run_check(*base)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_changes_outside_workspace_rust_lint_nothing(self) -> None:
        for path in ("README.md", "cmux-tui/vendor/up/src/lib.rs"):
            with self.subTest(path=path):
                base = self.git("rev-parse", "HEAD").strip()
                self.log.unlink(missing_ok=True)
                self.change(path, "changed\n")
                result = self.run_check("--base", base)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_deleting_a_package_lints_the_remaining_workspace(self) -> None:
        self.git("rm", "-rq", "cmux-tui/crates/b")
        del self.members["crates/b"]
        self.write("cmux-tui/Cargo.toml", '[package]\nname = "cmux-root"\n\n[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/ffi", "crates/b"]\n')
        self.git("add", "-A")
        self.git("commit", "-qm", "drop b")
        result = self.run_check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # The workspace manifest changed with it, so the whole (remaining) workspace is linted.
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", *LINT]])

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_lints_the_production_targets_of_the_changed_packages(self) -> None:
        # #27935's shape: a library's source gained an indexing hit.
        self.change("cmux-tui/crates/a/src/lib.rs")
        result, out = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                         "--lib", "--bins", "--examples", *PANIC]])
        self.assertIn('"build-finished"', out.read_text())
        self.assertEqual(self.ratchet_calls(), [self.judged(out)])

    def seeded_clippy_then_ratchet(self, changed: str, text: str = "pub fn changed() {}\n"
                                   ) -> tuple[subprocess.CompletedProcess[str], Path, Path]:
        """The clippy step over a target the base seed filled, then the panic ratchet in the same target; each member's
        lib artifact is in the ratchet run's JSON, as a `--workspace` run prints them."""
        target = self.tmp / "seeded-target"
        target.mkdir(exist_ok=True)
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.change(changed, text)
        env = {"CARGO_TARGET_DIR": str(target)}
        result = self.run_check("--base", self.base, env_extra=env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        artifacts = "\n".join(json.dumps({"reason": "compiler-artifact", "target": {"kind": ["lib"]},
                                         "package_id": f"path+file:///w/cmux-tui/crates/{d}#pkg-{d}@0.1.0"})
                              for d in "abcd")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out),
                                env_extra={**env, "ARTIFACTS": artifacts})
        return result, out, target

    def ratchet_packages(self, out: Path) -> list[str]:
        return sorted(json.loads(line)["package_id"].rsplit("#", 1)[1].split("@")[0]
                      for line in out.read_text().splitlines() if '"package_id"' in line)

    @_fork_case("ClippyChangedTests")
    def test_after_a_seeded_clippy_step_the_ratchet_lints_its_workspace_resolve_and_judges_the_selection(self) -> None:
        # 2026-11-30 01:25-05:00Z pool: after a seeded `--workspace` clippy step the `-p` ratchet resolved other
        # dependency features and rebuilt ~52 dependency units and ~52 members (20 of 24 such steps, 3m48s at job
        # 34a58e9c); after a `-p` clippy step it rebuilt none (32 of 32). The same resolve keeps every unit Fresh.
        result, out, target = self.seeded_clippy_then_ratchet("cmux-tui/crates/a/src/lib.rs")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "--workspace", *LINT],
                                        ["clippy", "--locked", "--workspace", "--lib", "--bins", "--examples", *PANIC]])
        # pkg-b is no part of the change: a `-p pkg-a -p pkg-c -p pkg-d` run never built it, so it is not judged.
        self.assertEqual(self.ratchet_packages(out), ["pkg-a", "pkg-c", "pkg-d"])
        self.assertIn('"build-finished"', out.read_text())
        self.assertEqual(self.ratchet_calls(), [self.judged(out)])
        self.assertFalse((target / ".cmux-clippy-workspace-scope").exists())
        # The hand-off is the clippy step's, one job's: a later ratchet on the reused target lints `-p` again.
        result, out = self.run_ratchet("--base", self.base)
        self.assertEqual(self.calls()[-1], ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                            "--lib", "--bins", "--examples", *PANIC])

    @_fork_case("ClippyChangedTests")
    def test_the_seeded_ratchet_judges_a_dev_dependency_only_where_an_example_builds_it(self) -> None:
        # pkg-c uses pkg-a in its tests only: `-p pkg-c -p pkg-d --lib --bins --examples` builds pkg-a only for an
        # example of pkg-c.
        result, out, _ = self.seeded_clippy_then_ratchet("cmux-tui/crates/c/src/lib.rs")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.ratchet_packages(out), ["pkg-c", "pkg-d"])
        self.kinds["pkg-c"] = ["lib", "example"]
        self.log.unlink()
        result, out, _ = self.seeded_clippy_then_ratchet("cmux-tui/crates/c/src/lib.rs", "pub fn again() {}\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.ratchet_packages(out), ["pkg-a", "pkg-c", "pkg-d"])

    @_fork_case("ClippyChangedTests")
    def test_an_unseeded_clippy_step_leaves_the_ratchet_on_its_packages(self) -> None:
        target = self.tmp / "target"
        target.mkdir()
        # A hand-off a crashed earlier job left: the clippy step that finds no seed clears it.
        (target / ".cmux-clippy-workspace-scope").write_text("workspace\n")
        self.change("cmux-tui/crates/a/src/lib.rs")
        env = {"CARGO_TARGET_DIR": str(target)}
        self.run_check("--base", self.base, env_extra=env)
        out = self.tmp / "out" / "panic-clippy.jsonl"
        self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra=env)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p",
                                         "pkg-d", *LINT],
                                        ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                         "--lib", "--bins", "--examples", *PANIC]])

    @_fork_case("ClippyChangedTests")
    def test_a_hack_seeded_clippy_step_hands_the_ratchet_the_selection_plus_the_hack(self) -> None:
        # With the workspace-hack the clippy step's Part 0 lints `-p SELECTION -p HACK --lib --bins --examples`
        # (matching the ratchet's exact resolve), and Part 1 lints changed members' `--tests --benches`. The ratchet
        # after it reuses Part 0's exact production JSONL with 0 cargo invocations, keeping only ratchet_reach().
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        artifacts = "\n".join(json.dumps({"reason": "compiler-artifact", "target": {"kind": ["lib"]},
                                         "package_id": f"path+file:///w/cmux-tui/crates/{d}#{name}@0.1.0"})
                              for d, name in (("a", "pkg-a"), ("c", "pkg-c"), ("d", "pkg-d"),
                                              ("hack", "cmux-workspace-hack")))
        env = {"CARGO_TARGET_DIR": str(target), "ARTIFACTS": artifacts}
        r1 = self.run_check("--base", self.base, env_extra=env)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertTrue((target / MODULE.RATCHET_HANDOFF_META).is_file())
        out = self.tmp / "out" / "panic-clippy.jsonl"
        r2 = self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra=env)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertIn("reusing production clippy JSON from the clippy step (0s cargo)", r2.stdout)
        calls = self.calls()
        self.assertEqual(len(calls), 2, calls)
        self.assertEqual(calls[0], ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d",
                                    "-p", "cmux-workspace-hack", *DEPENDENT])
        self.assertEqual(calls[1], ["clippy", "--locked", "--keep-going", "-p", "pkg-a", "-p", "cmux-workspace-hack",
                                    *OWN_TESTS])
        # keep_packages dropped cmux-workspace-hack, keeping the exact ratchet_reach packages.
        self.assertEqual(self.ratchet_packages(out), ["pkg-a", "pkg-c", "pkg-d"])
        self.assertIn('"build-finished"', out.read_text())
        self.assertEqual(self.ratchet_calls(), [self.judged(out)])
        self.assertFalse((target / ".cmux-clippy-workspace-scope").exists())
        self.assertFalse((target / MODULE.RATCHET_HANDOFF_META).exists())

    @_fork_case("ClippyChangedTests")
    def test_fused_ratchet_handoff_preserves_hidden_ratchet_diagnostics_and_compare_base(self) -> None:
        # Pass 1 suppresses ratchet warnings from its own stderr/annotations, but MUST preserve them verbatim in the
        # handoff JSONL so --panic-ratchet (including --compare-base base-lint fallback) sees identical diagnostics.
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        env = {"CARGO_TARGET_DIR": str(target), "CLIPPY_JSON": "ratchet"}
        r1 = self.run_check("--base", self.base, env_extra=env)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertNotIn("unwrap_used", "\n".join(line for line in r1.stdout.splitlines() if line.startswith("::")))
        self.assertNotIn("unwrap()", r1.stderr)
        out = self.tmp / "out" / "panic-clippy.jsonl"
        r2 = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base", env_extra=env)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertIn("reusing production clippy JSON from the clippy step (0s cargo)", r2.stdout)
        self.assertIn("clippy::unwrap_used", out.read_text())
        self.assertEqual(len(self.calls()), 2, self.calls())

        # When --compare-base finds HEAD over baseline in a touched file, Pass 2 reuses HEAD JSONL (0 cargo) and
        # still runs cargo at the base commit cleanly.
        self.log.unlink()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        env2 = {"CARGO_TARGET_DIR": str(target), "ARTIFACTS": PKG_A_ARTIFACTS}
        self.assertEqual(self.run_check("--base", self.base, env_extra=env2).returncode, 0)
        out2 = self.tmp / "out" / "panic-compare.jsonl"
        r3 = self.run_check("--base", self.base, "--panic-ratchet", str(out2), "--compare-base",
                            env_extra={**env2, "RATCHET_RC": "1",
                                       "RATCHET_UNTOUCHED_OUT": "  pkg-a: clippy::unwrap_used 2 > baseline 1\n"})
        self.assertEqual(r3.returncode, 1, r3.stdout + r3.stderr)
        self.assertIn("reusing production clippy JSON from the clippy step (0s cargo)", r3.stdout)
        # 2 calls from Pass 1 + 1 base-commit call (0 HEAD calls in Pass 2).
        self.assertEqual(len(self.calls()), 3, self.calls())
        self.assertIn("--no-default-features", self.calls()[2])

    @_fork_case("ClippyChangedTests")
    def test_fused_ratchet_handoff_fails_closed_on_mismatches_and_disable_flag(self) -> None:
        # Any mismatch (dirty tree, moved HEAD, altered flags/packages, or CMUX_CLIPPY_FUSE_RATCHET=0) must fail
        # closed to running cargo clippy in --panic-ratchet.
        target = self.seed_hack()
        self.change("cmux-tui/crates/a/src/lib.rs")
        env = {"CARGO_TARGET_DIR": str(target)}

        # 1) Dirty cmux-tui working tree between Pass 1 and Pass 2.
        self.assertEqual(self.run_check("--base", self.base, env_extra=env).returncode, 0)
        self.write("cmux-tui/crates/a/src/lib.rs", "pub fn dirty_uncommitted() {}\n")
        out = self.tmp / "out" / "dirty.jsonl"
        r = self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("reusing production clippy JSON", r.stdout)
        self.assertEqual(len(self.calls()), 3, self.calls())
        self.git("checkout", "--", "cmux-tui")

        # 2) HEAD moved between Pass 1 and Pass 2.
        self.log.unlink()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.assertEqual(self.run_check("--base", self.base, env_extra=env).returncode, 0)
        self.change("cmux-tui/crates/a/src/lib.rs", "pub fn moved_head() {}\n")
        out2 = self.tmp / "out" / "head-moved.jsonl"
        r2 = self.run_check("--base", self.base, "--panic-ratchet", str(out2), env_extra=env)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertNotIn("reusing production clippy JSON", r2.stdout)
        self.assertEqual(len(self.calls()), 3, self.calls())

        # 3) Tampered meta flags mismatch.
        self.log.unlink()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        self.assertEqual(self.run_check("--base", self.base, env_extra=env).returncode, 0)
        meta_path = target / MODULE.RATCHET_HANDOFF_META
        meta = json.loads(meta_path.read_text())
        meta["flags"] = ["-W", "clippy::different"]
        meta_path.write_text(json.dumps(meta))
        out3 = self.tmp / "out" / "flags-mismatch.jsonl"
        r3 = self.run_check("--base", self.base, "--panic-ratchet", str(out3), env_extra=env)
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        self.assertNotIn("reusing production clippy JSON", r3.stdout)
        self.assertEqual(len(self.calls()), 3, self.calls())

        # 4) CMUX_CLIPPY_FUSE_RATCHET=0 disables both writing and reusing handoff.
        self.log.unlink()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        off = {**env, "CMUX_CLIPPY_FUSE_RATCHET": "0"}
        self.assertEqual(self.run_check("--base", self.base, env_extra=off).returncode, 0)
        self.assertFalse((target / MODULE.RATCHET_HANDOFF_META).exists())
        out4 = self.tmp / "out" / "disabled.jsonl"
        r4 = self.run_check("--base", self.base, "--panic-ratchet", str(out4), env_extra=off)
        self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
        self.assertNotIn("reusing production clippy JSON", r4.stdout)
        self.assertEqual(len(self.calls()), 3, self.calls())

    @_fork_case("ClippyChangedTests")
    def test_a_stale_lockfile_is_named_instead_of_a_lint(self) -> None:
        # #42133's shape: base moved a dependency, the merge ref's Cargo.lock no longer matched, and
        # the job said to fix lints that did not exist.
        self.change("cmux-tui/crates/a/src/lib.rs")
        result = self.run_check("--base", self.base, env_extra={"STALE_LOCK": "1"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui clippy (stale Cargo.lock)::cmux-tui/Cargo.lock does not match its "
                      "manifests", result.stdout)
        self.assertIn("`scripts/cmux-next/cargo-locks.py fix`", result.stdout)
        self.assertNotIn("fix each lint", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_each_of_cargos_spellings_of_a_stale_lockfile_is_named(self) -> None:
        # cargo-locks.py knows three sentences; a detector that knew one called the others lints.
        self.change("cmux-tui/crates/a/src/lib.rs")
        for spelling in ("create", "needs"):
            with self.subTest(spelling=spelling):
                result = self.run_check("--base", self.base, env_extra={"STALE_LOCK": spelling})
                self.assertEqual(result.returncode, 1)
                self.assertIn("::error title=cmux-tui clippy (stale Cargo.lock)::cmux-tui/Cargo.lock does not match "
                              "its manifests", result.stdout)
                self.assertNotIn("fix each lint", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_a_stale_lockfile_is_named_instead_of_a_ratchet_hit(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out),
                                env_extra={"STALE_LOCK": "1", "RATCHET_RC": "2"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui panic ratchet (stale Cargo.lock)::cmux-tui/Cargo.lock", result.stdout)
        self.assertNotIn("names each new hit", result.stdout)
        # The ratchet gets cargo's stderr too, so its own line names the lockfile.
        self.assertIn("cannot update the lock file", Path(f"{out}.stderr").read_text())
        self.assertIn("cannot update the lock file", result.stderr, "cargo's stderr still reaches the log")

    @_fork_case("ClippyChangedTests")
    def test_a_red_panic_ratchet_fails_the_check_and_names_the_packages(self) -> None:
        self.change("cmux-tui/crates/d/src/lib.rs")
        result, _ = self.run_ratchet("--base", self.base, rc=1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=cmux-tui panic ratchet::", result.stdout)
        self.assertIn("pkg-d", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_drops_lib_when_no_selected_package_has_one(self) -> None:
        # Cargo refuses `-p bin-only --lib`.
        self.change("cmux-tui/src/main.rs", "fn main() { let _ = 2; }\n")
        result, _ = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "-p", "cmux-root", "--bins", "--examples", *PANIC]])

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_covers_the_whole_workspace_for_workspace_wide_inputs(self) -> None:
        self.change("cmux-tui/Cargo.lock", lock(version=5))
        result, _ = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--workspace", "--lib", "--bins", "--examples", *PANIC]])
        self.assertEqual(len(self.ratchet_calls()), 1)

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_runs_for_a_baseline_only_change(self) -> None:
        # The baseline is a workspace-wide ratchet input; it must not take the no-package fast path.
        self.change("scripts/cmux-next/rust-panic-baseline.json", "{\"changed\": true}\n")
        result, _ = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--workspace", "--lib", "--bins", "--examples", *PANIC]])
        self.assertEqual(len(self.ratchet_calls()), 1)

    @_fork_case("ClippyChangedTests")
    def test_the_panic_ratchet_skips_a_change_with_no_workspace_rust(self) -> None:
        self.change("README.md", "changed\n")
        result, _ = self.run_ratchet("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.ratchet_calls(), [])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_skips_the_base_lint_when_head_passes_the_baseline(self) -> None:
        # The base run only excuses counts over the baseline, so a HEAD within it is green as it stands.
        self.change("cmux-tui/crates/a/src/lib.rs")
        head = self.git("rev-parse", "HEAD").strip()
        heads = self.tmp / "heads.log"
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"HEAD_LOG": str(heads)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint])
        self.assertEqual(heads.read_text().split(), [head])
        self.assertFalse(out.with_name(out.name + ".base").exists())
        self.assertEqual(self.ratchet_calls(), [self.judged(out)])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_lints_the_same_packages_at_the_base_when_head_is_red(self) -> None:
        # cmux-next fast gates: a row lowered on the tip since the PR's own ratchet ran (#28182); the base's
        # own count over the row is the base's red, so the ratchet gets the base run to compare with.
        self.change("cmux-tui/crates/a/src/lib.rs")
        head = self.git("rev-parse", "HEAD").strip()
        heads = self.tmp / "heads.log"
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"HEAD_LOG": str(heads), "RATCHET_RC": "1"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint, lint])
        self.assertEqual(heads.read_text().split(), [head, self.base])
        self.assertEqual(self.git("rev-parse", "HEAD").strip(), head, "the checkout is back on HEAD")
        base_out = out.with_name(out.name + ".base")
        self.assertIn('"build-finished"', base_out.read_text())
        strict = self.judged(out)
        self.assertEqual(self.ratchet_calls(), [strict, [*strict, "--untouched-is-base", "--diff-base", self.base],
                                                [*strict, "--base-clippy-json", str(base_out)]])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_skips_the_base_lint_when_every_count_over_is_in_untouched_files(self) -> None:
        # Run 45929462416: HEAD was over the baseline only in 20 crates the change never touched (the base's
        # drift), and the base lint that excused them took ~5 min. The ratchet judges that without it.
        self.change("cmux-tui/crates/a/src/lib.rs")
        head = self.git("rev-parse", "HEAD").strip()
        heads = self.tmp / "heads.log"
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"HEAD_LOG": str(heads), "RATCHET_RC": "1", "RATCHET_UNTOUCHED_RC": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint])
        self.assertEqual(heads.read_text().split(), [head])
        self.assertFalse(out.with_name(out.name + ".base").exists())
        strict = self.judged(out)
        self.assertEqual(self.ratchet_calls(), [strict, [*strict, "--untouched-is-base", "--diff-base", self.base]])
        self.assertIn("files this change does not touch, so the base", result.stdout)

    @_fork_case("ClippyChangedTests")
    def test_compare_base_lints_only_the_crates_still_red_at_the_base(self) -> None:
        # 2026-11-27: the base lint re-checked every selected package (dependents such as cmux-tui too), 1.5-2.8 min,
        # though only a crate the untouched pass still names red reads the base run. pkg-c and pkg-d are judged as
        # that pass judged them (--untouched-is-base stays on the final judge).
        self.change("cmux-tui/crates/a/src/lib.rs")
        head = self.git("rev-parse", "HEAD").strip()
        heads = self.tmp / "heads.log"
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"HEAD_LOG": str(heads), "RATCHET_RC": "1", "ARTIFACTS": PKG_A_ARTIFACTS,
                                           "RATCHET_UNTOUCHED_OUT": "rust-panic-ratchet: RED\n"
                                           "  pkg-a: clippy::unwrap_used 2 > baseline 1\n      crates/a/src/lib.rs:7:5\n"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        # pkg-a keeps the features its dependents turned on in the head run (cmux#45686: acpmux alone lost
        # hub-carrier and test-support, so the base counted fewer hits than the head with no change of its own).
        base_lint = ["clippy", "--locked", "-p", "pkg-a", "--no-default-features", "--features",
                     "pkg-a/default,pkg-a/extra", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint, base_lint])
        self.assertEqual(heads.read_text().split(), [head, self.base])
        self.assertEqual(self.git("rev-parse", "HEAD").strip(), head, "the checkout is back on HEAD")
        base_out = out.with_name(out.name + ".base")
        strict = self.judged(out)
        untouched = [*strict, "--untouched-is-base", "--diff-base", self.base]
        self.assertEqual(self.ratchet_calls(), [strict, untouched, [*untouched, "--base-clippy-json", str(base_out)]])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_keeps_workspace_selection_when_only_one_crate_is_red(self) -> None:
        self.change("cmux-tui/clippy.toml", "too-many-arguments-threshold = 8\n")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"RATCHET_RC": "1",
                                           "RATCHET_UNTOUCHED_OUT": "  pkg-a: clippy::unwrap_used 2 > baseline 1\n"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "--workspace", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint, lint])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_lints_every_package_when_the_head_run_names_no_features_for_a_red_crate(self) -> None:
        # Without the head's unified features a crate linted alone can count fewer hits than the head; the whole
        # selection at the base unifies them as the head run did.
        self.change("cmux-tui/crates/a/src/lib.rs")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"RATCHET_RC": "1",
                                           "RATCHET_UNTOUCHED_OUT": "  pkg-a: clippy::unwrap_used 2 > baseline 1\n"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint, lint])

    @_fork_case("ClippyChangedTests")
    def test_artifact_package_reads_every_cargo_package_id_spelling(self) -> None:
        for package_id, name in (("acpmux 0.1.0 (path+file:///w/crates/acpmux)", "acpmux"),
                                 ("path+file:///w/crates/acpmux#0.1.0", "acpmux"),
                                 ("path+file:///w/crates/hub#acpmux@0.1.0", "acpmux")):
            with self.subTest(package_id=package_id):
                self.assertEqual(MODULE.artifact_package(package_id), name)

    @_fork_case("ClippyChangedTests")
    def test_compare_base_lints_every_package_when_a_red_crate_was_not_selected(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        out = self.tmp / "out" / "panic-clippy.jsonl"
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"RATCHET_RC": "1",
                                           "RATCHET_UNTOUCHED_OUT": "  pkg-b: clippy::unwrap_used 2 > baseline 1\n"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lint = ["clippy", "--locked", "-p", "pkg-a", "-p", "pkg-c", "-p", "pkg-d", "--lib", "--bins", "--examples", *PANIC]
        self.assertEqual(self.calls(), [lint, lint])

    @_fork_case("ClippyChangedTests")
    def test_compare_base_returns_to_head_when_the_base_lint_cannot_start(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        head = self.git("rev-parse", "HEAD").strip()
        out = self.tmp / "out" / "panic-clippy.jsonl"
        out.parent.mkdir(parents=True)
        out.with_name(out.name + ".base").mkdir()  # opening the base JSONL fails
        result = self.run_check("--base", self.base, "--panic-ratchet", str(out), "--compare-base",
                                env_extra={"RATCHET_RC": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.git("rev-parse", "HEAD").strip(), head)

    @_fork_case("ClippyChangedTests")
    def test_compare_base_needs_a_base(self) -> None:
        self.change("cmux-tui/crates/a/src/lib.rs")
        result, out = self.run_ratchet("--compare-base")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls(), [["clippy", "--locked", "--workspace", "--lib", "--bins", "--examples", *PANIC]])
        self.assertEqual(self.ratchet_calls(), [self.judged(out)])


    @_fork_case("ClippyChangedTests")
    def test_split_targets_unifies_part1_workspace_features_from_dependents(self) -> None:
        fake_repo = self.tmp / "feat-meta-repo"
        fake_repo.mkdir()
        by_dir = {
            (fake_repo / "cmux-tui/crates/a").resolve(): "pkg-a",
            (fake_repo / "cmux-tui/crates/c").resolve(): "pkg-c",
            (fake_repo / "cmux-tui/crates/dep").resolve(): "pkg-dep",
            (fake_repo / "cmux-tui/crates/unused").resolve(): "pkg-unused",
            (fake_repo / "cmux-tui/crates/hack").resolve(): MODULE.HACK,
        }
        by_name = {
            "pkg-a": {
                "name": "pkg-a",
                "features": {"default": [], "hub-carrier": ["dep:pkg-dep"], "test-support": [], "unwanted": ["dep:pkg-unused"]},
                "targets": [{"kind": ["lib"]}],
                "dependencies": [
                    {"name": "pkg-dep", "path": str(fake_repo / "cmux-tui/crates/dep"), "features": [], "uses_default_features": True, "optional": True, "kind": None},
                    {"name": "pkg-unused", "path": str(fake_repo / "cmux-tui/crates/unused"), "features": [], "uses_default_features": True, "optional": True, "kind": None},
                ],
            },
            "pkg-c": {
                "name": "pkg-c",
                "features": {"default": []},
                "targets": [{"kind": ["lib"]}],
                "dependencies": [
                    {"name": "pkg-a", "path": str(fake_repo / "cmux-tui/crates/a"), "features": ["hub-carrier", "test-support"], "uses_default_features": True, "optional": False, "kind": None},
                    {"name": "pkg-dep", "path": str(fake_repo / "cmux-tui/crates/dep"), "features": ["extra"], "uses_default_features": True, "optional": False, "kind": None},
                ],
            },
            "pkg-dep": {"name": "pkg-dep", "features": {"default": [], "extra": []}, "targets": [{"kind": ["lib"]}], "dependencies": []},
            "pkg-unused": {"name": "pkg-unused", "features": {"default": [], "x": []}, "targets": [{"kind": ["lib"]}], "dependencies": []},
            MODULE.HACK: {"name": MODULE.HACK, "features": {}, "targets": [{"kind": ["lib"]}], "dependencies": []},
        }
        MODULE._WORKSPACE_FEATURE_META[fake_repo.resolve()] = (by_name, by_dir)
        try:
            cmd = ["cargo", "clippy", "-p", "pkg-a", "-p", "pkg-c", "-p", MODULE.HACK, "--all-targets", "--", "-W", "x"]
            parts = MODULE.split_targets(cmd, {"pkg-a"}, repo=fake_repo)
            self.assertEqual(len(parts), 2)
            self.assertEqual(parts[0], ["cargo", "clippy", "-p", "pkg-a", "-p", "pkg-c", "-p", MODULE.HACK,
                                        "--lib", "--bins", "--examples", "--", "-W", "x"])
            self.assertEqual(parts[1], ["cargo", "clippy", "-p", "pkg-a", "-p", MODULE.HACK,
                                        "--features", "pkg-a/hub-carrier,pkg-a/test-support,pkg-dep/default,pkg-dep/extra",
                                        "--tests", "--benches", "--", "-W", "x"])
            old = os.environ.get("CMUX_CLIPPY_UNIFY_SPLIT_FEATURES")
            os.environ["CMUX_CLIPPY_UNIFY_SPLIT_FEATURES"] = "0"
            try:
                parts_off = MODULE.split_targets(cmd, {"pkg-a"}, repo=fake_repo)
                self.assertEqual(parts_off[1], ["cargo", "clippy", "-p", "pkg-a", "-p", MODULE.HACK,
                                                "--tests", "--benches", "--", "-W", "x"])
            finally:
                if old is None:
                    os.environ.pop("CMUX_CLIPPY_UNIFY_SPLIT_FEATURES", None)
                else:
                    os.environ["CMUX_CLIPPY_UNIFY_SPLIT_FEATURES"] = old
        finally:
            MODULE._WORKSPACE_FEATURE_META.pop(fake_repo.resolve(), None)

    @_fork_case("ClippyChangedTests")
    def test_leaf_crate_fuses_ratchet_handoff_when_seeded_with_hack(self) -> None:
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/hack"] = MODULE.HACK
        self.change("cmux-tui/crates/d/src/lib.rs", "pub fn leaf_edit() {}\n")

        target = self.tmp / "leaf-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        env = {"CARGO_TARGET_DIR": str(target)}

        p1 = self.run_check("--base", self.base, env_extra=env)
        self.assertEqual(p1.returncode, 0, p1.stdout + p1.stderr)
        self.assertEqual(len(self.calls()), 2, self.calls())
        self.assertIn("--lib", self.calls()[0])
        self.assertIn("--tests", self.calls()[1])
        out = self.tmp / "out" / "leaf.jsonl"
        p2 = self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra=env)
        self.assertEqual(p2.returncode, 0, p2.stdout + p2.stderr)
        self.assertIn("reusing production clippy JSON from the clippy step (0s cargo)", p2.stdout)
        self.assertEqual(len(self.calls()), 2, self.calls())

        self.log.unlink()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        cr = self.run_check("--base", self.base, "--lints-on-changed-lines", env_extra=env)
        self.assertEqual(cr.returncode, 0, cr.stdout + cr.stderr)
        self.assertEqual(len(self.calls()), 1, self.calls())
        self.assertIn("--all-targets", self.calls()[0])

    @_fork_case("ClippyChangedTests")
    def test_baseline_crate_row_change_narrows_ratchet_and_reuses_pass1_handoff(self) -> None:
        base_doc = json.dumps({"_doc": "t", "lints": ["unwrap_used"], "deny_lints": ["unwrap_used"],
                               "crates": {"pkg-a": {"unwrap_used": 2}, "pkg-b": {"unwrap_used": 1}}}) + "\n"
        self.write("cmux-tui/crates/hack/Cargo.toml", '[package]\nname = "cmux-workspace-hack"\n')
        self.write("cmux-tui/crates/hack/src/lib.rs", "\n")
        self.write(MODULE.BASELINE_PATH, base_doc)
        self.git("add", "-A")
        self.git("commit", "-qm", "baseline-and-hack")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.members["crates/hack"] = MODULE.HACK

        updated_a = json.dumps({"_doc": "t", "lints": ["unwrap_used"], "deny_lints": ["unwrap_used"],
                                "crates": {"pkg-a": {"unwrap_used": 1}, "pkg-b": {"unwrap_used": 1}}}) + "\n"
        self.write("cmux-tui/crates/a/src/lib.rs", "pub fn edited_with_baseline() {}\n")
        self.write(MODULE.BASELINE_PATH, updated_a)
        self.git("add", "-A")
        self.git("commit", "-qm", "edit-a-and-baseline")
        target = self.tmp / "baseline-target"
        target.mkdir()
        (target / ".cmux-clippy-workspace-seed").write_text("inputs\n")
        env = {"CARGO_TARGET_DIR": str(target)}
        p1 = self.run_check("--base", self.base, env_extra=env)
        self.assertEqual(p1.returncode, 0, p1.stdout + p1.stderr)
        out = self.tmp / "out" / "narrow-baseline.jsonl"
        p2 = self.run_check("--base", self.base, "--panic-ratchet", str(out), env_extra=env)
        self.assertEqual(p2.returncode, 0, p2.stdout + p2.stderr)
        self.assertIn("reusing production clippy JSON from the clippy step (0s cargo)", p2.stdout)
        self.assertEqual(len(self.calls()), 2, self.calls())

        self.assertIsNone(MODULE.baseline_change(
            base_doc,
            json.dumps({"_doc": "t", "lints": ["unwrap_used", "panic"], "deny_lints": ["unwrap_used"],
                        "crates": {"pkg-a": {"unwrap_used": 2}, "pkg-b": {"unwrap_used": 1}}}),
            {"pkg-a", "pkg-b"},
        ))
        self.assertEqual(MODULE.baseline_change(base_doc, updated_a, {"pkg-a", "pkg-b"}), {"pkg-a"})

def clippy_jsonl(hits: int, finished: bool = True, lint: str = "indexing_slicing",
                 file_name: str = "crates/acpmux/src/lib.rs", extra: tuple[str, ...] = ()) -> str:
    """A ratchet clippy run of the `acpmux` crate with `hits` hits of `lint` in `file_name` (each on
    its own line), plus one more in each file of `extra`."""
    lines = [{"reason": "compiler-artifact", "package_id": "path+file:///w/cmux-tui/crates/acpmux#0.1.0",
              "target": {"kind": ["lib"]}}]
    spans = [(file_name, line) for line in range(1, hits + 1)] + [(name, 1) for name in extra]
    lines += [{"reason": "compiler-message", "package_id": "path+file:///w/cmux-tui/crates/acpmux#0.1.0",
               "target": {"kind": ["lib"]},
               "message": {"code": {"code": f"clippy::{lint}"},
                           "spans": [{"is_primary": True, "file_name": name,
                                      "line_start": line, "column_start": 1}]}} for name, line in spans]
    lines.append({"reason": "build-finished", "success": finished})
    return "".join(json.dumps(line) + "\n" for line in lines)


class RatchetAgainstBaseTests(unittest.TestCase):
    """rust_panic_ratchet.py --base-clippy-json: the fast gates' rerun after a baseline row went down
    (#28182 landed six acpmux indexing hits over a row lowered after its own check ran) charges the
    change only for hits the base does not already have."""

    @classmethod
    def setUpClass(cls) -> None:
        if cls is RatchetAgainstBaseTests:
            _ensure_fork_pool("RatchetAgainstBaseTests")


    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        here = self.tmp / "scripts/cmux-next"
        here.mkdir(parents=True)
        (here / "rust_panic_ratchet.py").write_text(RATCHET.read_text())
        (self.tmp / "cmux-tui/crates/acpmux/src").mkdir(parents=True)
        lints = ["unwrap_used", "indexing_slicing", "arithmetic_side_effects"]
        (here / "rust-panic-baseline.json").write_text(json.dumps({"crates": {"acpmux": {
            "unwrap_used": 0, "indexing_slicing": 693, "arithmetic_side_effects": 10}}, "lints": lints}))

    def judge(self, head: str, base: str | None = None,
              cargo_log: Path | None = None) -> subprocess.CompletedProcess[str]:
        (self.tmp / "head.jsonl").write_text(head)
        args = ["--repo", str(self.tmp), "--clippy-json", str(self.tmp / "head.jsonl")]
        if cargo_log is not None:
            args += ["--cargo-log", str(cargo_log)]
        if base is not None:
            (self.tmp / "base.jsonl").write_text(base)
            args += ["--base-clippy-json", str(self.tmp / "base.jsonl")]
        return subprocess.run([sys.executable, str(self.tmp / "scripts/cmux-next/rust_panic_ratchet.py"), *args],
                              capture_output=True, text=True, cwd=self.tmp)

    @_fork_case("RatchetAgainstBaseTests")
    def test_hits_over_a_lowered_row_are_the_changes_when_the_base_is_at_its_row(self) -> None:
        # #28182's shape: the tip lowered 699 -> 693 and is at 693; the merge has the PR's six more.
        result = self.judge(clippy_jsonl(699), clippy_jsonl(693))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("acpmux: clippy::indexing_slicing 699 > baseline 693", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_base_already_over_its_row_is_the_bases_red(self) -> None:
        result = self.judge(clippy_jsonl(700), clippy_jsonl(700))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::warning title=rust panic ratchet (base red)::acpmux: clippy::indexing_slicing 700", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_hit_added_over_a_red_base_is_the_changes(self) -> None:
        result = self.judge(clippy_jsonl(702), clippy_jsonl(700))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("702 > baseline 693", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_base_run_that_did_not_finish_excuses_nothing(self) -> None:
        result = self.judge(clippy_jsonl(700), clippy_jsonl(700, finished=False))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("base clippy run did not finish", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_red_names_the_file_the_change_grew_before_the_bases_hits(self) -> None:
        # #37778's shape: one new hit in a file that sorts after 693 old ones; the list named only
        # the first 20 old ones, since a CI merge checkout has no origin/feat-cmux-next to diff.
        result = self.judge(clippy_jsonl(693, extra=("crates/acpmux/src/zz.rs",)), clippy_jsonl(693))
        self.assertEqual(result.returncode, 1, result.stderr)
        listed = [line.strip() for line in result.stderr.splitlines() if line.strip().startswith("crates/")]
        self.assertEqual(listed[0], "crates/acpmux/src/zz.rs:1:1", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_run_cargo_stopped_at_a_stale_lockfile_names_the_lockfile(self) -> None:
        # #42133: the JSON is empty because cargo refused the lockfile, not because a build broke.
        lock = self.tmp / "cmux-tui/Cargo.lock"
        (self.tmp / "cargo.log").write_text(f"error: cannot update the lock file {lock} because --locked was "
                                            "passed to prevent this\n")
        result = self.judge("", cargo_log=self.tmp / "cargo.log")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("::error title=rust panic ratchet (stale Cargo.lock)::cmux-tui/Cargo.lock does not match",
                      result.stderr)
        self.assertIn("`scripts/cmux-next/cargo-locks.py fix`", result.stderr)
        self.assertNotIn("partial build", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_each_of_cargos_spellings_of_a_stale_lockfile_names_the_lockfile(self) -> None:
        lock = self.tmp / "cmux-tui/Cargo.lock"
        for words in (f"cannot create the lock file {lock} because --locked was passed to prevent this",
                      f"the lock file {lock} needs to be updated but --locked was passed to prevent this"):
            with self.subTest(words=words):
                (self.tmp / "cargo.log").write_text(f"error: {words}\n")
                result = self.judge("", cargo_log=self.tmp / "cargo.log")
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("::error title=rust panic ratchet (stale Cargo.lock)::cmux-tui/Cargo.lock does not "
                              "match", result.stderr)
                self.assertNotIn("partial build", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_a_run_that_did_not_finish_for_another_reason_is_still_a_partial_build(self) -> None:
        (self.tmp / "cargo.log").write_text("error: could not compile `acpmux`\n")
        result = self.judge(clippy_jsonl(1, finished=False), cargo_log=self.tmp / "cargo.log")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("partial build", result.stderr)
        self.assertNotIn("stale Cargo.lock", result.stderr)

    @_fork_case("RatchetAgainstBaseTests")
    def test_without_a_base_run_every_count_over_the_row_is_red(self) -> None:
        self.assertEqual(self.judge(clippy_jsonl(700)).returncode, 1)
        self.assertEqual(self.judge(clippy_jsonl(693)).returncode, 0)



class SeedSelectionTest(unittest.TestCase):
    """--seed-members lints with_dependents(NAMES) with the pull request's arguments and never fails."""

    def test_lints_the_members_and_their_dependents(self) -> None:
        seen: list[list[str]] = []
        original = MODULE.run_clippy

        def fake(command, cwd, repo, text=None, hidden=frozenset(), env=None):
            seen.append(command)
            return MODULE.ClippyRun(101, [], None, [], 1, 0)

        MODULE.run_clippy = fake
        try:
            rc = MODULE.seed_selection(Path("/r"), "core, nope", {"crates/core": "core", "crates/app": "app",
                                                                  "crates/leaf": "leaf"},
                                       {"core": {"app"}}, ["--all-targets"], frozenset())
        finally:
            MODULE.run_clippy = original
        self.assertEqual(rc, 0)
        self.assertEqual(seen, [["cargo", "clippy", "--locked", "--keep-going", "-p", "app", "-p", "core",
                                 "--all-targets"]])

    def test_names_the_workspace_hack_as_a_seeded_pull_request_does(self) -> None:
        seen: list[list[str]] = []
        original = MODULE.run_clippy

        def fake(command, cwd, repo, text=None, hidden=frozenset(), env=None):
            seen.append(command)
            return MODULE.ClippyRun(0, [], None, [], 0, 0)

        MODULE.run_clippy = fake
        try:
            MODULE.seed_selection(Path("/r"), "core", {"crates/core": "core", "crates/app": "app",
                                                       "crates/hack": MODULE.HACK}, {"core": {"app"}},
                                  ["--all-targets"], frozenset())
        finally:
            MODULE.run_clippy = original
        self.assertEqual(seen, [["cargo", "clippy", "--locked", "--keep-going", "-p", "app", "-p", "core",
                                 "-p", MODULE.HACK, "--all-targets"]])



class Part0FeatureUnificationTests(unittest.TestCase):
    def test_part0_unifies_dev_dep_features_without_example_target_and_matches_handoff(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td).resolve()
            tui_dir = repo / "cmux-tui" / "crates" / "tui"
            core_dir = repo / "cmux-tui" / "crates" / "core"
            egress_dir = repo / "cmux-tui" / "crates" / "egress"
            mock_dir = repo / "cmux-tui" / "crates" / "mock"
            hack_dir = repo / "cmux-tui" / "crates" / MODULE.HACK
            for d in (tui_dir, core_dir, egress_dir, mock_dir, hack_dir):
                d.mkdir(parents=True)
            by_name = {
                "tui": {
                    "name": "tui",
                    "targets": [{"kind": ["bin"]}],
                    "features": {"default": ["egress"]},
                    "dependencies": [
                        {"name": "core", "path": str(core_dir), "kind": None, "features": [], "uses_default_features": True, "optional": False, "target": None},
                        {"name": "core", "path": str(core_dir), "kind": "dev", "features": ["bundled-identify"], "uses_default_features": True, "optional": False, "target": None},
                        {"name": "egress", "path": str(egress_dir), "kind": None, "features": [], "uses_default_features": True, "optional": False, "target": None},
                        {"name": "egress", "path": str(egress_dir), "kind": "dev", "features": ["capture"], "uses_default_features": True, "optional": False, "target": None},
                        {"name": "mock", "path": str(mock_dir), "kind": None, "features": [], "uses_default_features": True, "optional": False, "target": "cfg(unix)"},
                        {"name": "mock", "path": str(mock_dir), "kind": "dev", "features": ["mock-net"], "uses_default_features": True, "optional": False, "target": "cfg(unix)"},
                    ],
                },
                "core": {"name": "core", "targets": [{"kind": ["lib"]}], "features": {"bundled-identify": []}, "dependencies": []},
                "egress": {"name": "egress", "targets": [{"kind": ["lib"]}], "features": {"capture": []}, "dependencies": []},
                "mock": {"name": "mock", "targets": [{"kind": ["lib"]}], "features": {"mock-net": []}, "dependencies": []},
                MODULE.HACK: {"name": MODULE.HACK, "targets": [{"kind": ["lib"]}], "features": {}, "dependencies": []},
            }
            by_dir = {
                tui_dir.resolve(): "tui",
                core_dir.resolve(): "core",
                egress_dir.resolve(): "egress",
                mock_dir.resolve(): "mock",
                hack_dir.resolve(): MODULE.HACK,
            }
            MODULE._WORKSPACE_FEATURE_META[repo] = (by_name, by_dir)
            try:
                cmd = [
                    "cargo", "clippy", "--locked", "--keep-going",
                    "-p", "tui", "-p", MODULE.HACK,
                    "--all-targets", "--message-format=json", "--", "-W", "clippy::unwrap_used", *MODULE.CAP_LINTS,
                ]
                parts = MODULE.split_targets(cmd, {"tui"}, repo=repo, fuse_ratchet=True)
                self.assertEqual(len(parts), 2)
                prod, own_tests = parts
                self.assertIn("--features", prod)
                feats = prod[prod.index("--features") + 1].split(",")
                self.assertIn("core/bundled-identify", feats)
                # Duplicate normal+dev dep must not leak dev feature into Part 0 baseline
                self.assertIn("egress/capture", feats)
                if os.name == "posix":
                    self.assertIn("mock/mock-net", feats)
                # prod_handoff_spec strips --features so panic_ratchet handoff still matches -p packages
                spec = MODULE.prod_handoff_spec(prod, ["-W", "clippy::unwrap_used"])
                self.assertEqual(spec, (["-p", "tui", "-p", MODULE.HACK], ["--lib", "--bins", "--examples"]))
                self.assertNotIn("--features", own_tests)
            finally:
                MODULE._WORKSPACE_FEATURE_META.pop(repo, None)

    def test_target_matches_host(self) -> None:
        self.assertTrue(MODULE._target_matches_host(None))
        self.assertEqual(MODULE._target_matches_host("cfg(unix)"), os.name == "posix")
        self.assertEqual(MODULE._target_matches_host("cfg(windows)"), os.name == "nt")
        self.assertFalse(MODULE._target_matches_host("cfg(all(unix, target_arch = \"wasm32\"))"))
class ChangedLinesVerdictReportTest(unittest.TestCase):
    """--report-changed-lines-verdict / CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT=1 emits a single
    machine-readable verdict line without altering clippy-changed exit status or annotations."""

    def _run_report(self, lints: list[dict], *, touched: dict[str, set[int]], orphans: dict[str, set[str]] | None = None) -> str:
        import contextlib, io
        from unittest import mock

        out = io.StringIO()
        with mock.patch.object(MODULE, "changed_lines", return_value=touched), \
                mock.patch.object(MODULE, "orphan_names", return_value=orphans or {}), \
                contextlib.redirect_stdout(out):
            MODULE.report_changed_lines_verdict(Path("/repo"), "a" * 40, lints)
        return out.getvalue()

    def test_pass_when_all_lints_are_on_untouched_lines(self) -> None:
        lints = [{"file": "crates/a/src/lib.rs", "line": 10, "column": 1, "code": "clippy::needless_return", "message": "unneeded return"}]
        out = self._run_report(lints, touched={"crates/a/src/lib.rs": {20, 21}})
        self.assertEqual(out.strip(), "cmux-tui-clippy-changed: changed-lines-verdict: pass (0 own lint(s), 1 elsewhere)")
        self.assertNotIn("::error", out)

    def test_fail_when_lint_is_on_added_line_without_error_annotations(self) -> None:
        lints = [
            {"file": "crates/a/src/lib.rs", "line": 20, "column": 1, "code": "clippy::needless_return", "message": "unneeded return"},
            {"file": "crates/a/src/lib.rs", "line": 10, "column": 1, "code": "clippy::needless_return", "message": "other"},
        ]
        out = self._run_report(lints, touched={"crates/a/src/lib.rs": {20}})
        self.assertEqual(out.strip(), "cmux-tui-clippy-changed: changed-lines-verdict: fail (1 own lint(s))")
        self.assertNotIn("::error", out)

    def test_fail_when_lint_is_orphaned_by_deleted_use(self) -> None:
        lints = [{"file": "crates/a/src/lib.rs", "line": 3, "column": 1, "code": "dead_code", "message": "function `helper` is never used"}]
        out = self._run_report(lints, touched={}, orphans={"crates/a": {"helper"}})
        self.assertEqual(out.strip(), "cmux-tui-clippy-changed: changed-lines-verdict: fail (1 own lint(s))")

    def test_main_emits_verdict_via_env_without_failing_clippy_changed(self) -> None:
        import contextlib, io
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            lib = repo / "cmux-tui" / "crates" / "a" / "src" / "lib.rs"
            lib.parent.mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "a" / "Cargo.toml").write_text("[package]\nname = \"a\"\nversion = \"0.1.0\"\n")
            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                    check=True, capture_output=True, text=True,
                ).stdout.strip()
            git("init", "-q")
            lib.write_text("pub fn keep() {}\n")
            git("add", "-A")
            git("commit", "-q", "-m", "base")
            base_sha = git("rev-parse", "HEAD")
            lib.write_text("pub fn keep() {}\nfn f() {}\n")
            git("add", "-A")
            git("commit", "-q", "-m", "head")

            lint = {"file": "crates/a/src/lib.rs", "line": 2, "column": 1, "code": "dead_code", "message": "function `f` is never used"}
            fake_run = MODULE.ClippyRun(0, [], None, [lint], 0, 0)
            out = io.StringIO()
            with mock.patch.object(MODULE.fmt_changed, "packages", return_value={"crates/a"}), \
                    mock.patch.object(MODULE.fmt_changed, "touched", return_value={"crates/a"}), \
                    mock.patch.object(MODULE.fmt_changed, "changed", return_value=["crates/a/src/lib.rs"]), \
                    mock.patch.object(MODULE, "ratchet_flags", return_value=[]), \
                    mock.patch.object(MODULE, "workspace_of", return_value=({"crates/a": "a"}, {"a": set()}, {}, {}, {}, {})), \
                    mock.patch.object(MODULE, "run_split", return_value=fake_run), \
                    mock.patch.dict(os.environ, {"CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT": "1"}), \
                    contextlib.redirect_stdout(out):
                rc = MODULE.main(["--repo", str(repo), "--base", base_sha])
            # clippy-changed still passes (exit 0) and emits no ::error annotations,
            # while reporting changed-lines-verdict: fail so fast-compile-rust sees the own lint.
            self.assertEqual(rc, 0, out.getvalue())
            self.assertIn("cmux-tui-clippy-changed: changed-lines-verdict: fail (1 own lint(s))", out.getvalue())
            self.assertNotIn("::error", out.getvalue())

            # Untouched line lint -> pass verdict
            lint_old = {"file": "crates/a/src/lib.rs", "line": 1, "column": 1, "code": "dead_code", "message": "function `keep` is never used"}
            fake_pass = MODULE.ClippyRun(0, [], None, [lint_old], 0, 0)
            out2 = io.StringIO()
            with mock.patch.object(MODULE.fmt_changed, "packages", return_value={"crates/a"}), \
                    mock.patch.object(MODULE.fmt_changed, "touched", return_value={"crates/a"}), \
                    mock.patch.object(MODULE.fmt_changed, "changed", return_value=["crates/a/src/lib.rs"]), \
                    mock.patch.object(MODULE, "ratchet_flags", return_value=[]), \
                    mock.patch.object(MODULE, "workspace_of", return_value=({"crates/a": "a"}, {"a": set()}, {}, {}, {}, {})), \
                    mock.patch.object(MODULE, "run_split", return_value=fake_pass), \
                    mock.patch.dict(os.environ, {"CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT": "1"}), \
                    contextlib.redirect_stdout(out2):
                rc2 = MODULE.main(["--repo", str(repo), "--base", base_sha])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertIn("cmux-tui-clippy-changed: changed-lines-verdict: pass (0 own lint(s), 1 elsewhere)", out2.getvalue())

    def test_silent_fail_closed_when_base_empty_or_diff_fails(self) -> None:
        import contextlib, io
        from unittest import mock

        out1 = io.StringIO()
        with contextlib.redirect_stdout(out1):
            MODULE.report_changed_lines_verdict(Path("/repo"), "", [])
        self.assertEqual(out1.getvalue(), "")

        out2 = io.StringIO()
        with mock.patch.object(MODULE, "changed_lines", side_effect=subprocess.CalledProcessError(1, "git")), \
                contextlib.redirect_stdout(out2):
            MODULE.report_changed_lines_verdict(Path("/repo"), "a" * 40, [])
        self.assertEqual(out2.getvalue(), "")


class LockReachAndShallowVerdictTests(unittest.TestCase):
    """Regression tests for:
    1) Untouched Cargo.lock / workspace-manifest reached members only run Pass 0 (--lib --bins --examples)
       under the hack-seeded split, not Pass 1 (--tests --benches).
    2) Shallow checkouts (e.g. overflow runners) deepen commit-only history (--filter=tree:0) before
       discarding an ancestor R2 clippy base verdict."""

    def test_lock_reached_members_skip_pass1_tests_and_benches(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            def write(rel: str, content: str) -> None:
                path = repo / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)

            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                    check=True, capture_output=True, text=True,
                ).stdout.strip()

            manifest = (
                "[workspace]\n"
                "members = [\"crates/a\", \"crates/b\", \"crates/hack\"]\n"
                "[workspace.dependencies]\n"
                "serde = \"1\"\n"
            )
            write("cmux-tui/Cargo.toml", manifest)
            write("cmux-tui/crates/a/Cargo.toml", "[package]\nname = \"pkg-a\"\nversion = \"0.1.0\"\n")
            write("cmux-tui/crates/a/src/lib.rs", "pub fn a() {}\n")
            write("cmux-tui/crates/b/Cargo.toml", "[package]\nname = \"pkg-b\"\nversion = \"0.1.0\"\n[dependencies]\nserde = { workspace = true }\n")
            write("cmux-tui/crates/b/src/lib.rs", "pub fn b() {}\n")
            write("cmux-tui/crates/hack/Cargo.toml", f"[package]\nname = \"{MODULE.HACK}\"\nversion = \"0.1.0\"\n")
            write("cmux-tui/crates/hack/src/lib.rs", "")
            write("cmux-tui/Cargo.lock", lock())

            git("init", "-q")
            git("add", "-A")
            git("commit", "-q", "-m", "base")
            base = git("rev-parse", "HEAD")

            # Case 1: pkg-a source changes AND Cargo.lock bumps itoa (reaching pkg-b only via Cargo.lock).
            write("cmux-tui/crates/a/src/lib.rs", "pub fn a() -> u8 { 1 }\n")
            write("cmux-tui/Cargo.lock", lock(itoa="1.0.9"))
            git("add", "-A")
            git("commit", "-q", "-m", "pkg-a + lock")

            ws = {"cmux-tui/crates/a": "pkg-a", "cmux-tui/crates/b": "pkg-b", "cmux-tui/crates/hack": MODULE.HACK}
            uses = {"pkg-a": [], "pkg-b": [("serde", None)], MODULE.HACK: []}
            calls: list[list[str]] = []
            target_dir = repo / "target"
            target_dir.mkdir(parents=True, exist_ok=True)
            (target_dir / MODULE.SEED_MARKER).write_text("seed\n")

            def fake_run_clippy(cmd: list[str], cwd: Path, text_buf=None, hidden=frozenset(), soft=True, capture_handoff=None):
                calls.append(list(cmd))
                return MODULE.ClippyRun(0, [], None, [], 0, 0)

            from unittest import mock
            with mock.patch.dict(os.environ, {"CARGO_TARGET_DIR": str(target_dir)}), \
                    mock.patch.object(MODULE, "workspace_of", return_value=(ws, {n: set() for n in ws.values()}, uses, {}, {}, {})), \
                    mock.patch.object(MODULE, "ratchet_flags", return_value=[]), \
                    mock.patch.object(MODULE, "run_clippy", side_effect=fake_run_clippy):
                rc = MODULE.main(["--repo", str(repo), "--base", base])
            self.assertEqual(rc, 0)
            self.assertEqual(len(calls), 2, calls)
            prod, tests = calls
            self.assertIn("--lib", prod)
            self.assertIn("pkg-a", prod)
            self.assertIn("pkg-b", prod)
            self.assertIn(MODULE.HACK, prod)
            self.assertIn("--tests", tests)
            self.assertIn("pkg-a", tests)
            self.assertNotIn("pkg-b", tests)
            self.assertIn(MODULE.HACK, tests)

            # Case 2: Pure Cargo.lock bump (no source edits) runs only Pass 0 (--lib --bins --examples).
            base2 = git("rev-parse", "HEAD")
            write("cmux-tui/Cargo.lock", lock(itoa="1.0.10"))
            git("add", "-A")
            git("commit", "-q", "-m", "lock only")
            calls.clear()
            (target_dir / MODULE.SEED_MARKER).write_text("seed\n")
            with mock.patch.dict(os.environ, {"CARGO_TARGET_DIR": str(target_dir)}), \
                    mock.patch.object(MODULE, "workspace_of", return_value=(ws, {n: set() for n in ws.values()}, uses, {}, {}, {})), \
                    mock.patch.object(MODULE, "ratchet_flags", return_value=[]), \
                    mock.patch.object(MODULE, "run_clippy", side_effect=fake_run_clippy):
                rc2 = MODULE.main(["--repo", str(repo), "--base", base2])
            self.assertEqual(rc2, 0)
            self.assertEqual(len(calls), 1, calls)
            self.assertIn("--lib", calls[0])
            self.assertIn("pkg-b", calls[0])
            self.assertNotIn("--tests", calls[0])

    def test_trusted_base_reds_deepens_shallow_clone_for_ancestor_verdict(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            origin = root / "origin"
            shallow = root / "shallow"
            origin.mkdir()

            def git(repo: Path, *args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                    check=True, capture_output=True, text=True,
                ).stdout.strip()

            git(origin, "init", "-q", "-b", "main")
            (origin / "cmux-tui/crates/a/src").mkdir(parents=True)
            (origin / "cmux-tui/crates/a/Cargo.toml").write_text("[package]\nname = \"pkg-a\"\n")
            (origin / "cmux-tui/crates/a/src/lib.rs").write_text("pub fn a() {}\n")
            git(origin, "add", "-A")
            git(origin, "commit", "-q", "-m", "c1")
            verdict_sha = git(origin, "rev-parse", "HEAD")

            for idx in range(2, 6):
                (origin / "unrelated.txt").write_text(f"step {idx}\n")
                git(origin, "add", "-A")
                git(origin, "commit", "-q", "-m", f"c{idx}")
            base_sha = git(origin, "rev-parse", "HEAD")

            # Also create a future commit after base_sha on origin to ensure after-base verdicts stay rejected.
            (origin / "unrelated.txt").write_text("future\n")
            git(origin, "add", "-A")
            git(origin, "commit", "-q", "-m", "future")
            future_sha = git(origin, "rev-parse", "HEAD")
            git(origin, "checkout", "-q", base_sha)
            git(origin, "branch", "-f", "main", base_sha)
            git(origin, "checkout", "-q", "main")

            subprocess.run(
                ["git", "clone", "-q", "--depth=1", f"file://{origin}", str(shallow)],
                check=True,
            )
            self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")
            # Before deepening, shallow checkout does not know verdict_sha is an ancestor of base_sha.
            self.assertNotEqual(
                subprocess.run(
                    ["git", "-C", str(shallow), "merge-base", "--is-ancestor", verdict_sha, base_sha],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                ).returncode,
                0,
            )
            tree_oid = git(shallow, "rev-parse", f"{base_sha}:cmux-tui/crates/a")
            verdict_file = root / "verdict.json"
            verdict_file.write_text(json.dumps({
                "version": 1,
                "sha": verdict_sha,
                "complete": True,
                "red": {"pkg-a": {"inputs": {"cmux-tui/crates/a": tree_oid}, "files": ["crates/a/src/lib.rs"]}},
            }))
            from unittest import mock
            with mock.patch.dict(os.environ, {"CMUX_CLIPPY_BASE_VERDICT": str(verdict_file)}):
                reds, used_sha = MODULE.trusted_base_reds(shallow, base_sha, {"crates/a": "pkg-a"})
            self.assertEqual(used_sha, verdict_sha)
            self.assertIn("pkg-a", reds)

            # A verdict from after base_sha is still rejected even after deepening.
            verdict_file.write_text(json.dumps({
                "version": 1,
                "sha": future_sha,
                "complete": True,
                "red": {"pkg-a": {"inputs": {"cmux-tui/crates/a": tree_oid}, "files": ["crates/a/src/lib.rs"]}},
            }))
            with mock.patch.dict(os.environ, {"CMUX_CLIPPY_BASE_VERDICT": str(verdict_file)}):
                reds2, used_sha2 = MODULE.trusted_base_reds(shallow, base_sha, {"crates/a": "pkg-a"})
            self.assertEqual(reds2, {})
            self.assertEqual(used_sha2, "")

_FORK_CLASSES.update({"ClippyChangedTests": ClippyChangedTests, "RatchetAgainstBaseTests": RatchetAgainstBaseTests})


if __name__ == "__main__":
    unittest.main()
