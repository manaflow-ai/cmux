#!/usr/bin/env python3
"""Unit tests proving ios_ffi_cache.path_packages() resolves local path packages without cargo fetch.

Covers legacy (cmux-next-ios/rust) and joined (cmux-tui, RFD 0240) Cargo workspaces, workspace
inheritance, optional-dependency feature activation (default, dep:, pkg/feat, pkg?/feat),
dev-dependency rules, [patch.*] path overrides (direct and transitive through Cargo.lock),
out-of-sync Cargo.lock fallback, outside-repo errors, and cold-slot key latency (<1 s).
"""
from __future__ import annotations

import json
import multiprocessing.util
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ios_ffi_cache  # noqa: E402


def write_file(path: pathlib.Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_FFI_GIT_TPL: pathlib.Path | None = None
_FFI_GIT_TPL_PID: int | None = None


def _ensure_ffi_git_tpl() -> pathlib.Path:
    global _FFI_GIT_TPL, _FFI_GIT_TPL_PID
    if _FFI_GIT_TPL is not None and _FFI_GIT_TPL.exists():
        return _FFI_GIT_TPL
    tpl = pathlib.Path(tempfile.mkdtemp(prefix="ios-ffi-git-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-C", str(tpl), "-c", "core.hooksPath=/dev/null", "init", "-q", "--template="], check=True, env=env)
    cfg = tpl / ".git" / "config"
    cfg.write_text(
        cfg.read_text(encoding="utf-8")
        + f"[user]\n\temail = ci@example.com\n\tname = CI\n[core]\n\thooksPath = {os.devnull}\n[commit]\n\tgpgsign = false\n",
        encoding="utf-8",
    )
    _FFI_GIT_TPL = tpl
    _FFI_GIT_TPL_PID = owner_pid
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_ffi_git_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


def init_git_repo(repo: pathlib.Path) -> None:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    shutil.copytree(_ensure_ffi_git_tpl() / ".git", repo / ".git")
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env)
    subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True, env=env)


def has_cargo() -> bool:
    return shutil.which("cargo") is not None


class IosFfiCacheNoColdFetchTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="ios-ffi-no-cold-fetch."))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def _poison_cargo_bin(self) -> tuple[pathlib.Path, pathlib.Path]:
        """Return (bin_dir, log_file) where `cargo` fails immediately and logs if ever called."""
        bin_dir = self.tmp / "poison-bin"
        bin_dir.mkdir(exist_ok=True)
        log_file = self.tmp / "cargo-calls.log"
        cargo = bin_dir / "cargo"
        cargo.write_text(
            f"#!/bin/sh\necho \"$*\" >> {log_file}\necho 'poison cargo invoked!' >&2\nexit 99\n",
            encoding="utf-8",
        )
        cargo.chmod(0o755)
        return bin_dir, log_file

    def _cargo_metadata_ground_truth(self, repo: pathlib.Path, cargo_root: pathlib.Path, joined: bool) -> list[str]:
        subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=cargo_root, check=True, capture_output=True)
        p = subprocess.run(
            ["cargo", "metadata", "--format-version", "1", "--locked", "--offline"],
            cwd=cargo_root,
            check=True,
            capture_output=True,
            text=True,
        )
        meta = json.loads(p.stdout)
        packages = meta.get("packages", [])
        if joined:
            by_id = {pkg["id"]: pkg for pkg in packages}
            nodes = {node["id"]: node for node in (meta.get("resolve") or {}).get("nodes", [])}
            start = [i for i, pkg in by_id.items() if pkg["name"] == ios_ffi_cache.FFI_PACKAGE]
            built, todo = set(), list(start)
            while todo:
                pid = todo.pop()
                if pid in built:
                    continue
                built.add(pid)
                for dep in (nodes.get(pid) or {}).get("deps", []):
                    if any(k.get("kind") in (None, "build") for k in dep.get("dep_kinds") or [{}]):
                        todo.append(dep["pkg"])
            packages = [by_id[pid] for pid in built]
        real = repo.resolve()
        return sorted(
            {
                pathlib.Path(pkg["manifest_path"]).resolve().parent.relative_to(real).as_posix()
                for pkg in packages
                if pkg.get("source") is None
            }
        )

    @unittest.skipUnless(has_cargo(), "cargo not installed")
    def test_legacy_workspace_parity_with_cargo_metadata_and_zero_cargo_calls(self) -> None:
        repo = self.tmp / "repo-legacy"
        ws = repo / "cmux-next-ios/rust"
        # Legacy workspace with literal + glob members, excluded dir, workspace deps,
        # external workspace deps (cmux-tui), dev-deps, optional deps (enabled vs disabled),
        # build-deps, and target deps.
        write_file(
            ws / "Cargo.toml",
            """[workspace]
resolver = "2"
members = ["crates/*"]
exclude = ["crates/excluded-crate"]

[workspace.dependencies]
shared-core = { path = "../../cmux-tui/crates/shared-core" }
layout-dev = { path = "../../cmux-tui/crates/layout-dev" }
opt-enabled = { path = "../../cmux-tui/crates/opt-enabled" }
opt-disabled = { path = "../../cmux-tui/crates/opt-disabled" }
""",
        )
        write_file(
            ws / "crates/cmux-mobile-link-ffi/Cargo.toml",
            """[package]
name = "cmux-mobile-link-ffi"
version = "0.1.0"
edition = "2021"

[features]
default = ["enable-opt", "weak-check"]
enable-opt = ["dep:opt-enabled", "shared-core/extra"]
weak-check = ["opt-enabled?/subfeat"]

[dependencies]
shared-core = { workspace = true }
opt-enabled = { workspace = true, optional = true }
opt-disabled = { workspace = true, optional = true }

[build-dependencies]
build-helper = { path = "../../../../cmux-tui/crates/build-helper" }

[target.'cfg(target_os = "ios")'.dependencies]
ios-only = { path = "../../../../cmux-tui/crates/ios-only" }

[dev-dependencies]
layout-dev = { workspace = true }
""",
        )
        write_file(ws / "crates/cmux-mobile-link-ffi/src/lib.rs", "")

        write_file(
            ws / "crates/excluded-crate/Cargo.toml",
            '[package]\nname = "excluded-crate"\nversion = "0.1.0"\nedition = "2021"\n',
        )
        write_file(ws / "crates/excluded-crate/src/lib.rs", "")

        # cmux-tui workspace holding external crates with workspace inheritance
        write_file(
            repo / "cmux-tui/Cargo.toml",
            """[workspace]
resolver = "2"
members = ["crates/*"]

[workspace.dependencies]
transitive-from-tui = { path = "crates/transitive-from-tui" }
feature-gated-child = { path = "crates/feature-gated-child" }
""",
        )
        write_file(
            repo / "cmux-tui/crates/shared-core/Cargo.toml",
            """[package]
name = "shared-core"
version = "0.1.0"
edition = "2021"

[features]
extra = ["dep:feature-gated-child"]

[dependencies]
transitive-from-tui = { workspace = true }
feature-gated-child = { workspace = true, optional = true }

[dev-dependencies]
non-member-dev-ignored = { path = "../non-member-dev-ignored" }
""",
        )
        write_file(repo / "cmux-tui/crates/shared-core/src/lib.rs", "")

        write_file(
            repo / "cmux-tui/crates/opt-enabled/Cargo.toml",
            """[package]
name = "opt-enabled"
version = "0.1.0"
edition = "2021"

[features]
subfeat = ["dep:weak-child"]

[dependencies]
weak-child = { path = "../weak-child", optional = true }
""",
        )
        write_file(repo / "cmux-tui/crates/opt-enabled/src/lib.rs", "")

        for name in (
            "layout-dev",
            "opt-disabled",
            "build-helper",
            "ios-only",
            "transitive-from-tui",
            "feature-gated-child",
            "weak-child",
            "non-member-dev-ignored",
            "unused-mac-crate",
        ):
            write_file(
                repo / f"cmux-tui/crates/{name}/Cargo.toml",
                f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n',
            )
            write_file(repo / f"cmux-tui/crates/{name}/src/lib.rs", "")

        expected = self._cargo_metadata_ground_truth(repo, ws, joined=False)
        self.assertIn("cmux-tui/crates/layout-dev", expected)
        self.assertIn("cmux-tui/crates/feature-gated-child", expected)
        self.assertIn("cmux-tui/crates/weak-child", expected)
        self.assertNotIn("cmux-tui/crates/opt-disabled", expected)
        self.assertNotIn("cmux-tui/crates/non-member-dev-ignored", expected)
        self.assertNotIn("cmux-next-ios/rust/crates/excluded-crate", expected)

        init_git_repo(repo)
        # Compute ground-truth key via cargo first
        with mock.patch.dict(
            os.environ,
            {"CMUX_IOS_FFI_TOOLCHAIN": "rustc 1.91.0\nXcode 27.2", "CARGO_HOME": str(self.tmp / "ch-empty")},
        ):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            with mock.patch.object(
                ios_ffi_cache, "_path_packages_local", side_effect=ios_ffi_cache._LocalResolveFallback("force")
            ):
                key_via_cargo, _, _ = ios_ffi_cache.compute_key(repo)

        # Now poison cargo on PATH and use an empty CARGO_HOME: zero cargo calls allowed!
        poison_bin, log_file = self._poison_cargo_bin()
        clean_env = {
            "PATH": f"{poison_bin}:/usr/bin:/bin",
            "CARGO_HOME": str(self.tmp / "ch-cold"),
            "CMUX_IOS_FFI_TOOLCHAIN": "rustc 1.91.0\nXcode 27.2",
        }
        with mock.patch.dict(os.environ, clean_env, clear=False):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            t0 = time.perf_counter()
            got = ios_ffi_cache.path_packages(repo)
            key_local, _, _ = ios_ffi_cache.compute_key(repo)
            elapsed = time.perf_counter() - t0

        self.assertEqual(got, expected)
        self.assertEqual(key_local, key_via_cargo)
        self.assertFalse(log_file.exists(), "cargo must not be invoked on local resolution")
        self.assertLess(elapsed, 1.0, f"cold-slot key took {elapsed:.3f}s, expected < 1.0s")

    @unittest.skipUnless(has_cargo(), "cargo not installed")
    def test_joined_workspace_parity_excludes_dev_deps_and_unrelated_members(self) -> None:
        repo = self.tmp / "repo-joined"
        tui = repo / "cmux-tui"
        write_file(
            tui / "Cargo.toml",
            """[workspace]
resolver = "2"
members = [
    "crates/shared-dep",
    "crates/build-dep",
    "crates/dev-only-dep",
    "crates/mac-unrelated",
    "../cmux-next-ios/rust/crates/cmux-mobile-link-ffi",
]

[workspace.dependencies]
shared-dep = { path = "crates/shared-dep" }
build-dep = { path = "crates/build-dep" }
dev-only-dep = { path = "crates/dev-only-dep" }
""",
        )
        write_file(
            repo / "cmux-next-ios/rust/Cargo.toml",
            '[package]\nname = "cmux-ios-anchor"\nversion = "0.1.0"\nedition = "2021"\nworkspace = "../../cmux-tui"\n',
        )
        write_file(
            repo / "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",
            """[package]
name = "cmux-mobile-link-ffi"
version = "0.1.0"
edition = "2021"
workspace = "../../../../cmux-tui"

[dependencies]
shared-dep = { workspace = true }

[build-dependencies]
build-dep = { workspace = true }

[dev-dependencies]
dev-only-dep = { workspace = true }
""",
        )
        write_file(repo / "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/lib.rs", "")

        for name in ("shared-dep", "build-dep", "dev-only-dep", "mac-unrelated"):
            write_file(
                tui / f"crates/{name}/Cargo.toml",
                f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n',
            )
            write_file(tui / f"crates/{name}/src/lib.rs", "")

        expected = self._cargo_metadata_ground_truth(repo, tui, joined=True)
        self.assertEqual(
            expected,
            [
                "cmux-next-ios/rust/crates/cmux-mobile-link-ffi",
                "cmux-tui/crates/build-dep",
                "cmux-tui/crates/shared-dep",
            ],
        )

        poison_bin, log_file = self._poison_cargo_bin()
        with mock.patch.dict(
            os.environ, {"PATH": f"{poison_bin}:/usr/bin:/bin", "CARGO_HOME": str(self.tmp / "ch-cold")}
        ):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            got = ios_ffi_cache.path_packages(repo)

        self.assertEqual(got, expected)
        self.assertFalse(log_file.exists(), "cargo must not be invoked for joined workspace local resolution")

    def test_joined_workspace_transitive_patch_through_locked_registry_crate(self) -> None:
        """A [patch.crates-io] path crate reached only via a registry crate in Cargo.lock is still found."""
        repo = self.tmp / "repo-patch"
        tui = repo / "cmux-tui"
        write_file(
            tui / "Cargo.toml",
            """[workspace]
resolver = "2"
members = [
    "crates/mac-only",
    "../cmux-next-ios/rust/crates/cmux-mobile-link-ffi",
]

[patch.crates-io]
smoltcp = { path = "vendor/smoltcp" }
mac-patch = { path = "vendor/mac-patch" }
""",
        )
        write_file(
            repo / "cmux-next-ios/rust/Cargo.toml",
            '[package]\nname = "cmux-ios-anchor"\nversion = "0.1.0"\nedition = "2021"\nworkspace = "../../cmux-tui"\n',
        )
        write_file(
            repo / "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",
            """[package]
name = "cmux-mobile-link-ffi"
version = "0.1.0"
edition = "2021"
workspace = "../../../../cmux-tui"

[dependencies]
tunnel-reg = "0.5"
""",
        )
        write_file(
            tui / "crates/mac-only/Cargo.toml",
            """[package]
name = "mac-only"
version = "0.1.0"
edition = "2021"

[dependencies]
mac-patch = "0.1"
""",
        )
        write_file(tui / "vendor/smoltcp/Cargo.toml", '[package]\nname = "smoltcp"\nversion = "0.12.0"\nedition = "2021"\n')
        write_file(
            tui / "vendor/mac-patch/Cargo.toml", '[package]\nname = "mac-patch"\nversion = "0.1.0"\nedition = "2021"\n'
        )
        write_file(
            tui / "Cargo.lock",
            """version = 4

[[package]]
name = "cmux-mobile-link-ffi"
version = "0.1.0"
dependencies = ["tunnel-reg"]

[[package]]
name = "tunnel-reg"
version = "0.5.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
dependencies = ["smoltcp 0.12.0"]

[[package]]
name = "smoltcp"
version = "0.12.0"

[[package]]
name = "mac-only"
version = "0.1.0"
dependencies = ["mac-patch"]

[[package]]
name = "mac-patch"
version = "0.1.0"
""",
        )

        poison_bin, log_file = self._poison_cargo_bin()
        with mock.patch.dict(
            os.environ, {"PATH": f"{poison_bin}:/usr/bin:/bin", "CARGO_HOME": str(self.tmp / "ch-cold")}
        ):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            got = ios_ffi_cache.path_packages(repo)

        self.assertEqual(
            got,
            [
                "cmux-next-ios/rust/crates/cmux-mobile-link-ffi",
                "cmux-tui/vendor/smoltcp",
            ],
        )
        self.assertFalse(log_file.exists())

    def test_out_of_sync_cargo_lock_falls_back_to_cargo(self) -> None:
        repo = self.tmp / "repo-stale-lock"
        ws = repo / "cmux-next-ios/rust"
        write_file(ws / "Cargo.toml", '[workspace]\nmembers = ["crates/a"]\n')
        write_file(ws / "crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n')
        # Cargo.lock does NOT mention package "a"
        write_file(ws / "Cargo.lock", "version = 4\n")

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            with mock.patch.object(ios_ffi_cache, "_path_packages_via_cargo", return_value=["fallback-used"]) as fb:
                got = ios_ffi_cache.path_packages(repo)
        self.assertEqual(got, ["fallback-used"])
        fb.assert_called_once()

    def test_path_package_outside_repo_raises_tool_failed_directly(self) -> None:
        outside = self.tmp / "outside-crate"
        write_file(outside / "Cargo.toml", '[package]\nname = "outside-crate"\nversion = "0.1.0"\nedition = "2021"\n')
        repo = self.tmp / "repo-outside"
        ws = repo / "cmux-next-ios/rust"
        write_file(ws / "Cargo.toml", '[workspace]\nmembers = ["crates/a"]\n')
        write_file(
            ws / "crates/a/Cargo.toml",
            '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\noutside-crate = { path = "../../../../../outside-crate" }\n',
        )
        write_file(
            ws / "Cargo.lock",
            'version = 4\n[[package]]\nname = "a"\nversion = "0.1.0"\ndependencies = ["outside-crate"]\n[[package]]\nname = "outside-crate"\nversion = "0.1.0"\n',
        )

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            with mock.patch.object(ios_ffi_cache, "_path_packages_via_cargo") as fb:
                with self.assertRaisesRegex(ios_ffi_cache.ToolFailed, "outside the repository"):
                    ios_ffi_cache.path_packages(repo)
        fb.assert_not_called()

    def test_restore_patch_lock_runs_before_local_resolution_and_precedes_cargo_fetch(self) -> None:
        text = pathlib.Path(ios_ffi_cache.__file__).read_text(encoding="utf-8")
        self.assertLess(text.index("restore-ios-patch-lock.sh"), text.index('"cargo", "fetch", "--locked"'))

        repo = self.tmp / "repo-restore"
        ws = repo / "cmux-next-ios/rust"
        write_file(ws / "Cargo.toml", '[workspace]\nmembers = ["crates/a"]\n')
        write_file(ws / "crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n')
        # Start with corrupt/empty Cargo.lock; restore-ios-patch-lock.sh puts back valid Cargo.lock!
        write_file(ws / "Cargo.lock", "version = 4\n")
        restore_script = ws / "scripts/restore-ios-patch-lock.sh"
        write_file(
            restore_script,
            '#!/bin/sh\ncat > Cargo.lock <<EOF\nversion = 4\n[[package]]\nname = "a"\nversion = "0.1.0"\nEOF\n',
        )
        restore_script.chmod(0o755)

        poison_bin, log_file = self._poison_cargo_bin()
        with mock.patch.dict(os.environ, {"PATH": f"{poison_bin}:/usr/bin:/bin"}):
            os.environ.pop("CMUX_IOS_FFI_PATH_PACKAGES", None)
            got = ios_ffi_cache.path_packages(repo)

        self.assertEqual(got, ["cmux-next-ios/rust/crates/a"])
        self.assertFalse(log_file.exists())



def _run_pool_case(case_id: str):
    t = unittest.defaultTestLoader.loadTestsFromName(case_id, sys.modules[__name__])
    res = unittest.TestResult()
    t.run(res)
    return (
        res.testsRun,
        len(res.skipped),
        len(res.expectedFailures),
        [(c.id(), tb) for c, tb in res.failures],
        [(c.id(), tb) for c, tb in res.errors],
    )


def _run_parallel_main() -> bool:
    if (
        os.environ.get("IOS_FFI_CACHE_TEST_SERIAL") == "1"
        or len(sys.argv) > 1
        or not hasattr(os, "fork")
    ):
        return False
    import multiprocessing as mp
    import time as _time
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    cases: list[str] = []

    def _collect(s: unittest.TestSuite) -> None:
        for item in s:
            if isinstance(item, unittest.TestSuite):
                _collect(item)
            else:
                cases.append(item.id().split(".", 1)[1])

    _collect(suite)
    workers = min(len(cases), max(1, min(os.cpu_count() or 1, 8)))
    if workers <= 1:
        return False
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        t0 = _time.monotonic()
        total_run = total_skip = total_xfail = 0
        failures: list[tuple[str, str]] = []
        errors: list[tuple[str, str]] = []
        with ctx.Pool(processes=workers) as pool:
            for nrun, nskip, nxfail, fails, errs in pool.imap_unordered(_run_pool_case, cases):
                total_run += nrun
                total_skip += nskip
                total_xfail += nxfail
                failures.extend(fails)
                errors.extend(errs)
    finally:
        tearDownModule()
    elapsed = _time.monotonic() - t0
    for kind, items in (("FAIL", failures), ("ERROR", errors)):
        for cid, tb in items:
            sys.stderr.write("\n======================================================================\n")
            sys.stderr.write(f"{kind}: {cid}\n")
            sys.stderr.write("----------------------------------------------------------------------\n")
            sys.stderr.write(tb)
    sys.stderr.write("\n----------------------------------------------------------------------\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if failures or errors:
        parts = []
        if failures:
            parts.append(f"failures={len(failures)}")
        if errors:
            parts.append(f"errors={len(errors)}")
        if total_skip:
            parts.append(f"skipped={total_skip}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    notes = []
    if total_skip:
        notes.append(f"skipped={total_skip}")
    if total_xfail:
        notes.append(f"expected failures={total_xfail}")
    sys.stderr.write("OK" + (f" ({', '.join(notes)})" if notes else "") + "\n")


    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
