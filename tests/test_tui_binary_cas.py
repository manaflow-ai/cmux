#!/usr/bin/env python3
"""Deterministic unit and workflow-wiring tests for per-binary crate-subgraph CAS.

Run: python3 -m unittest tests/test_tui_binary_cas.py
"""
from __future__ import annotations

import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import functools
import threading
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "tui_binary_cas.py"
BUILD_WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"

SPEC = importlib.util.spec_from_file_location("tui_binary_cas", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
cas = importlib.util.module_from_spec(SPEC)
sys.modules["tui_binary_cas"] = cas
SPEC.loader.exec_module(cas)


def _write(path: Path, text: str, executable: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if executable:
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_mini_repo(root: Path) -> Path:
    """Create a miniature multi-workspace repo mirroring cmux-tui's binary dependency graph."""
    _write(root / "cmux-tui" / "rust-toolchain.toml", '[toolchain]\nchannel = "1.95.0"\n')
    _write(root / ".cargo" / "config.toml", "[build]\n")
    _write(root / "scripts" / "ghostty-zig-version.sh", "#!/bin/sh\necho 0.14.0\n", executable=True)
    _write(root / "scripts" / "ci" / "cmux-tui-release-profile.sh", "#!/bin/sh\n", executable=True)
    _write(root / "scripts" / "ci" / "acpmux-build-features.sh", "#!/bin/sh\n", executable=True)
    _write(root / "scripts" / "ci" / "macos-cross.sh", "#!/bin/sh\n", executable=True)
    _write(root / "scripts" / "ci" / "macos_stubs.py", "# stubs\n")
    _write(root / "scripts" / "ci" / "macho_weaken.py", "# weaken\n")
    _write(root / "scripts" / "ci" / "macos-stubs" / "CoreFoundation.tbd", "tbd\n")
    _write(root / "ghostty-next" / "build.zig.zon", '.{ .version = "0.1.0" }\n')
    _write(root / "webviews" / "index.html", "<html>v1</html>\n")
    _write(root / "schemas" / "s.json", "{}\n")
    _write(root / "web" / "data" / "model-catalog" / "models.json", "[]\n")
    _write(root / "scripts" / "cmux-next" / "build-agent-pane-web.sh", "#!/bin/sh\n", executable=True)

    members = [
        "crates/cmux-tui",
        "crates/acpmux",
        "crates/acpmux-standalone",
        "crates/ghostty-vt-sys",
        "crates/cmux-holder",
        "crates/cmux-launch-preread",
        "crates/cmux-app-host",
        "crates/cmux-browser-host",
        "crates/cmux-relay",
        "crates/chatmux-relay",
        "crates/cmux-shared-json",
        "crates/cmux-cloud-wire",
    ]
    members_toml = ", ".join(f'"{m}"' for m in members)
    _write(
        root / "cmux-tui" / "Cargo.toml",
        f"""[workspace]
members = [{members_toml}]
resolver = "2"

[profile.release]
lto = "fat"
codegen-units = 1
""",
    )

    crates: dict[str, tuple[str, str]] = {
        "cmux-shared-json": ('[package]\nname = "cmux-shared-json"\nversion = "0.1.0"\n', "pub fn j() {}\n"),
        "cmux-cloud-wire": ('[package]\nname = "cmux-cloud-wire"\nversion = "0.1.0"\n', "pub fn w() {}\n"),
        "ghostty-vt-sys": ('[package]\nname = "ghostty-vt-sys"\nversion = "0.1.0"\n', "pub fn vt() {}\n"),
        "acpmux": (
            '[package]\nname = "acpmux"\nversion = "0.1.0"\n[dependencies]\nghostty-vt-sys = { path = "../ghostty-vt-sys" }\nacp-only-dep = "1.0.0"\n',
            'pub fn acp() -> &\'static str { "v1" }\n',
        ),
        "acpmux-standalone": (
            '[package]\nname = "acpmux-standalone"\nversion = "0.1.0"\n[[bin]]\nname = "acpmux-standalone"\npath = "src/main.rs"\n[dependencies]\nacpmux = { path = "../acpmux" }\n',
            "fn main() { let _ = acpmux::acp(); }\n",
        ),
        "cmux-tui": (
            '[package]\nname = "cmux-tui"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-tui"\npath = "src/main.rs"\n[[bin]]\nname = "cmux-tui-hook"\npath = "src/main.rs"\n[[bin]]\nname = "cmux-tui-host"\npath = "src/main.rs"\n[dependencies]\nacpmux = { path = "../acpmux" }\nghostty-vt-sys = { path = "../ghostty-vt-sys" }\n',
            "fn main() { let _ = acpmux::acp(); }\n",
        ),
        "cmux-holder": (
            '[package]\nname = "cmux-holder"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-holder"\npath = "src/main.rs"\n',
            "fn main() {}\n",
        ),
        "cmux-launch-preread": (
            '[package]\nname = "cmux-launch-preread"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-launch-preread"\npath = "src/main.rs"\n',
            "fn main() {}\n",
        ),
        "cmux-app-host": (
            '[package]\nname = "cmux-app-host"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-app-host"\npath = "src/main.rs"\n[dependencies]\ncmux-shared-json = { path = "../cmux-shared-json" }\n',
            "fn main() {}\n",
        ),
        "cmux-browser-host": (
            '[package]\nname = "cmux-browser-host"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-browser-host"\npath = "src/main.rs"\n[dependencies]\ncmux-shared-json = { path = "../cmux-shared-json" }\n',
            "fn main() {}\n",
        ),
        "cmux-relay": (
            '[package]\nname = "cmux-relay"\nversion = "0.1.0"\n[[bin]]\nname = "cmux-relay"\npath = "src/main.rs"\n',
            "fn main() {}\n",
        ),
        "chatmux-relay": (
            '[package]\nname = "chatmux-relay"\nversion = "0.1.0"\n[[bin]]\nname = "chatmux-relay"\npath = "src/main.rs"\n[dependencies]\ncmux-shared-json = { path = "../cmux-shared-json" }\n',
            "fn main() {}\n",
        ),
    }
    for name, (toml_text, rs_text) in crates.items():
        cdir = root / "cmux-tui" / "crates" / name
        _write(cdir / "Cargo.toml", toml_text)
        src_name = "main.rs" if "[[bin]]" in toml_text else "lib.rs"
        _write(cdir / "src" / src_name, rs_text)

    _write(
        root / "cmux-tui" / "Cargo.lock",
        """version = 4

[[package]]
name = "acp-only-dep"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[[package]]
name = "acpmux"
version = "0.1.0"
dependencies = [
 "acp-only-dep",
 "ghostty-vt-sys",
]

[[package]]
name = "acpmux-standalone"
version = "0.1.0"
dependencies = [
 "acpmux",
]

[[package]]
name = "cmux-tui"
version = "0.1.0"
dependencies = [
 "acpmux",
 "ghostty-vt-sys",
]

[[package]]
name = "cmux-holder"
version = "0.1.0"

[[package]]
name = "cmux-launch-preread"
version = "0.1.0"

[[package]]
name = "cmux-app-host"
version = "0.1.0"
dependencies = [
 "cmux-shared-json",
]

[[package]]
name = "cmux-browser-host"
version = "0.1.0"
dependencies = [
 "cmux-shared-json",
]

[[package]]
name = "cmux-relay"
version = "0.1.0"

[[package]]
name = "chatmux-relay"
version = "0.1.0"
dependencies = [
 "cmux-shared-json",
]

[[package]]
name = "cmux-shared-json"
version = "0.1.0"

[[package]]
name = "cmux-cloud-wire"
version = "0.1.0"

[[package]]
name = "ghostty-vt-sys"
version = "0.1.0"
""",
    )

    # Standalone workspace 1: cmux-cloud
    _write(
        root / "first-party-apps" / "cloud" / "server" / "Cargo.toml",
        """[package]
name = "cmux-cloud"
version = "0.1.0"
[workspace]
[[bin]]
name = "cmux-cloud"
path = "src/main.rs"
[dependencies]
cmux-cloud-wire = { path = "../../../cmux-tui/crates/cmux-cloud-wire" }
""",
    )
    _write(root / "first-party-apps" / "cloud" / "server" / "src" / "main.rs", "fn main() {}\n")
    _write(
        root / "first-party-apps" / "cloud" / "server" / "Cargo.lock",
        'version = 4\n\n[[package]]\nname = "cmux-cloud"\nversion = "0.1.0"\ndependencies = ["cmux-cloud-wire"]\n\n[[package]]\nname = "cmux-cloud-wire"\nversion = "0.1.0"\n',
    )

    # Standalone workspace 2: cmux-agent-screen-detection + cmux-sdk
    _write(root / "cmux-tui" / "bindings" / "rust" / "Cargo.toml", '[package]\nname = "cmux-sdk"\nversion = "1.0.0"\n')
    _write(root / "cmux-tui" / "bindings" / "rust" / "src" / "lib.rs", "pub fn sdk() {}\n")
    _write(
        root / "cmux-tui" / "bindings" / "examples" / "rust-agent-screen-detection" / "Cargo.toml",
        """[package]
name = "cmux-agent-screen-detection"
version = "0.1.0"
[workspace]
[dependencies]
cmux-sdk = { version = "=1.0.0", path = "../../rust" }
""",
    )
    _write(
        root / "cmux-tui" / "bindings" / "examples" / "rust-agent-screen-detection" / "src" / "main.rs",
        "fn main() {}\n",
    )
    _write(
        root / "cmux-tui" / "bindings" / "examples" / "rust-agent-screen-detection" / "Cargo.lock",
        'version = 4\n\n[[package]]\nname = "cmux-agent-screen-detection"\nversion = "0.1.0"\ndependencies = ["cmux-sdk"]\n\n[[package]]\nname = "cmux-sdk"\nversion = "1.0.0"\n',
    )
    return root


_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=1)
def _build_workflow_doc() -> dict:
    return yaml.load(BUILD_WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)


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


class TestPerBinaryCasIsolation(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is TestPerBinaryCasIsolation:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.repo = _make_mini_repo(Path(self._td.name) / "repo")

    def _keys(self, target: str = "aarch64-apple-darwin", **kwargs) -> dict[str, str]:
        cas._LOCK_PARSE_CACHE.clear()
        info = cas.compute_keys(
            repo_root=self.repo,
            target=target,
            use_cargo_metadata=False,
            use_git=False,
            **kwargs,
        )
        return {name: entry["key"] for name, entry in info.items()}

    @_fork_case("TestPerBinaryCasIsolation")
    def test_editing_acpmux_invalidates_only_acpmux_dependents(self) -> None:
        before = self._keys("aarch64-apple-darwin")
        self.assertEqual(len(before), 12)

        _write(self.repo / "cmux-tui" / "crates" / "acpmux" / "src" / "lib.rs", 'pub fn acp() -> &\'static str { "v2" }\n')
        after = self._keys("aarch64-apple-darwin")

        changed = {k for k in before if before[k] != after[k]}
        unchanged = {k for k in before if before[k] == after[k]}

        self.assertEqual(changed, {"acpmux-standalone", "cmux-tui", "cmux-tui-hook", "cmux-tui-host"})
        self.assertEqual(
            unchanged,
            {
                "cmux-holder",
                "cmux-launch-preread",
                "cmux-app-host",
                "cmux-browser-host",
                "cmux-cloud",
                "cmux-agent-screen-detection",
                "cmux-relay",
                "chatmux-relay",
            },
        )

    @_fork_case("TestPerBinaryCasIsolation")
    def test_editing_cmux_tui_only_keeps_acpmux_and_companions_cached(self) -> None:
        before = self._keys("aarch64-apple-darwin")
        _write(self.repo / "cmux-tui" / "crates" / "cmux-tui" / "src" / "main.rs", "fn main() { /* edited */ }\n")
        after = self._keys("aarch64-apple-darwin")

        changed = {k for k in before if before[k] != after[k]}
        self.assertEqual(changed, {"cmux-tui", "cmux-tui-hook", "cmux-tui-host"})
        self.assertEqual(before["acpmux-standalone"], after["acpmux-standalone"])
        self.assertEqual(len(before) - len(changed), 9)

    @_fork_case("TestPerBinaryCasIsolation")
    def test_editing_cmux_cloud_invalidates_only_cmux_cloud(self) -> None:
        before = self._keys("aarch64-apple-darwin")
        _write(self.repo / "first-party-apps" / "cloud" / "server" / "src" / "main.rs", "fn main() { /* v2 */ }\n")
        after = self._keys("aarch64-apple-darwin")

        changed = {k for k in before if before[k] != after[k]}
        self.assertEqual(changed, {"cmux-cloud"})
        self.assertEqual(len(before) - len(changed), 11)

    @_fork_case("TestPerBinaryCasIsolation")
    def test_editing_acpmux_only_lockfile_dep_leaves_companions_cached(self) -> None:
        before = self._keys("aarch64-apple-darwin")
        lock = self.repo / "cmux-tui" / "Cargo.lock"
        lock.write_text(lock.read_text(encoding="utf-8").replace("a" * 64, "b" * 64), encoding="utf-8")
        after = self._keys("aarch64-apple-darwin")

        changed = {k for k in before if before[k] != after[k]}
        self.assertEqual(changed, {"acpmux-standalone", "cmux-tui", "cmux-tui-hook", "cmux-tui-host"})

    @_fork_case("TestPerBinaryCasIsolation")
    def test_editing_ghostty_invalidates_only_ghostty_dependents(self) -> None:
        before = self._keys("aarch64-apple-darwin")
        _write(self.repo / "ghostty-next" / "build.zig.zon", '.{ .version = "0.2.0" }\n')
        after = self._keys("aarch64-apple-darwin")

        changed = {k for k in before if before[k] != after[k]}
        self.assertEqual(changed, {"acpmux-standalone", "cmux-tui", "cmux-tui-hook", "cmux-tui-host"})

    @_fork_case("TestPerBinaryCasIsolation")
    def test_toolchain_or_target_or_profile_change_invalidates_all_binaries(self) -> None:
        base = self._keys("aarch64-apple-darwin", release_profile="nightly")
        x64 = self._keys("x86_64-apple-darwin", release_profile="nightly")
        rel = self._keys("aarch64-apple-darwin", release_profile="release")
        for name in base:
            self.assertNotEqual(base[name], x64[name])
            self.assertNotEqual(base[name], rel[name])

        _write(self.repo / "cmux-tui" / "rust-toolchain.toml", '[toolchain]\nchannel = "1.96.0"\n')
        bumped = self._keys("aarch64-apple-darwin", release_profile="nightly")
        for name in base:
            self.assertNotEqual(base[name], bumped[name])


class TestProbeSaveAndCargoShimRoundtrip(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is TestProbeSaveAndCargoShimRoundtrip:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name)
        self.repo = _make_mini_repo(self.tmp / "repo")
        self.store = self.tmp / "cas-store"
        self.real_cargo_log = self.tmp / "real-cargo.log"
        self.fake_cargo = self.tmp / "real-bin" / "cargo"
        _write(
            self.fake_cargo,
            f"""#!/usr/bin/env bash
set -euo pipefail
echo "CARGO $*" >> {json.dumps(str(self.real_cargo_log))}
target=""
bins=()
manifest=""
while (($#)); do
  case "$1" in
    --target) target="$2"; shift ;;
    --bin) bins+=("$2"); shift ;;
    --manifest-path) manifest="$2"; shift ;;
  esac
  shift
done
if ((${{#bins[@]}} == 0)) && [[ "$manifest" == *rust-agent-screen-detection/Cargo.toml ]]; then
  bins=(cmux-agent-screen-detection)
fi
out="${{CARGO_TARGET_DIR:-$PWD/target}}/$target/release"
mkdir -p "$out"
for b in "${{bins[@]}}"; do
  printf 'built:%s:%s\\n' "$b" "${{BUILD_GEN:-1}}" > "$out/$b"
  chmod +x "$out/$b"
done
""",
            executable=True,
        )

    def _run_all_invocations(self, shim_dir: Path | None, target_dir: Path, build_gen: str) -> None:
        env = {
            **os.environ,
            "CARGO_TARGET_DIR": str(target_dir),
            "BUILD_GEN": build_gen,
            "PATH": f"{shim_dir}:{self.fake_cargo.parent}:{os.environ['PATH']}"
            if shim_dir
            else f"{self.fake_cargo.parent}:{os.environ['PATH']}",
        }
        t = "aarch64-apple-darwin"
        commands = [
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-tui", "--bin", "cmux-tui", "--bin", "cmux-tui-hook", "--bin", "cmux-tui-host"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-holder", "--bin", "cmux-holder"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-launch-preread", "--bin", "cmux-launch-preread"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-app-host", "--bin", "cmux-app-host"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-browser-host", "--bin", "cmux-browser-host"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "cmux-relay", "--bin", "cmux-relay"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "chatmux-relay", "--bin", "chatmux-relay"],
            ["cargo", "build", "--release", "--locked", "--target", t, "-p", "acpmux-standalone", "--bin", "acpmux-standalone"],
            ["cargo", "build", "--release", "--locked", "--target", t, "--bin", "cmux-cloud"],
            ["cargo", "build", "--release", "--locked", "--target", t, "--manifest-path", "bindings/examples/rust-agent-screen-detection/Cargo.toml"],
        ]
        for cmd in commands:
            subprocess.run(cmd, cwd=self.repo / "cmux-tui", env=env, check=True, capture_output=True, text=True)

    @_fork_case("TestProbeSaveAndCargoShimRoundtrip")
    def test_red_to_green_acpmux_edit_skips_8_of_12_binaries_on_warm_run(self) -> None:
        t = "aarch64-apple-darwin"
        # Run 1 (cold): 0/12 hits -> compiles all 10 cargo groups and saves to CAS store.
        state1_path = self.tmp / "run1" / "state.json"
        target1 = self.tmp / "run1" / "target"
        state1 = cas.probe_cas(
            repo_root=self.repo,
            target=t,
            state_file=state1_path,
            cas_dir=self.tmp / "run1" / "cas",
            target_dir=target1,
            local_store=self.store,
            use_cargo_metadata=False,
            use_git=False,
        )
        self.assertEqual(len(state1["hits"]), 0)
        self.assertEqual(len(state1["misses"]), 12)

        self._run_all_invocations(None, target1, build_gen="gen1")
        self.assertEqual(len(self.real_cargo_log.read_text(encoding="utf-8").splitlines()), 10)

        saved1 = cas.save_cas(
            repo_root=self.repo,
            state_file=state1_path,
            target_dir=target1,
            build_commit="1" * 40,
            work_dir=self.tmp / "run1" / "save-work",
            local_store=self.store,
        )
        self.assertEqual(len(saved1["saved"]), 12)
        self.assertEqual(saved1["failed"], {})

        # Edit 1 line in acpmux/src/lib.rs.
        _write(self.repo / "cmux-tui" / "crates" / "acpmux" / "src" / "lib.rs", 'pub fn acp() -> &\'static str { "v2" }\n')
        self.real_cargo_log.write_text("", encoding="utf-8")

        # Run 2 (warm): 8/12 hits restored immediately, cargo-shim skips 8/10 cargo invocations!
        state2_path = self.tmp / "run2" / "state.json"
        target2 = self.tmp / "run2" / "target"
        shim_dir = self.tmp / "run2" / "shim"
        state2 = cas.probe_cas(
            repo_root=self.repo,
            target=t,
            state_file=state2_path,
            cas_dir=self.tmp / "run2" / "cas",
            target_dir=target2,
            local_store=self.store,
            use_cargo_metadata=False,
            use_git=False,
        )
        self.assertEqual(len(state2["hits"]), 8)
        self.assertEqual(set(state2["misses"]), {"acpmux-standalone", "cmux-tui", "cmux-tui-hook", "cmux-tui-host"})
        cas.install_shim(SCRIPT, state2_path, shim_dir, real_cargo=str(self.fake_cargo))

        self._run_all_invocations(shim_dir, target2, build_gen="gen2")
        invocations = self.real_cargo_log.read_text(encoding="utf-8").splitlines()
        # ONLY the 2 acpmux-dependent cargo invocations ran real cargo!
        self.assertEqual(len(invocations), 2, invocations)
        self.assertTrue(any("--bin cmux-tui" in ln for ln in invocations))
        self.assertTrue(any("--bin acpmux-standalone" in ln for ln in invocations))
        # Cached companions carry gen1 bytes; recompiled binaries carry gen2 bytes!
        self.assertEqual((target2 / t / "release" / "cmux-holder").read_text(encoding="utf-8"), "built:cmux-holder:gen1\n")
        self.assertEqual((target2 / t / "release" / "cmux-cloud").read_text(encoding="utf-8"), "built:cmux-cloud:gen1\n")
        self.assertEqual((target2 / t / "release" / "acpmux-standalone").read_text(encoding="utf-8"), "built:acpmux-standalone:gen2\n")
        self.assertEqual((target2 / t / "release" / "cmux-tui").read_text(encoding="utf-8"), "built:cmux-tui:gen2\n")

    @_fork_case("TestProbeSaveAndCargoShimRoundtrip")
    def test_tampered_cas_entry_fails_closed(self) -> None:
        t = "aarch64-apple-darwin"
        state_path = self.tmp / "t1" / "state.json"
        target_dir = self.tmp / "t1" / "target"
        cas.probe_cas(
            repo_root=self.repo,
            target=t,
            state_file=state_path,
            cas_dir=self.tmp / "t1" / "cas",
            target_dir=target_dir,
            local_store=self.store,
            binaries=["cmux-holder"],
            use_cargo_metadata=False,
            use_git=False,
        )
        _write(target_dir / t / "release" / "cmux-holder", "legit-bytes\n", executable=True)
        cas.save_cas(
            repo_root=self.repo,
            state_file=state_path,
            target_dir=target_dir,
            build_commit="2" * 40,
            work_dir=self.tmp / "t1" / "save",
            local_store=self.store,
        )
        # Tamper with stored binary bytes in CAS store.
        key = json.loads(state_path.read_text(encoding="utf-8"))["keys"]["cmux-holder"]
        _write(self.store / key / "files" / "bin" / "cmux-holder", "tampered-bytes\n", executable=True)

        state2 = cas.probe_cas(
            repo_root=self.repo,
            target=t,
            state_file=self.tmp / "t2" / "state.json",
            cas_dir=self.tmp / "t2" / "cas",
            target_dir=self.tmp / "t2" / "target",
            local_store=self.store,
            binaries=["cmux-holder"],
            use_cargo_metadata=False,
            use_git=False,
        )
        self.assertEqual(state2["hits"], {})
        self.assertEqual(state2["misses"], ["cmux-holder"])


class TestRealWorkspaceGraphIsolation(unittest.TestCase):
    """Verify the real cmux-tui multi-workspace crate graph isolates companions from acpmux."""

    @classmethod
    def setUpClass(cls):
        if cls is TestRealWorkspaceGraphIsolation:
            _ensure_fork_pool()


    @_fork_case("TestRealWorkspaceGraphIsolation")
    def test_real_workspace_companions_do_not_depend_on_acpmux_or_ghostty(self) -> None:
        graph = cas.CrateGraph(ROOT, use_cargo_metadata=True)
        specs = cas.binaries_for_target(ROOT, "aarch64-apple-darwin")
        independent_of_acpmux = []
        depends_on_acpmux = []
        for spec in specs:
            crates = graph.transitive_crates(spec.manifest, spec.package)
            if "acpmux" in crates:
                depends_on_acpmux.append(spec.binary)
            else:
                independent_of_acpmux.append(spec.binary)
                self.assertNotIn("ghostty-vt-sys", crates, f"{spec.binary} unexpectedly depends on ghostty-vt-sys")

        self.assertEqual(set(depends_on_acpmux), {"acpmux-standalone", "cmux-tui", "cmux-tui-hook", "cmux-tui-host"})
        for companion in (
            "cmux-holder",
            "cmux-app-host",
            "cmux-browser-host",
            "cmux-cloud",
            "cmux-agent-screen-detection",
            "cmux-relay",
            "chatmux-relay",
        ):
            self.assertIn(companion, independent_of_acpmux)
        self.assertGreaterEqual(len(independent_of_acpmux), 7)


class TestBuildPackageWorkflowCasWiring(unittest.TestCase):
    """Guard tests ensuring cmux-tui-build-package.yml wires per-binary CAS safely."""

    @classmethod
    def setUpClass(cls):
        if cls is TestBuildPackageWorkflowCasWiring:
            _ensure_fork_pool()


    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        doc = _build_workflow_doc()
        self.steps = doc["jobs"]["build"]["steps"]
        self.by_name = {s.get("name"): s for s in self.steps}
        self.names = [s.get("name") for s in self.steps]

    @_fork_case("TestBuildPackageWorkflowCasWiring")
    def test_probe_precedes_every_compile_step_and_respects_stored_hit(self) -> None:
        probe_idx = self.names.index("Probe and restore per-binary CAS from R2")
        darwin_cross_idx = self.names.index("Install the macOS cross toolchain")
        self.assertLess(darwin_cross_idx, probe_idx)
        probe = self.steps[probe_idx]
        self.assertEqual(probe.get("id"), "bin-cas-probe")
        self.assertIn("steps.stored.outputs.hit != 'true'", str(probe.get("if", "")))
        self.assertIn("inputs.package_npm != true", str(probe.get("if", "")))
        self.assertIn("scripts/cmux-next/tui_binary_cas.py probe", probe["run"])

        compile_steps = (
            "Build cmux-tui (native)",
            "Build cmux-tui (Linux cross)",
            "Build cmux-tui (macOS cross)",
            "Build cmux-cloud app server",
            "Build cmux-browser-host",
            "Build the bundled agent screen-detection plugin",
            "Build the macOS binaries on Linux (no Apple SDK)",
            "Build agent screen-detection plugin",
        )
        for name in compile_steps:
            with self.subTest(step=name):
                idx = self.names.index(name)
                self.assertLess(probe_idx, idx)
                step = self.steps[idx]
                self.assertEqual(step["env"]["TUI_BIN_CAS_SHIM_DIR"], "${{ steps.bin-cas-probe.outputs.shim_dir }}")
                self.assertIn('export PATH="$TUI_BIN_CAS_SHIM_DIR:$PATH"', step["run"])

    @_fork_case("TestBuildPackageWorkflowCasWiring")
    def test_save_runs_only_on_feat_cmux_next_non_pr_before_cargo_strip(self) -> None:
        save_idx = self.names.index("Save per-binary CAS artifacts to R2")
        strip_idx = self.names.index("Strip the workspace's own output before the R2 save")
        stage_idx = self.names.index("Stage binary")
        self.assertGreater(save_idx, stage_idx)
        self.assertLess(save_idx, strip_idx)
        cond = str(self.steps[save_idx].get("if", ""))
        for required in (
            "success()",
            "github.ref == 'refs/heads/feat-cmux-next'",
            "github.event_name != 'pull_request'",
            "steps.stored.outputs.hit != 'true'",
            "steps.bin-cas-probe.outputs.misses != ''",
        ):
            self.assertIn(required, cond)


_FORK_CLASSES.update({"TestPerBinaryCasIsolation": TestPerBinaryCasIsolation, "TestProbeSaveAndCargoShimRoundtrip": TestProbeSaveAndCargoShimRoundtrip, "TestRealWorkspaceGraphIsolation": TestRealWorkspaceGraphIsolation, "TestBuildPackageWorkflowCasWiring": TestBuildPackageWorkflowCasWiring})


if __name__ == "__main__":
    unittest.main(verbosity=2)
