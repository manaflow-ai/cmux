#!/usr/bin/env python3
"""Run the real golden shell entry point with disposable package and compiler fixtures."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import multiprocessing
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-golden-compile.sh"


class GoldenWarmTest(unittest.TestCase):
    def run_golden(self, *, cache="shared", enabled=True, arm_exit=0,
                   arm_fetch=False, x86_exit=9, x86_log_blocked=False,
                   split=False, split_alias=False, split_cache_off=False,
                   split_clang_map_missing=False, repetitions=1, capture_manifest=False):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            subprocess.run(["git", "-c", f"core.hooksPath={os.devnull}", "init", "-q", str(root)],
                           env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}, check=True)

            def write(path, content):
                p = root / path
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content)
                return p

            def executable(path, content):
                p = write(path, content)
                p.chmod(0o755)
                return p

            shutil.copyfile(SCRIPT, write("scripts/ci/nightly-golden-compile.sh", ""))
            lock = b"fixture lock"
            lockfile = "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
            write(lockfile, lock.decode())
            key = hashlib.sha256(lock).hexdigest()[:16]
            write(f"volume/swiftpm-seed/{key}/SourcePackages/checkouts/fixture", "seeded")
            write(f"volume/swiftpm-seed/{key}/SourcePackages/artifacts/fixture", "artifact")
            write(f"volume/swiftpm-seed/{key}/SourcePackages/workspace-state.json",
                  '{"object":{"artifacts":[{"path":"/previous/SourcePackages/artifacts/fixture"}]}}')
            shutil.copyfile(ROOT / "scripts/ci/swiftpm_seed_rebase.py",
                            write("scripts/ci/swiftpm_seed_rebase.py", ""))
            write("scripts/ci/swiftpm_prefetch_binary_artifacts.py", "pass\n")
            write("scripts/ci/release_product_manifest.py", """import sys
from pathlib import Path
product = Path(sys.argv[2]).parents[1] / "fixture-owner"
Path(sys.argv[3]).write_text(product.read_text())
""")
            write("scripts/cmux-next/lib/nightly-swift-defines.sh", "CMUX_NIGHTLY_NEXT_SWIFT_DEFINES=''\n")
            write("scripts/cmux-next/lib/swift-size-opt.sh", "swift_size_opt_xcodebuild_args() { :; }\n")
            write("scripts/ci/lib/compile-output-cache.sh", 'cmux_compile_cache_run() { shift 5; "$@"; }\n')
            write("scripts/ci/fleet-compilation-cache.sh", """#!/bin/bash
echo SWIFT_ENABLE_PREFIX_MAPPING=YES
echo "SWIFT_OTHER_PREFIX_MAPPINGS=$CMUX_FLEET_CAS_DERIVED_DATA=/^dd"
if [[ "$CMUX_FLEET_CAS_DERIVED_DATA" != *.x86_64 || "$FIXTURE_SPLIT_CLANG_MAP_MISSING" != 1 ]]; then
    echo "CLANG_OTHER_PREFIX_MAPPINGS=$CMUX_FLEET_CAS_DERIVED_DATA=/^dd"
fi
if [[ "$CMUX_FLEET_CAS_DERIVED_DATA" == *.x86_64 && "$FIXTURE_SPLIT_CACHE_OFF" == 1 ]]; then exit 0; fi
if [[ "$FIXTURE_CACHE" == shared ]]; then
    echo COMPILATION_CACHE_ENABLE_PLUGIN=YES
    echo COMPILATION_CACHE_REMOTE_SERVICE_PATH=/fixture/socket
fi
""")
            # Emulate cp -cR on Linux; no real compiler, package network, or cache access.
            executable("bin/cp", """#!/bin/bash
if [[ "$1" == -cR ]]; then shift; exec /bin/cp -R "$@"; fi
exec /bin/cp "$@"
""")
            executable("scripts/ci/run-xcodebuild-with-diagnostics.sh", """#!/bin/bash
printf "fixture args: %s\n" "$*"
derived=""
packages=""
arch=""
previous=""
for arg in "$@"; do
    case "$previous" in
      -derivedDataPath) derived="$arg" ;;
      -clonedSourcePackagesDirPath) packages="$arg" ;;
    esac
    case "$arg" in ARCHS=*) arch="${arg#*=}" ;; esac
    previous="$arg"
done
if [[ -z "$derived" || -z "$packages" || -z "$arch" ]]; then exit 98; fi
mkdir -p "$derived/Build/Products" "$packages"
for marker in "$derived/Build/Products/fixture-owner" "$packages/fixture-owner"; do
    prior=none
    if [[ -f "$marker" ]]; then prior="$(cat "$marker")"; fi
    printf 'fixture prior owner: %s\\n' "$prior"
    printf '%s\\n' "$arch" > "$marker"
done
for arg in "$@"; do
    case "$arg" in
      ARCHS=arm64)
        echo arm64 >> "$FIXTURE_CALLS"
        echo '7/8 cacheable tasks'
        if [[ "$FIXTURE_ARM_FETCH" == 1 ]]; then echo 'Fetching from https://fixture.invalid/arm'; fi
        exit "$FIXTURE_ARM_EXIT"
        ;;
      ARCHS=x86_64)
        echo x86_64 >> "$FIXTURE_CALLS"
        echo '3/8 cacheable tasks'
        echo 'Fetching from https://fixture.invalid/x86'
        exit "$FIXTURE_X86_EXIT"
        ;;
    esac
done
exit 99
""")
            log = root / "golden.log"
            x86_log = root / "golden.log.x86_64"
            if x86_log_blocked:
                x86_log.mkdir()
            if split_alias:
                (root / "derived.x86_64").symlink_to(root / "derived", target_is_directory=True)
            calls = root / "calls"
            env = {
                **os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                "HOME": str(root), "RUNNER_TEMP": str(root),
                "GITHUB_REF": "refs/heads/feat-cmux-next",
                "CMUX_GOLDEN_DERIVED_DATA": str(root / "derived"),
                "CMUX_SWIFTPM_SEED_DIR": str(root / "seeds"),
                "CMUX_TOOLCHAIN_STORE": str(root / "volume"),
                "CMUX_FLEET_CAS_ROOT": str(root / "no-socket"),
                "CMUX_GOLDEN_SKIP_SPM_SEED": "1", "CMUX_GOLDEN_ALLOW_PACKAGE_FETCH": "0",
                "CMUX_GOLDEN_X86_64": str(int(enabled)),
                "CMUX_GOLDEN_X86_SPLIT_DERIVED": str(int(split)),
                "FIXTURE_SPLIT_CACHE_OFF": str(int(split_cache_off)),
                "FIXTURE_SPLIT_CLANG_MAP_MISSING": str(int(split_clang_map_missing)),
                "CMUX_CI_DISABLE_COMPILATION_CACHE": "1" if cache == "disabled" else "0",
                "CMUX_CI_FLEET_CACHE_OFF": "0", "FIXTURE_CACHE": cache,
                "FIXTURE_CALLS": str(calls), "FIXTURE_ARM_EXIT": str(arm_exit),
                "FIXTURE_ARM_FETCH": str(int(arm_fetch)), "FIXTURE_X86_EXIT": str(x86_exit),
            }
            manifest = root / "manifest"
            if capture_manifest:
                env["CMUX_GOLDEN_MANIFEST"] = str(manifest)
                env["CMUX_GOLDEN_MANIFEST_SHA"] = "a" * 40
            for _ in range(repetitions):
                result = subprocess.run(["bash", str(root / "scripts/ci/nightly-golden-compile.sh"), str(log)],
                                        cwd=root, env=env, capture_output=True, text=True, timeout=20)
            self.assertTrue(calls.exists(), result.stdout + result.stderr)
            import json
            for tree in [root / "derived"] + ([root / "derived.x86_64"] if split and split_alias is False and
                                               split_cache_off is False and split_clang_map_missing is False else []):
                state = tree / "SourcePackages/workspace-state.json"
                if state.exists():
                    artifact = json.loads(state.read_text())["object"]["artifacts"][0]["path"]
                    self.assertEqual(artifact, str(tree / "SourcePackages/artifacts/fixture"))
            if capture_manifest:
                self.assertTrue(manifest.exists(), "required arm64 manifest is missing")
                self.assertEqual(manifest.read_text(), "arm64\n")
            return (result, calls.read_text().splitlines(), log.read_text(),
                    x86_log.read_text() if x86_log.is_file() else "")

    def test_optional_failure_and_fetch_leave_arm_receipt_and_verdict_intact(self):
        result, calls, log, optional = self.run_golden()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64", "x86_64"])
        self.assertIn("golden swiftpm: seed hit", result.stdout)
        self.assertIn("golden compile cache: 7/8 cacheable tasks", log)
        self.assertNotIn("3/8 cacheable tasks", log)
        self.assertNotIn("Fetching", log)
        self.assertIn("3/8 cacheable tasks", optional)
        self.assertIn("golden x86_64 warm: exit 9", optional)

    def test_optional_warming_skips_when_disabled_or_shared_cache_absent(self):
        for cache, enabled in (("local", True), ("disabled", True), ("shared", False)):
            with self.subTest(cache=cache, enabled=enabled):
                result, calls, log, optional = self.run_golden(cache=cache, enabled=enabled)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertFalse(optional)
                self.assertIn("golden x86_64 warm: skipped", result.stdout)

    def test_required_compile_failure_and_seed_fetch_are_still_failures(self):
        for arm_exit, arm_fetch, expected in ((5, False, 5), (0, True, 1)):
            with self.subTest(arm_exit=arm_exit, arm_fetch=arm_fetch):
                result, calls, log, optional = self.run_golden(arm_exit=arm_exit, arm_fetch=arm_fetch)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertFalse(optional)

    def test_unwritable_optional_log_skips_the_optional_compile(self):
        result, calls, _, optional = self.run_golden(x86_log_blocked=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64"])
        self.assertFalse(optional)

    def test_split_state_uses_distinct_paths_and_remapped_cache(self):
        result, calls, primary, optional = self.run_golden(split=True, x86_exit=0)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64", "x86_64"])
        self.assertIn("golden x86_64 warm layout: isolated", result.stdout)
        self.assertIn("derived.x86_64 -destination", optional)
        self.assertIn("derived.x86_64/SourcePackages -packageCachePath", optional)
        self.assertIn("derived.x86_64=/^dd", optional)
        self.assertNotIn("derived.x86_64", primary)

    def test_split_refuses_alias_and_lost_shared_cache(self):
        for extra in ({"split_alias": True}, {"split_cache_off": True},
                      {"split_clang_map_missing": True}):
            with self.subTest(extra=extra):
                result, calls, _, _ = self.run_golden(split=True, **extra)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertIn("golden x86_64 warm: skipped", result.stdout)

    def test_manifest_captures_arm_before_optional_shared_product_is_overwritten(self):
        result, calls, _, _ = self.run_golden(x86_exit=0, capture_manifest=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64", "x86_64"])

    def test_repeated_builds_preserve_each_architecture_state(self):
        for split in (False, True):
            with self.subTest(split=split):
                result, calls, primary, optional = self.run_golden(
                    split=split, x86_exit=0, repetitions=2)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64", "x86_64", "arm64", "x86_64"])
                arm_prior = "arm64" if split else "x86_64"
                x86_prior = "x86_64" if split else "arm64"
                self.assertEqual(primary.count(f"fixture prior owner: {arm_prior}\n"), 2)
                self.assertEqual(optional.count(f"fixture prior owner: {x86_prior}\n"), 2)


class GoldenSlotTest(unittest.TestCase):
    def test_concurrent_compile_and_manifest_have_distinct_owners(self):
        import json
        import sys
        import time

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scripts = root / "scripts/ci"
            scripts.mkdir(parents=True)
            script = scripts / "nightly-golden-compile.sh"
            # A second writer to the same tree reproduces a locked build.db.
            # Hold the first job until the second finishes, including its manifest.
            script.write_text("""#!/bin/bash
set -eu
derived="${CMUX_GOLDEN_DERIVED_DATA:-$HOME/Library/Caches/cmux-golden-compile/derived-data}"
mkdir -p "$derived"
mkdir "$derived/fixture-build.db.lock" || exit 7
trap 'rmdir "$derived/fixture-build.db.lock"' EXIT
printf '%s' "$FIXTURE_SHA" > "$derived/product"
printf '%s' "$derived" > "$1"
if [[ "$FIXTURE_HOLD" == 1 ]]; then
    touch "$FIXTURE_READY"
    while [[ ! -e "$FIXTURE_RELEASE" ]]; do sleep 0.02; done
fi
if [[ "$FIXTURE_FAIL" == 1 ]]; then exit 9; fi
if [[ -n "${CMUX_GOLDEN_MANIFEST:-}" ]]; then
    cat "$derived/product" > "$CMUX_GOLDEN_MANIFEST"
fi
""")
            home = root / "home"
            home.mkdir()
            warm = root / "warm"
            warm.mkdir()
            marker = warm / "golden.json"
            marker.write_text('{"commit":"old"}')
            runner_temp = root / "runner"
            runner_temp.mkdir()
            release = root / "release"
            ready = root / "ready"
            wrapper = ROOT / "scripts/ci/nightly_golden_slot.py"

            def start(sha, *, hold=False, fail=False, ref="refs/heads/feat-cmux-next"):
                log = root / f"{sha}.log"
                manifest = root / f"{sha}.manifest"
                env = {**os.environ, "HOME": str(home), "RUNNER_TEMP": str(runner_temp),
                       "CMUX_CI_WARM_DIR": str(warm), "GITHUB_REPOSITORY_OWNER": "manaflow-ai",
                       "GITHUB_REF": ref, "FIXTURE_SHA": sha, "FIXTURE_HOLD": str(int(hold)),
                       "FIXTURE_FAIL": str(int(fail)), "FIXTURE_READY": str(ready),
                       "FIXTURE_RELEASE": str(release)}
                env.pop("CMUX_GOLDEN_DERIVED_DATA", None)
                cmd = ([sys.executable, str(wrapper), "--sha", sha, "--log", str(log),
                        "--manifest", str(manifest)] if wrapper.is_file()
                       else ["bash", str(script), str(log)])
                return subprocess.Popen(cmd, cwd=root, env=env, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True), log, manifest

            def finish(proc, expected=0):
                out, err = proc.communicate(timeout=10)
                self.assertEqual(proc.returncode, expected, out + err)
                return out

            first, log1, manifest1 = start("a" * 40, hold=True)
            try:
                deadline = time.monotonic() + 5
                while not ready.exists() and first.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(ready.exists())
                second, log2, manifest2 = start("b" * 40)
                self.assertIn("isolated-busy", finish(second))
                self.assertFalse(marker.exists(), "an in-flight retained tree must not be advertised")
                self.assertNotEqual(log1.read_text(), log2.read_text())
                self.assertEqual(manifest2.read_text(), "b" * 40)
            finally:
                release.touch()
                finish(first)
            self.assertEqual(manifest1.read_text(), "a" * 40)
            self.assertEqual(json.loads(marker.read_text())["commit"], "a" * 40)

            third, log3, _ = start("c" * 40)
            self.assertIn("retained", finish(third))
            self.assertEqual(log1.read_text(), log3.read_text())
            self.assertEqual(json.loads(marker.read_text())["commit"], "c" * 40)

            failed, _, failed_manifest = start("d" * 40, fail=True)
            finish(failed, expected=9)
            self.assertFalse(marker.exists())
            self.assertFalse(failed_manifest.exists())
            dispatch, log4, _ = start("e" * 40, ref="refs/heads/test")
            self.assertIn("isolated-dispatch", finish(dispatch))
            self.assertNotEqual(log1.read_text(), log4.read_text())
            self.assertFalse(marker.exists())

            # Killing the supervisor must not release its still-running child's lease.
            release.unlink()
            ready.unlink()
            interrupted, interrupted_log, _ = start("f" * 40, hold=True)
            try:
                deadline = time.monotonic() + 5
                while not ready.exists() and interrupted.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(ready.exists())
                interrupted.kill()
                interrupted.wait(timeout=5)
                survivor, survivor_log, _ = start("1" * 40)
                self.assertIn("isolated-busy", finish(survivor))
                self.assertNotEqual(interrupted_log.read_text(), survivor_log.read_text())
            finally:
                release.touch()
                interrupted.communicate(timeout=10)
            self.assertFalse(marker.exists())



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
        and os.environ.get('TEST_NIGHTLY_GOLDEN_WARM_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
