#!/usr/bin/env python3
"""The fast-tier Cargo dependency entry changes when a declared build input changes."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest.mock
import unittest
import multiprocessing
import sys
import threading
import time


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-steps/fast-tier-cargo-key-the-cargo-build-in-r2.sh"


class CargoKeyTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        for path in (
            "cmux-tui/Cargo.lock",
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
            ".cargo/config.toml",
            ".github/workflows/cmux-next.yml",
            ".github/actions/setup-cmux-tui-rust/action.yml",
            ".gitmodules",
            "scripts/cmux-next/fast-tier.py",
            "scripts/cmux-next/fast-tier.json",
            "scripts/ci/fast_tier_cargo_route.py",
            "scripts/ci/cargo_target_strip.py",
            "scripts/ci/cargo-target-delta.sh",
            "scripts/blacksmith-testbox-source-mtimes.py",
            "scripts/ci/cmux-next-steps/fast-tier-cargo-run-the-fast-tier-cargo-and-script-entries.sh",
        ):
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("fixture\n", encoding="utf-8")
        target = self.repo / SCRIPT.relative_to(ROOT)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT, target)
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q"], cwd=self.repo, check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.email", "test@example.com"], cwd=self.repo, check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.name", "test"], cwd=self.repo, check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=self.repo, check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture"], cwd=self.repo, check=True)
        self.bin = self.repo / "bin"
        self.bin.mkdir()
        self._tool("rustc", "printf 'rustc 1.94.0 (fixture)\\nhost: x86_64-unknown-linux-gnu\\n'")
        self._tool("cargo", "printf 'cargo 1.94.0 (fixture)\\n'")
        self._tool("zig", "printf '0.17.0\\n'")
        self._tool("clang", "printf 'clang version 18.1.0\\n'")
        self._tool(
            "uname",
            "if [ \"$1\" = \"-srm\" ]; then printf 'Linux %s x86_64\\n' \"${FAKE_KERNEL_RELEASE:-6.8.0-151-generic}\"; "
            "else printf 'Linux x86_64\\n'; fi",
        )
        if not shutil.which("sha256sum"):
            self._tool("sha256sum", 'exec shasum -a 256 "$@"')

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _tool(self, name: str, body: str) -> None:
        path = self.bin / name
        path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        path.chmod(0o755)

    def outputs(self, **extra: str) -> dict[str, str]:
        output = self.repo / "output.txt"
        env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": "/home/runner",
            "GITHUB_WORKSPACE": str(self.repo),
            "GITHUB_OUTPUT": str(output),
            "GITHUB_SHA": "fixture-sha",
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
            "ImageOS": "ubuntu24",
            "ImageVersion": "fixture",
            "CARGO_HOME": "/home/runner/.cargo",
            **extra,
        }
        subprocess.run(["bash", str(SCRIPT.relative_to(ROOT))], cwd=self.repo, env=env, check=True, stdin=subprocess.DEVNULL)
        return dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)

    def key(self, **extra: str) -> str:
        return self.outputs(**extra)["target-key"]

    def test_build_flag_changes_key(self) -> None:
        self.assertNotEqual(self.key(RUSTFLAGS="-C debuginfo=0"), self.key(RUSTFLAGS="-C debuginfo=2"))

    def test_cargo_build_jobs_does_not_split_key(self) -> None:
        self.assertEqual(self.key(CARGO_BUILD_JOBS="2"), self.key(CARGO_BUILD_JOBS="9"))

    def test_kernel_release_does_not_split_key(self) -> None:
        self.assertEqual(
            self.key(FAKE_KERNEL_RELEASE="6.8.0-151-generic"),
            self.key(FAKE_KERNEL_RELEASE="6.11.0-1015-gcp"),
        )

    def test_cargo_home_isolates_workspace_prefix(self) -> None:
        default = self.outputs(CARGO_HOME="/home/runner/.cargo")
        slot = self.outputs(CARGO_HOME="/home/runner/work/.cargo-home")
        self.assertNotEqual(default["target-prefix"], slot["target-prefix"])
        self.assertNotEqual(default["target-key"], slot["target-key"])
        self.assertNotEqual(default["ws-base"], slot["ws-base"])
        self.assertNotEqual(default["ws-prefix"], slot["ws-prefix"])

    def test_cache_recipe_changes_key(self) -> None:
        first = self.key()
        helper = self.repo / "scripts/ci/cmux-next-steps/fast-tier-cargo-run-the-fast-tier-cargo-and-script-entries.sh"
        helper.write_text("changed recipe\n", encoding="utf-8")
        self.assertNotEqual(first, self.key())

    def test_workspace_manifest_changes_key(self) -> None:
        first = self.key()
        manifest = self.repo / "cmux-tui/Cargo.toml"
        manifest.write_text("changed dependency features\n", encoding="utf-8")
        self.assertNotEqual(first, self.key())



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_FAST_TIER_CARGO_KEY_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
