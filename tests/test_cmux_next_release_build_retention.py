#!/usr/bin/env python3
"""Execute the Release workflow build commands against stub compilers."""

from __future__ import annotations

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml


import sys as _step_sys  # noqa: E402
from pathlib import Path as _StepPath  # noqa: E402
_step_sys.path.insert(0, str(_StepPath(__file__).resolve().parent))  # tests/cmux_next_step_text.py
from cmux_next_step_text import inline_steps  # noqa: E402
import multiprocessing
import os
import sys
import threading
import time
ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load(inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text()))


class ReleaseBuildRetentionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.workspace = self.root / "workspace"
        scripts = self.workspace / "scripts/cmux-next"
        scripts.mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.write_executable(self.bin / "xcodebuild", '#!/bin/bash\nprintf "%s\\n" "$STUB_XCODE_VERSION"\n')
        self.write_executable(self.bin / "xcrun", '#!/bin/bash\nprintf "%s\\n" "$STUB_SDK_BUILD"\n')
        self.write_executable(self.bin / "du", '#!/bin/bash\nprintf "%s\\t%s\\n" "${STUB_DU_KIB:-1}" "$2"\n')
        self.write_executable(self.bin / "ditto", '#!/bin/bash\ntouch "${@: -1}"\n')
        build = '''#!/bin/bash
set -eu
printf '%s\\n' "$1" > "$TEST_PATH"
if [[ -f "$1/compiled.o" ]]; then echo incremental; else echo cold; fi > "$TEST_MODE"
mkdir -p "$1/Build/Products/Release/cmux NEXT DEV.app"
touch "$1/compiled.o"
'''
        for name in ("check-release-compile.sh", "check-cmux-scheme-compile.sh"):
            self.write_executable(scripts / name, build)
        self.write_executable(scripts / "check-app-personalities.sh", "#!/bin/bash\n")
        # The DEV app's NIGHTLY parts (#80238) fetch and build engines; these tests pin the compile's
        # placement, so a stub stands in for them.
        self.write_executable(scripts / "dev-product-components.sh", "#!/bin/bash\n")
        # The DEV step builds through compile-dev-release.sh; without the compilation cache (unset
        # here) it builds per runner instance, the path these tests pin.
        for name in ("release-derived-data-path.sh", "compile-dev-release.sh", "host_build_lock.py",
                     "release-compile-fleet-cas.sh"):
            shutil.copy2(ROOT / "scripts/cmux-next" / name, scripts / name)
        self.job_number = 0

    @staticmethod
    def write_executable(path: Path, content: str):
        path.write_text(content)
        path.chmod(0o755)

    def run_build(self, lane="package", **overrides):
        job, step, build = {
            # With no fleet-cas node (none under FLEET_CAS_ROOT here) the fleet cache wrapper builds per
            # runner, the path these tests pin; release-compile-fleet-cas.test.sh covers the node.
            "package": ("release-compile", "Release compile", "release-compile-fleet-cas.sh"),
            "dev": ("cmux-scheme-compile", "Compile the cmux NEXT DEV Release app", "compile-dev-release.sh"),
        }[lane]
        step = next(s for s in WORKFLOW["jobs"][job]["steps"] if (s.get("name") or "") == step or (s.get("name") or "").startswith(step + " ("))
        # Run through the compiler invocation; packaging has its own tests.
        lines = []
        for line in step["run"].splitlines():
            lines.append(line)
            if f"scripts/cmux-next/{build} " in line:
                break
        else:
            self.fail(f"no build command in {step['name']}")
        self.job_number += 1
        runner_temp = self.root / f"job-{self.job_number}"
        runner_temp.mkdir()
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(self.root / "home"),
            "RUNNER_TEMP": str(runner_temp),
            "RUNNER_NAME": "worker-1",
            "GITHUB_WORKSPACE": str(self.workspace),
            "CMUX_NEXT_RUNNER": "glaeda-side-std-xcode-26.6",
            "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer",
            "STUB_XCODE_VERSION": "Xcode 26.6\nBuild version 17F1",
            "STUB_SDK_BUILD": "26A1",
            "TEST_PATH": str(self.root / "path"),
            "TEST_MODE": str(self.root / "mode"),
            # The DEV step's env always defines this; it is empty when the
            # compiled-product lookup missed, which is the path compiled here.
            "REUSED_ARCHIVE": "",
            "DEV_DAILY_SHA": "a" * 40,
            "FLEET_CAS_ROOT": str(self.root / "no-fleet-cas"),
        }
        env.update(overrides)
        result = subprocess.run(["/bin/bash", "-eu", "-c", "\n".join(lines)], cwd=self.workspace,
                                env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return Path((self.root / "path").read_text().strip()), (self.root / "mode").read_text().strip()

    def test_owned_release_jobs_reuse_compilation_between_job_temporaries(self):
        for lane in ("package", "dev"):
            with self.subTest(lane=lane):
                first, mode = self.run_build(lane)
                self.assertEqual(mode, "cold")
                second, mode = self.run_build(lane)
                self.assertEqual(first, second, "owned Release compilation moved to a new job temporary")
                self.assertEqual(mode, "incremental")

    def test_release_compile_without_a_fleet_cas_node_keeps_the_runner_path(self):
        for mode in ("read", "off"):
            with self.subTest(mode=mode):
                path, _ = self.run_build(CMUX_NEXT_RELEASE_FLEET_CAS=mode)
                self.assertIn("/Library/Caches/cmux-next-ci/release-compile/", str(path))

    def test_worker_workspace_and_release_lane_have_distinct_build_databases(self):
        original, _ = self.run_build()
        for lane, overrides in (("dev", {}), ("package", {"RUNNER_NAME": "worker-2"}),
                                ("package", {"GITHUB_WORKSPACE": "/another/workspace"})):
            with self.subTest(lane=lane, overrides=overrides):
                path, mode = self.run_build(lane, **overrides)
                self.assertNotEqual(path, original)
                self.assertEqual(mode, "cold")
        _, mode = self.run_build()
        self.assertEqual(mode, "incremental", "another worker/lane removed this worker's output")

    def test_changed_xcode_or_sdk_build_starts_cold_and_prunes_old_generation(self):
        for overrides in ({"STUB_XCODE_VERSION": "Xcode 26.6\nBuild version 17F2"},
                          {"STUB_SDK_BUILD": "26A2"},
                          {"DEVELOPER_DIR": "/Applications/OtherXcode.app/Contents/Developer"}):
            with self.subTest(overrides=overrides):
                original, _ = self.run_build()
                changed, mode = self.run_build(**overrides)
                self.assertNotEqual(changed, original)
                self.assertEqual(mode, "cold")
                self.assertFalse(original.exists(), "obsolete toolchain generation was retained")

    def test_owned_cache_size_cap_reclaims_only_the_selected_lane(self):
        dev, _ = self.run_build("dev")
        first, _ = self.run_build()
        second, mode = self.run_build(STUB_DU_KIB=str(12 * 1024 * 1024 + 1))
        self.assertEqual(first, second)
        self.assertEqual(mode, "cold")
        self.assertTrue((dev / "compiled.o").exists())

    def test_ephemeral_runners_keep_using_separate_job_temporaries(self):
        for lane in ("package", "dev"):
            first, _ = self.run_build(lane, CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26")
            second, mode = self.run_build(lane, CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26")
            self.assertNotEqual(first, second)
            self.assertEqual(mode, "cold")
            self.assertTrue(str(second).startswith(str(self.root / f"job-{self.job_number}")))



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
        and os.environ.get('TEST_CMUX_NEXT_RELEASE_BUILD_RETENTION_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
