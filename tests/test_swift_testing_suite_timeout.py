#!/usr/bin/env python3

from __future__ import annotations

import base64
import contextlib
import hashlib
import io
import json
import multiprocessing
import os
import pathlib
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


ROOT = pathlib.Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts" / "ci" / "run-swift-testing-suites.sh"
RUNNER_DEADLINE_SECONDS = 180


def run_runner(
    package: pathlib.Path, env: dict[str, str], default_direct: str | None = "0",
    extra_args: tuple[str, ...] = (),
) -> subprocess.CompletedProcess[str]:
    # The swift-test-per-suite tests below pin the fallback path
    # (CMUX_SWIFT_TEST_DIRECT=0); the direct tests set 1; None keeps the default.
    if default_direct is not None and "CMUX_SWIFT_TEST_DIRECT" not in env:
        env = {**env, "CMUX_SWIFT_TEST_DIRECT": default_direct}
    process = subprocess.Popen(
        [str(RUNNER), str(package), *extra_args],
        cwd=ROOT,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    # communicate() reads while it waits: a runner that prints more than a pipe
    # buffer (a hang report) must not block on its own output. The deadline only
    # stops a broken runner from hanging the test run; it measures nothing, so it
    # is generous for a loaded host (cmux-lawrence-2 runs at load 50-400).
    try:
        output, _ = process.communicate(timeout=RUNNER_DEADLINE_SECONDS)
    except subprocess.TimeoutExpired:
        process.kill()
        output, _ = process.communicate()
        raise AssertionError(f"runner failed to exit within {RUNNER_DEADLINE_SECONDS}s\n{output}")
    return subprocess.CompletedProcess(process.args, process.returncode, output)


def same_path(recorded: str, expected: pathlib.Path) -> bool:
    # $PWD keeps the path as given; macOS temp folders are /var -> /private/var.
    return os.path.realpath(recorded) == os.path.realpath(expected)


def install_stub_sampler(bin_dir: pathlib.Path) -> None:
    """A `sample` first on PATH for hung_test_watchdog.py: the real one takes
    3 s per process and 30 s or more on a loaded host. It writes a one-line
    report, so a test can see that the watchdog sampled the hung suite."""
    sampler = bin_dir / "sample"
    sampler.write_text(
        "#!/bin/sh\n"
        "# sample PID SECONDS -file REPORT\n"
        "printf 'stub sample of %s\\n' \"$1\" > \"$4\"\n",
        encoding="utf-8",
    )
    sampler.chmod(0o755)


# Upper bound for one wait on another fake process (event order, not a clock).
# time.monotonic() is per process on some macOS Pythons (every process starts
# near 0 on cmux-lawrence-2), so fakes never compare timestamps across processes.
WAIT_FOR_EVENT_SECONDS = 30


# The runner calls scripts/ci/swiftpm-binary-module-guard.sh before its build:
# `swift package resolve`, then `swift --version` for the binary-module digest.
# The fakes below predate it and act out only the build, list and test calls, so
# a wrapper answers those two and hands every other call to the test's fake. A
# fake that hung on every non-list call hung the resolve (the 180 s deadline), and
# one that exited non-zero made the guard purge the warm .build the test set up.
FAKE_SWIFT_VERSION = "Swift version 6.2 (cmux test fake)"
FAKE_SWIFT_WRAPPER = (
    "#!/usr/bin/env bash\n"
    f"if [ \"$1\" = --version ]; then echo '{FAKE_SWIFT_VERSION}'; exit 0; fi\n"
    "if [ \"$1\" = package ] && [ \"$2\" = resolve ]; then exit 0; fi\n"
    "exec \"$(dirname \"$0\")/.fake-swift/swift\" \"$@\"\n"
)


def fake_swift_impl(path: pathlib.Path) -> pathlib.Path:
    """Where write_fake_swift keeps the test's own fake for the `swift` at path."""
    return path.parent / ".fake-swift" / "swift"


def write_fake_swift(path: pathlib.Path, body: str, encoding: str = "utf-8") -> None:
    impl = fake_swift_impl(path)
    impl.parent.mkdir(parents=True, exist_ok=True)
    impl.write_text(body, encoding=encoding)
    impl.chmod(0o755)
    path.write_text(FAKE_SWIFT_WRAPPER, encoding="utf-8")
    path.chmod(0o755)


def keep_warm_build(package: pathlib.Path) -> None:
    """Stamp the package's .build with the fake toolchain's binary-module digest
    (no binary targets: the digest of `swift --version` alone), as a warm slot
    whose headers did not change has it, so the guard keeps the test's outputs."""
    stamp = package / ".build" / ".cmux-binary-module-inputs"
    stamp.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256((FAKE_SWIFT_VERSION + "\n").encode()).hexdigest()
    stamp.write_text(digest + "\n", encoding="utf-8")


def overlapped_in_order(lines: list[str], first: str, second: str) -> bool:
    """Whether two "start NAME" / "end NAME" spans in one event log overlap:
    each one started before the other ended."""
    keys = [tuple(line.split()[:2]) for line in lines]
    return (
        keys.index(("start", first)) < keys.index(("end", second))
        and keys.index(("start", second)) < keys.index(("end", first))
    )


class SettingsExportCatalogTests(unittest.TestCase):
    """Exercise both export commands against a warm SwiftPM resource bundle."""

    def run_export(self, root: pathlib.Path, entrypoint: str, *, fail_compile: bool = False,
                   env_overrides: dict[str, str | None] | None = None):
        package = root / "Packages/macOS/CmuxNext"
        bundle = package / ".build/debug/Settings.bundle"
        bundle.mkdir(parents=True)
        (bundle / "Localizable.xcstrings").write_text("Show Tips")
        (bundle / "Localizable.strings").write_text("Show Tips")
        keep_warm_build(package)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        fake_swift = bin_dir / "swift"
        write_fake_swift(fake_swift, 
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "args = sys.argv[1:]\n"
            "bundle = pathlib.Path(os.environ['EXPORT_TEST_BUNDLE'])\n"
            "if os.environ.get('EXPORT_TEST_DEVELOPER_DIRS'):\n"
            "    with open(os.environ['EXPORT_TEST_DEVELOPER_DIRS'], 'a') as record:\n"
            "        record.write(os.environ.get('DEVELOPER_DIR', '<unset>') + '\\n')\n"
            "if '--show-bin-path' in args:\n"
            "    print(bundle.parent)\n"
            "    sys.exit(0)\n"
            "if '--skip-build' not in args:\n"
            "    # SwiftPM copies the raw catalog but leaves compiled tables alone.\n"
            "    (bundle / 'Localizable.xcstrings').write_text('Show Hints')\n"
            "if args[0] == 'build' or args[:2] == ['test', 'list']:\n"
            "    sys.exit(0)\n"
            "suite = args[args.index('--filter') + 1]\n"
            "if suite == 'ManagedPreferencesManifestTests':\n"
            "    assert os.environ.get('CMUX_UPDATE_MDM_SCHEMA') == '1'\n"
            "    files = ['docs/mdm/com.manaflow.cmux.json', 'docs/mdm/com.manaflow.cmux.plist', 'docs/mdm/com.manaflow.cmux.intune.plist',\n"
            "             'docs/mdm/cmux-example.mobileconfig', 'docs/mdm/managed-preferences.md']\n"
            "else:\n"
            "    assert suite == 'SettingsSchemaExportTests'\n"
            "    assert os.environ.get('CMUX_UPDATE_ACTION_SURFACES') == '1'\n"
            "    files = ['schemas/settings/settings-schema.json']\n"
            "for file in files:\n"
            "    target = pathlib.Path(file)\n"
            "    target.parent.mkdir(parents=True, exist_ok=True)\n"
            "    target.write_text((bundle / 'Localizable.strings').read_text())\n"
            "print('Test run with 1 test passed after 0.001 seconds.')\n"
        )
        fake_swift.chmod(0o755)
        fake_xcrun = bin_dir / "xcrun"
        fake_xcrun.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "assert sys.argv[1:3] == ['xcstringstool', 'compile']\n"
            "if os.environ.get('EXPORT_TEST_FAIL_COMPILE') == '1':\n"
            "    sys.exit(42)\n"
            "catalog = pathlib.Path(sys.argv[3])\n"
            "catalog.with_suffix('.strings').write_text(catalog.read_text())\n"
        )
        fake_xcrun.chmod(0o755)
        command = [str(ROOT / entrypoint)]
        if entrypoint == "scripts/ci/run-swift-testing-suites.sh":
            command.append(str(package))
        env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "DEVELOPER_DIR": str(root / "Xcode"),
            "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR": "export-settings",
            "EXPORT_TEST_BUNDLE": str(bundle),
            "EXPORT_TEST_FAIL_COMPILE": "1" if fail_compile else "0",
        }
        env.pop("CMUX_CI_STEP_KEY", None)
        for name, value in (env_overrides or {}).items():
            if value is None:
                env.pop(name, None)
            else:
                env[name] = value
        return subprocess.run(
            command,
            cwd=root,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=30,
        )

    def test_warm_export_uses_current_catalog(self) -> None:
        for entrypoint in (
            "scripts/ci/run-swift-testing-suites.sh",
            "scripts/measure/export-settings-artifacts.sh",
        ):
            with self.subTest(entrypoint=entrypoint), tempfile.TemporaryDirectory() as temp:
                result = self.run_export(pathlib.Path(temp), entrypoint)
                self.assertEqual(result.returncode, 0, result.stdout)
                lines = result.stdout.splitlines()
                artifacts = [
                    base64.b64decode(lines[index + 1]).decode()
                    for index, line in enumerate(lines)
                    if line.startswith("BEGIN_ARTIFACT:")
                ]
                self.assertEqual(artifacts, ["Show Hints"] * 6, result.stdout)

    def test_catalog_failure_prevents_export(self) -> None:
        for entrypoint in (
            "scripts/ci/run-swift-testing-suites.sh",
            "scripts/measure/export-settings-artifacts.sh",
        ):
            with self.subTest(entrypoint=entrypoint), tempfile.TemporaryDirectory() as temp:
                root = pathlib.Path(temp)
                result = self.run_export(root, entrypoint, fail_compile=True)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("BEGIN_ARTIFACT:", result.stdout)
                self.assertFalse((root / "docs/mdm/com.manaflow.cmux.json").exists())


class FleetStepXcodeTests(unittest.TestCase):
    """A fleet step builds with its pool's pinned Xcode, never the host's default.

    On 2026-11-21 aws-m4pro-2 and aws-m4pro-4 had xcode-select on Xcode 26.3 (Swift 6.2.4)
    while scripts/ci/xcode-pins.txt pins 26.6 for their macOS 27 pool. Under 26.3 the
    generated Bundle.module takes CmuxNext's MainActor default isolation, so
    FileGridStrings.swift failed to compile there; the same commit built on aws-m4pro-7
    (default 26.6).
    """

    def pinned_selector(self, root: pathlib.Path, pinned: pathlib.Path) -> pathlib.Path:
        selector = root / "select-ci-xcode.sh"
        selector.write_text(
            "#!/bin/sh\n"
            "# Never move the host-global xcode-select default from a shared fleet step.\n"
            '[ "$CMUX_CI_SKIP_XCODE_SELECT" = 1 ] || exit 3\n'
            f'echo "DEVELOPER_DIR={pinned}" >> "$GITHUB_ENV"\n'
            'echo "Pool pin (DEVELOPER_DIR): selected"\n',
            encoding="utf-8",
        )
        selector.chmod(0o755)
        return selector

    def test_a_fleet_step_without_developer_dir_builds_with_the_pinned_xcode(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            pinned = root / "Xcode_26.6.app/Contents/Developer"
            record = root / "developer-dirs.txt"
            result = SettingsExportCatalogTests.run_export(
                SettingsExportCatalogTests(), root, "scripts/ci/run-swift-testing-suites.sh",
                env_overrides={
                    "DEVELOPER_DIR": None,
                    "CMUX_CI_STEP_KEY": "step-1",
                    "CMUX_SELECT_CI_XCODE": str(self.pinned_selector(root, pinned)),
                    "EXPORT_TEST_DEVELOPER_DIRS": str(record),
                },
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            seen = record.read_text().splitlines()
            self.assertTrue(seen, "swift never ran")
            self.assertEqual(set(seen), {str(pinned)}, result.stdout + result.stderr)

    def test_a_developer_dir_the_caller_chose_is_kept(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            chosen = root / "Xcode"
            record = root / "developer-dirs.txt"
            result = SettingsExportCatalogTests.run_export(
                SettingsExportCatalogTests(), root, "scripts/ci/run-swift-testing-suites.sh",
                env_overrides={
                    "CMUX_CI_STEP_KEY": "step-1",
                    "CMUX_SELECT_CI_XCODE": str(self.pinned_selector(root, root / "Pinned")),
                    "EXPORT_TEST_DEVELOPER_DIRS": str(record),
                },
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(set(record.read_text().splitlines()), {str(chosen)})


class SwiftTestingSuiteTimeoutTests(unittest.TestCase):
    def test_a_local_dependency_in_an_empty_submodule_is_populated_first(self) -> None:
        """Fleet ci-steps check the ref out with every submodule deinitialized, so
        CmuxAppKitSupportUI (through CmuxWorkspaces' .package(path: vendor/bonsplit))
        failed at `swift test list`: vendor/bonsplit/Package.swift doesn't exist
        (step 97793621e02e, 2026-10-12). Only submodules a local dependency reaches
        are populated; ghostty is not."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            git_env = os.environ.copy()
            git_env.update(
                GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com",
                GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com",
                GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="protocol.file.allow", GIT_CONFIG_VALUE_0="always",
            )

            def git(*args: str, cwd: pathlib.Path) -> None:
                subprocess.run(["git", *args], cwd=cwd, env=git_env, check=True, capture_output=True)

            for name in ("dep", "big"):
                source = temp / name
                source.mkdir()
                git("init", "-q", cwd=source)
                (source / "Package.swift").write_text(f"// {name}\n", encoding="utf-8")
                git("add", "-A", cwd=source)
                git("commit", "-qm", name, cwd=source)
            repo = temp / "repo"
            repo.mkdir()
            git("init", "-q", cwd=repo)
            git("submodule", "add", "-q", f"file://{temp / 'dep'}", "vendor/dep", cwd=repo)
            git("submodule", "add", "-q", f"file://{temp / 'big'}", "big", cwd=repo)
            for name, deps in (("App", ['"../Lib"']), ("Lib", ['"../../vendor/dep"'])):
                package = repo / "Packages" / name
                package.mkdir(parents=True)
                lines = "".join(f"        .package(path: {d}),\n" for d in deps)
                (package / "Package.swift").write_text(f"let package = Package(\n    dependencies: [\n{lines}    ]\n)\n", encoding="utf-8")
            git("add", "-A", cwd=repo)
            git("commit", "-qm", "repo", cwd=repo)
            git("submodule", "deinit", "-q", "-f", "--all", cwd=repo)

            fake_swift = temp / "bin" / "swift"
            fake_swift.parent.mkdir()
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                f"root={repo}\n"
                "[ -f \"$root/vendor/dep/Package.swift\" ] || { echo \"error: $root/vendor/dep/Package.swift doesn't exist\" >&2; exit 1; }\n"
                "[ ! -f \"$root/big/Package.swift\" ] || { echo 'error: populated big, which no package reaches' >&2; exit 1; }\n"
                "if [ \"$1 $2\" = 'test list' ]; then echo 'ExampleTests.Suite/testOne()'; exit 0; fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            env = git_env.copy()
            env["PATH"] = f"{fake_swift.parent}:{env['PATH']}"
            completed = run_runner(repo / "Packages" / "App", env)
            self.assertEqual(completed.returncode, 0, completed.stdout)

    def test_success_exit_requires_completed_nonzero_execution(self) -> None:
        for output in (
            "Test run with 0 tests passed after 0.001 seconds.",
            "Test run started.\nTest one() passed after 0.001 seconds.",
        ):
            with self.subTest(output=output), tempfile.TemporaryDirectory() as temp_dir:
                temp = pathlib.Path(temp_dir)
                fake_swift = temp / "swift"
                write_fake_swift(fake_swift, 
                    "#!/usr/bin/env python3\n"
                    "import sys\n"
                    "if sys.argv[1:3] == ['test', 'list']:\n"
                    "    print('ExampleTests.Suite/testOne()')\n"
                    "else:\n"
                    f"    print({json.dumps(output)})\n",
                    encoding="utf-8",
                )
                fake_swift.chmod(0o755)
                env = os.environ.copy()
                env["PATH"] = f"{temp}:{env['PATH']}"
                completed = run_runner(temp, env)
                self.assertNotEqual(completed.returncode, 0, completed.stdout)
                self.assertIn("no completed nonzero", completed.stdout)

    def test_suite_processes_reuse_the_list_build(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "printf '%s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then\n"
                "  echo 'ExampleTests.FirstSuite/testOne()'\n"
                "  echo 'ExampleTests.SecondSuite/testTwo()'\n"
                "  exit 0\n"
                "fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            package = temp / "ExampleTests"
            package.mkdir()
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 3, invocations)
            self.assertIn("test list", invocations[0])
            self.assertNotIn("--skip-build", invocations[0])
            for invocation in invocations[1:]:
                self.assertIn("--filter", invocation)
                self.assertIn("--skip-build", invocation)

    def test_top_level_tests_are_not_dropped_when_a_suite_exists(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env python3\n"
                "import re, sys\n"
                "tests = ['ExampleTests.PassingSuite/testOne()', "
                "'ExampleTests.failsOutsideSuite()']\n"
                "if sys.argv[1:3] == ['test', 'list']:\n"
                "    print('\\n'.join(tests))\n"
                "    raise SystemExit(0)\n"
                "selected = [name for name in tests if "
                "re.search(sys.argv[sys.argv.index('--filter') + 1], name)]\n"
                "failed = 'ExampleTests.failsOutsideSuite()' in selected\n"
                "print(f'Test run with {len(selected)} tests "
                "{\"failed\" if failed else \"passed\"} after 0.001 seconds.')\n"
                "raise SystemExit(17 if failed else 0)\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            package = temp / "ExampleTests"
            package.mkdir()
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 17, completed.stdout)
            self.assertIn("1 tests failed", completed.stdout)

    def test_timeout_retry_reuses_the_existing_build(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            attempts = temp / "attempts.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "printf '%s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then\n"
                "  echo 'ExampleTests.RetrySuite/testOne()'\n"
                "  exit 0\n"
                "fi\n"
                "if [[ \"$*\" != *\"--skip-build\"* ]]; then\n"
                "  exit 91\n"
                "fi\n"
                "count=0\n"
                "if [[ -f \"$CMUX_SWIFT_TEST_ATTEMPTS\" ]]; then count=$(cat \"$CMUX_SWIFT_TEST_ATTEMPTS\"); fi\n"
                "count=$((count + 1))\n"
                "printf '%s' \"$count\" > \"$CMUX_SWIFT_TEST_ATTEMPTS\"\n"
                "if [[ \"$count\" -eq 1 ]]; then exit 124; fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            package = temp / "ExampleTests"
            package.mkdir()
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)
            env["CMUX_SWIFT_TEST_ATTEMPTS"] = str(attempts)

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 3, invocations)
            self.assertEqual(attempts.read_text(encoding="utf-8"), "2")
            for invocation in invocations[1:]:
                self.assertIn("--skip-build", invocation)
            self.assertIn("retrying ^ExampleTests\\.RetrySuite/ once", completed.stdout)

    def test_hung_suite_is_terminated_before_the_job_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then\n"
                "  echo 'ExampleTests.HangingSuite/testNeverFinishes()'\n"
                "  exit 0\n"
                "fi\n"
                # Longer than the test's runner deadline: only the watchdog ends it.
                "sleep 600\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            install_stub_sampler(temp)
            package = temp / "ExampleTests"
            package.mkdir()
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS"] = "1"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 124, completed.stdout)
            self.assertEqual(completed.stdout.count("timed out after 1s"), 2)
            self.assertIn("retrying ^ExampleTests\\.HangingSuite/ once", completed.stdout)
            self.assertIn("stub sample of", completed.stdout)


    def test_a_failing_suite_does_not_stop_the_suites_after_it(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "printf '%s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then\n"
                "  echo 'ExampleTests.AFailingSuite/testOne()'\n"
                "  echo 'ExampleTests.BHangingSuite/testTwo()'\n"
                "  echo 'ExampleTests.CPassingSuite/testThree()'\n"
                "  exit 0\n"
                "fi\n"
                "if [[ \"$*\" == *AFailingSuite* ]]; then\n"
                "  echo 'Test run with 1 test failed after 0.001 seconds.'\n"
                "  exit 17\n"
                "fi\n"
                "if [[ \"$*\" == *BHangingSuite* ]]; then\n"
                "  sleep 600\n"
                "fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            install_stub_sampler(temp)
            package = temp / "ExampleTests"
            package.mkdir()
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)
            env["CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS"] = "1"

            completed = run_runner(package, env)

            # The first failure's status, after every suite ran.
            self.assertEqual(completed.returncode, 17, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertTrue(any("CPassingSuite" in call for call in invocations), invocations)
            self.assertIn("Swift test suites: 1 passed, 2 failed", completed.stdout)
            self.assertIn("FAIL (exit 17) ^ExampleTests\\.AFailingSuite/", completed.stdout)
            self.assertIn("FAIL (timed out) ^ExampleTests\\.BHangingSuite/", completed.stdout)
            self.assertIn("PASS ^ExampleTests\\.CPassingSuite/", completed.stdout)


    def test_cmux_next_builds_the_web_bundles_before_the_swift_build(self) -> None:
        """The bundles are build output (cx-vn5). Without them AgentPaneView.init returns nil
        and the pane suites crash on the fleet (_setIgnoreFocusEngine, aws-m4pro-2 and -3)."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "printf 'swift %s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then echo 'ExampleTests.Suite/testOne()'; exit 0; fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            ensure = temp / "ensure"
            ensure.write_text(
                "#!/usr/bin/env bash\n"
                "printf 'ensure %s\\n' \"$PWD\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "exit \"${FAKE_ENSURE_STATUS:-0}\"\n",
                encoding="utf-8",
            )
            ensure.chmod(0o755)
            next_package = temp / "Packages" / "macOS" / "CmuxNext"
            next_package.mkdir(parents=True)
            other_package = temp / "Packages" / "macOS" / "CmuxCore"
            other_package.mkdir(parents=True)
            # The CmuxNext path also resolves the live-daemon cmux-tui (pin-cmux-tui.sh). Unstubbed,
            # that downloaded a published tree from files.cmux.com: 88 MB that took past the
            # runner deadline on 2026-10-21 (no tree published in 30 commits, a slow host). A test
            # of the runner never reaches the network; a curl first on PATH says if it does.
            network = temp / "network.txt"
            fake_curl = temp / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                "printf 'curl %s\\n' \"$*\" >> \"$CMUX_TEST_NETWORK_CALLS\"\n"
                "exit 7\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            # No hosted cmux-tui to resolve: the live-daemon tree has its own test
            # (test_an_unpublished_tree_falls_back_to_the_newest_published_one).
            pin = temp / "pin"
            pin.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            pin.chmod(0o755)
            env = os.environ.copy()
            env.pop("CMUX_NEXT_TUI_TREE_PATH", None)
            env["CMUX_PIN_CMUX_TUI"] = str(pin)
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)
            env["CMUX_ENSURE_WEB_BUNDLES"] = str(ensure)
            env["CMUX_TEST_NETWORK_CALLS"] = str(network)

            completed = run_runner(next_package, env)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertFalse(network.exists() and network.read_text(encoding="utf-8").strip(),
                             network.read_text(encoding="utf-8") if network.exists() else "")
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertTrue(invocations[0].startswith("ensure "), invocations)
            self.assertTrue(same_path(invocations[0][len("ensure "):], ROOT), invocations)
            self.assertIn("test list", invocations[1])

            calls.write_text("", encoding="utf-8")
            completed = run_runner(other_package, env)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertFalse(
                [line for line in calls.read_text(encoding="utf-8").splitlines() if line.startswith("ensure")]
            )

            calls.write_text("", encoding="utf-8")
            env["FAKE_ENSURE_STATUS"] = "3"
            completed = run_runner(next_package, env)
            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 1, invocations)
            self.assertTrue(same_path(invocations[0][len("ensure "):], ROOT), invocations)

    def test_an_unpublished_tree_falls_back_to_the_newest_published_one(self) -> None:
        """A fleet suite step for a head whose own cmux-tui tree is not published yet ran the
        live-daemon suites against nothing: 131 of 198 CmuxNext suite steps on 2026-10-12 skipped
        them. When the head changes no cmux-tui path (pin-cmux-tui.sh fallback-key prints a key, as
        PR CI's CMUX_TUI_TREE_BASE_FALLBACK), the suites get that published tree; otherwise they
        still skip."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then echo 'ExampleTests.Suite/testOne()'; exit 0; fi\n"
                "printf 'key=%s path=%s\\n' \"${CMUX_TUI_TREE_KEY:-}\" \"${CMUX_NEXT_TUI_TREE_PATH:-}\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            ensure = temp / "ensure"
            ensure.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            ensure.chmod(0o755)
            # The head's own tree is never published; tree "older" is. fallback-key prints it
            # unless FAKE_HEAD_CHANGES_TUI is set (a head that changes cmux-tui gets no fallback).
            pin = temp / "pin"
            pin.write_text(
                "#!/usr/bin/env bash\n"
                "dir=\"$FAKE_TREES/${CMUX_TUI_TREE_KEY:-own}\"\n"
                "case \"$1\" in\n"
                "  path) echo \"$dir/cmux-tui\" ;;\n"
                "  fetch) [ \"${CMUX_TUI_TREE_KEY:-}\" = older ] || exit 1\n"
                "         mkdir -p \"$dir\" && printf '#!/bin/sh\\n' > \"$dir/cmux-tui\" && chmod +x \"$dir/cmux-tui\" ;;\n"
                "  fallback-key) [ -z \"${FAKE_HEAD_CHANGES_TUI:-}\" ] || exit 1; echo older ;;\n"
                "  *) exit 2 ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            pin.chmod(0o755)
            next_package = temp / "Packages" / "macOS" / "CmuxNext"
            next_package.mkdir(parents=True)
            env = os.environ.copy()
            env.pop("CMUX_NEXT_TUI_TREE_PATH", None)
            env.pop("CMUX_TUI_TREE_KEY", None)
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)
            env["CMUX_ENSURE_WEB_BUNDLES"] = str(ensure)
            env["CMUX_PIN_CMUX_TUI"] = str(pin)
            env["FAKE_TREES"] = str(temp / "trees")

            completed = run_runner(next_package, env)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(
                calls.read_text(encoding="utf-8").splitlines(),
                [f"key=older path={temp / 'trees' / 'older' / 'cmux-tui'}"],
                completed.stdout,
            )

            calls.write_text("", encoding="utf-8")
            env["FAKE_HEAD_CHANGES_TUI"] = "1"
            completed = run_runner(next_package, env)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 1, invocations)
            self.assertTrue(invocations[0].startswith("key= "), invocations)

    def test_string_catalogs_compile_after_the_build_and_before_the_suites(self) -> None:
        """cx-v2k: swift build copies String Catalogs uncompiled, so QuitAlertContent,
        RefusalLocalization, TerminalHostLossBanner, TerminalStatusBannerTranslation and
        SettingsText failed on the fleet only (cmux-next.yml compiles them)."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            calls = temp / "calls.txt"
            fake_swift = temp / "swift"
            write_fake_swift(fake_swift, 
                "#!/usr/bin/env bash\n"
                "printf 'swift %s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "if [[ \"$*\" == *\"test list\"* ]]; then echo 'ExampleTests.Suite/testOne()'; exit 0; fi\n"
                "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            compile_catalogs = temp / "compile"
            compile_catalogs.write_text(
                "#!/usr/bin/env bash\n"
                "printf 'compile %s\\n' \"$PWD\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                "exit \"${FAKE_COMPILE_STATUS:-0}\"\n",
                encoding="utf-8",
            )
            compile_catalogs.chmod(0o755)
            package = temp / "ExampleTests"
            (package / "Sources" / "Example" / "Resources").mkdir(parents=True)
            (package / "Sources" / "Example" / "Resources" / "Localizable.xcstrings").write_text("{}", encoding="utf-8")
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            env["CMUX_SWIFT_TEST_CALLS"] = str(calls)
            env["CMUX_COMPILE_STRING_CATALOGS"] = str(compile_catalogs)

            completed = run_runner(package, env)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            invocations = calls.read_text(encoding="utf-8").splitlines()
            self.assertIn("test list", invocations[0])
            self.assertTrue(invocations[1].startswith("compile "), invocations)
            self.assertTrue(same_path(invocations[1][len("compile "):], package), invocations)
            self.assertIn("--skip-build", invocations[2])

            calls.write_text("", encoding="utf-8")
            env["FAKE_COMPILE_STATUS"] = "4"
            completed = run_runner(package, env)
            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            self.assertFalse([line for line in calls.read_text(encoding="utf-8").splitlines() if "--skip-build" in line])

    def _write_fake_swift(self, temp: pathlib.Path, body: str) -> None:
        # Every call appends "start <suite>" and "end <suite>" lines to
        # $CMUX_SWIFT_TEST_EVENTS; the order of the lines (each one O_APPEND
        # write) tells whether suites overlapped. A body can wait_for('start',
        # 'OtherSuite') to make an overlap certain instead of likely.
        fake_swift = temp / "swift"
        write_fake_swift(fake_swift, 
            "#!/usr/bin/env python3\n"
            "import os, sys, time\n"
            "args = sys.argv[1:]\n"
            "with open(os.environ['CMUX_SWIFT_TEST_CALLS'], 'a') as calls:\n"
            "    calls.write(' '.join(args) + '\\n')\n"
            "suites = os.environ['FAKE_SUITES'].split()\n"
            "if args[:2] == ['test', 'list']:\n"
            "    for suite in suites:\n"
            "        print(f'ExampleTests.{suite}/testOne()')\n"
            "    raise SystemExit(0)\n"
            "selected = args[args.index('--filter') + 1]\n"
            "suite = next(s for s in suites if s in selected)\n"
            "def event(kind):\n"
            "    with open(os.environ['CMUX_SWIFT_TEST_EVENTS'], 'a') as events:\n"
            "        events.write(f'{kind} {suite}\\n')\n"
            f"def wait_for(kind, name, limit={WAIT_FOR_EVENT_SECONDS}):\n"
            "    deadline = time.monotonic() + limit\n"
            "    while time.monotonic() < deadline:\n"
            "        with open(os.environ['CMUX_SWIFT_TEST_EVENTS']) as events:\n"
            "            if any(line.split()[:2] == [kind, name] for line in events):\n"
            "                return True\n"
            "        time.sleep(0.02)\n"
            "    return False\n"
            "event('start')\n"
            + body
            + "event('end')\n",
            encoding="utf-8",
        )
        fake_swift.chmod(0o755)

    def _jobs_env(self, temp: pathlib.Path, suites: list[str], jobs: str) -> dict[str, str]:
        env = os.environ.copy()
        env["PATH"] = f"{temp}:{env['PATH']}"
        env["CMUX_SWIFT_TEST_CALLS"] = str(temp / "calls.txt")
        env["CMUX_SWIFT_TEST_EVENTS"] = str(temp / "events.txt")
        env["FAKE_SUITES"] = " ".join(suites)
        env["CMUX_SWIFT_TEST_SUITE_JOBS"] = jobs
        return env

    @staticmethod
    def _overlapped(events_path: pathlib.Path, first: str, second: str) -> bool:
        return overlapped_in_order(events_path.read_text(encoding="utf-8").splitlines(), first, second)

    def test_concurrent_suites_print_whole_blocks_under_their_own_header(self) -> None:
        """CMUX_SWIFT_TEST_SUITE_JOBS runs suites at once; each suite's output stays
        one block after a header that names the suite, never interleaved."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            suites = ["AlphaSuite", "BetaSuite"]
            self._write_fake_swift(
                temp,
                # Both suites print only once both have started, so their lines
                # are written at the same time.
                "wait_for('start', 'BetaSuite' if suite == 'AlphaSuite' else 'AlphaSuite')\n"
                "for index in range(5):\n"
                "    print(f'{suite} line {index}', flush=True)\n"
                "    time.sleep(0.1)\n"
                "print('Test run with 1 test passed after 0.001 seconds.', flush=True)\n",
            )
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "2")

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertTrue(
                self._overlapped(temp / "events.txt", "AlphaSuite", "BetaSuite"),
                "the two suites did not run at the same time",
            )
            lines = completed.stdout.splitlines()
            for suite in suites:
                body = [index for index, line in enumerate(lines) if line.startswith(f"{suite} line ")]
                self.assertEqual(len(body), 5, completed.stdout)
                self.assertEqual(body, list(range(body[0], body[0] + 5)), completed.stdout)
                header = lines[body[0] - 1]
                self.assertIn("--filter", header, completed.stdout)
                self.assertIn(suite, header, completed.stdout)
            calls = (temp / "calls.txt").read_text(encoding="utf-8").splitlines()
            for call in calls[1:]:
                self.assertIn("--ignore-lock", call)

    def test_concurrent_run_exits_with_the_first_failure_in_suite_order(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            suites = ["APassingSuite", "BSlowFailingSuite", "CFastFailingSuite", "DPassingSuite"]
            self._write_fake_swift(
                temp,
                # C fails while B runs, and B fails only after C ended.
                "if suite == 'BSlowFailingSuite':\n"
                "    wait_for('end', 'CFastFailingSuite')\n"
                "    print('Test run with 1 test failed after 1 seconds.')\n"
                "    event('end')\n"
                "    raise SystemExit(17)\n"
                "if suite == 'CFastFailingSuite':\n"
                "    wait_for('start', 'BSlowFailingSuite')\n"
                "    print('Test run with 1 test failed after 0.001 seconds.')\n"
                "    event('end')\n"
                "    raise SystemExit(23)\n"
                "print('Test run with 1 test passed after 0.001 seconds.')\n",
            )
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "4")

            completed = run_runner(package, env)

            # C fails first in time; B is first in suite order and decides the status.
            self.assertEqual(completed.returncode, 17, completed.stdout)
            events = (temp / "events.txt").read_text(encoding="utf-8").splitlines()
            self.assertTrue(overlapped_in_order(events, "BSlowFailingSuite", "CFastFailingSuite"), events)
            self.assertLess(events.index("end CFastFailingSuite"), events.index("end BSlowFailingSuite"), events)
            summary = completed.stdout[completed.stdout.index("Swift test suites:"):].splitlines()
            self.assertEqual(summary[0], "Swift test suites: 2 passed, 2 failed", completed.stdout)
            self.assertEqual(
                [line.strip() for line in summary[1:]],
                [
                    "PASS ^ExampleTests\\.APassingSuite/",
                    "FAIL (exit 17) ^ExampleTests\\.BSlowFailingSuite/",
                    "FAIL (exit 23) ^ExampleTests\\.CFastFailingSuite/",
                    "PASS ^ExampleTests\\.DPassingSuite/",
                ],
                completed.stdout,
            )

    def test_summary_lists_every_suite_when_suites_outnumber_jobs(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            suites = [f"Suite{index:02d}" for index in range(12)]
            self._write_fake_swift(
                temp,
                "time.sleep(0.05 * (len(suites) - suites.index(suite)) % 0.3)\n"
                "print('Test run with 1 test passed after 0.001 seconds.')\n",
            )
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "3")

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            summary = completed.stdout[completed.stdout.index("Swift test suites:"):].splitlines()
            self.assertEqual(summary[0], "Swift test suites: 12 passed, 0 failed", completed.stdout)
            self.assertEqual(
                [line.strip() for line in summary[1:]],
                [f"PASS ^ExampleTests\\.{suite}/" for suite in suites],
            )
            starts = [line for line in (temp / "events.txt").read_text().splitlines() if line.startswith("start")]
            self.assertEqual(len(starts), 12)

    def test_one_job_keeps_the_serial_run(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            suites = ["AlphaSuite", "BetaSuite"]
            self._write_fake_swift(
                temp,
                # A parallel run would start BetaSuite while AlphaSuite waits
                # here; a serial run never does, and Alpha goes on after 3 s.
                "if suite == 'AlphaSuite':\n"
                "    wait_for('start', 'BetaSuite', limit=3)\n"
                "print('Test run with 1 test passed after 0.3 seconds.')\n",
            )
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "1")

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertFalse(self._overlapped(temp / "events.txt", "AlphaSuite", "BetaSuite"))
            calls = (temp / "calls.txt").read_text(encoding="utf-8").splitlines()
            for call in calls[1:]:
                self.assertNotIn("--ignore-lock", call)

    def test_a_locked_build_database_is_retried_not_reported(self) -> None:
        """Fleet run 19bb98813274 (aws-m4pro-7): with --ignore-lock, two suites at once
        still open .build/build.db; SwiftPM refused one with "database is locked" before
        any test ran, and the suite failed as "no tests found"."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            attempts = temp / "attempts.txt"
            self._write_fake_swift(
                temp,
                "count = int(open(os.environ['FAKE_ATTEMPTS']).read() or 0) if os.path.exists(os.environ['FAKE_ATTEMPTS']) else 0\n"
                "open(os.environ['FAKE_ATTEMPTS'], 'w').write(str(count + 1))\n"
                "if suite == 'LockedSuite' and count < 2:\n"
                "    print('error: unable to attach DB: error: accessing build database \"/x/.build/build.db\": '\n"
                "          'database is locked Possibly there are two concurrent builds running in the same filesystem location.')\n"
                "    print(\"error: no tests found; create a target in the 'Tests' directory\")\n"
                "    event('end')\n"
                "    raise SystemExit(1)\n"
                "print('Test run with 1 test passed after 0.001 seconds.')\n",
            )
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, ["LockedSuite"], "2")
            env["FAKE_ATTEMPTS"] = str(attempts)

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(attempts.read_text(encoding="utf-8"), "3")
            self.assertIn("build database was locked", completed.stdout)
            self.assertIn("PASS ^ExampleTests\\.LockedSuite/", completed.stdout)

    def test_invalid_job_count_is_refused(self) -> None:
        for jobs in ("0", "two", "-3"):
            with self.subTest(jobs=jobs), tempfile.TemporaryDirectory() as temp_dir:
                temp = pathlib.Path(temp_dir)
                self._write_fake_swift(temp, "print('Test run with 1 test passed after 0.001 seconds.')\n")
                package = temp / "ExampleTests"
                package.mkdir()
                env = self._jobs_env(temp, ["AlphaSuite"], jobs)

                completed = run_runner(package, env)

                self.assertEqual(completed.returncode, 2, completed.stdout)
                self.assertIn("CMUX_SWIFT_TEST_SUITE_JOBS", completed.stdout)
                self.assertFalse((temp / "calls.txt").exists())

    def _admission_run(self, repetitions: str, failure: str = ""):
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            self._write_fake_swift(temp,
                "import pathlib\n"
                "with open(os.environ['ADMISSION_PIDS'], 'a') as pids:\n"
                "    pids.write(str(os.getpid()) + '\\n')\n"
                "count = len(pathlib.Path(os.environ['ADMISSION_PIDS']).read_text().splitlines())\n"
                "if count == 3:\n"
                "    failure = os.environ.get('ADMISSION_FAILURE', '')\n"
                "    if failure == 'timeout': raise SystemExit(124)\n"
                "    if failure == 'fail': raise SystemExit(7)\n"
                "    if failure == 'empty': raise SystemExit(0)\n"
                "    if failure == 'locked':\n"
                "        print('unable to attach DB: database is locked')\n"
                "        raise SystemExit(1)\n"
                "print('Test run with 1 test passed after 0.001 seconds.')\n")
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, ["Alpha"], "1")
            env.update(ADMISSION_PIDS=str(temp / "pids"), ADMISSION_FAILURE=failure)
            completed = run_runner(package, env, extra_args=("--repeat", repetitions))
            calls = temp / "calls.txt"
            pids = temp / "pids"
            return (completed, calls.read_text().splitlines() if calls.exists() else [],
                    pids.read_text().splitlines() if pids.exists() else [])

    def test_admission_builds_once_and_runs_twenty_fresh_processes(self) -> None:
        completed, calls, pids = self._admission_run("20")
        self.assertEqual(completed.returncode, 0, completed.stdout)
        self.assertEqual(len(calls), 21, calls)
        self.assertIn("test list", calls[0])
        self.assertTrue(all("--skip-build" in call for call in calls[1:]), calls)
        self.assertEqual(len(set(pids)), 20, pids)
        self.assertIn("20/20 passed (no retries)", completed.stdout)
        self.assertEqual(completed.stdout.count("ci-repeat "), 20)

    def test_admission_keeps_the_first_failed_repetition(self) -> None:
        for failure, status in (("fail", 7), ("timeout", 124), ("locked", 1), ("empty", 1)):
            with self.subTest(failure=failure):
                completed, calls, pids = self._admission_run("20", failure)
                self.assertEqual(completed.returncode, status, completed.stdout)
                self.assertEqual(len(calls), 4, calls)
                self.assertEqual(len(pids), 3, pids)
                self.assertIn("2/20 passed (no retries)", completed.stdout)
                self.assertNotIn("retrying", completed.stdout)
                self.assertNotIn("20/20 passed", completed.stdout)

    def test_invalid_admission_count_is_refused_before_building(self) -> None:
        for count in ("0", "-1", "two", "10000", "99999999999999999999"):
            with self.subTest(count=count):
                completed, calls, pids = self._admission_run(count)
                self.assertEqual(completed.returncode, 2, completed.stdout)
                self.assertIn("--repeat", completed.stdout)
                self.assertEqual(calls, [])
                self.assertEqual(pids, [])

    def _shard_run(self, shard: str, suites: list[str]) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            self._write_fake_swift(temp, "print('Test run with 1 test passed after 0.001 seconds.')\n")
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "2")
            env["CMUX_SWIFT_TEST_SHARD"] = shard
            completed = run_runner(package, env)
            calls_path = temp / "calls.txt"
            calls = calls_path.read_text(encoding="utf-8").splitlines() if calls_path.exists() else []
            return completed, calls

    def test_shards_split_the_sorted_suites_round_robin_and_cover_each_once(self) -> None:
        """CMUX_SWIFT_TEST_SHARD=i/n: every shard builds (test list), then runs only
        its suites; together the shards run every suite exactly once."""
        suites = ["Echo", "Alpha", "Delta", "Bravo", "Foxtrot", "Charlie", "Golf"]
        seen: list[str] = []
        for index in range(1, 4):
            completed, calls = self._shard_run(f"{index}/3", suites)
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("test list", calls[0])
            ran = sorted(next(s for s in suites if f".{s}/" in call) for call in calls[1:])
            expected = sorted(suites)[index - 1 :: 3]
            self.assertEqual(ran, expected, completed.stdout)
            self.assertIn(f"Swift test shard {index}/3: {len(expected)} of {len(suites)} suites", completed.stdout)
            self.assertIn(f"Swift test suites: {len(expected)} passed, 0 failed", completed.stdout)
            seen.extend(ran)
        self.assertEqual(sorted(seen), sorted(suites))

    def test_a_shard_without_suites_passes_after_the_build(self) -> None:
        completed, calls = self._shard_run("3/3", ["Alpha", "Bravo"])
        self.assertEqual(completed.returncode, 0, completed.stdout)
        self.assertEqual(len(calls), 1, calls)
        self.assertIn("Swift test shard 3/3: 0 of 2 suites", completed.stdout)

    def test_invalid_shard_is_refused_before_the_build(self) -> None:
        for shard in ("0/2", "3/2", "1", "a/b", "1/0", "/2", "1/2/3"):
            with self.subTest(shard=shard):
                completed, calls = self._shard_run(shard, ["Alpha"])
                self.assertEqual(completed.returncode, 2, completed.stdout)
                self.assertIn("CMUX_SWIFT_TEST_SHARD", completed.stdout)
                self.assertEqual(calls, [])

    def _suites_run(self, only: str, suites: list[str]) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            self._write_fake_swift(temp, "print('Test run with 1 test passed after 0.001 seconds.')\n")
            package = temp / "ExampleTests"
            package.mkdir()
            env = self._jobs_env(temp, suites, "2")
            env["CMUX_SWIFT_TEST_SUITES"] = only
            completed = run_runner(package, env)
            calls_path = temp / "calls.txt"
            calls = calls_path.read_text(encoding="utf-8").splitlines() if calls_path.exists() else []
            return completed, calls

    def test_named_suites_run_alone(self) -> None:
        """CMUX_SWIFT_TEST_SUITES runs only the named suites (bare or Target.Suite),
        so a fleet step can run one suite of a package."""
        completed, calls = self._suites_run("Charlie,ExampleTests.Alpha", ["Alpha", "Bravo", "Charlie", "Delta"])
        self.assertEqual(completed.returncode, 0, completed.stdout)
        self.assertIn("test list", calls[0])
        ran = sorted(next(s for s in ["Alpha", "Bravo", "Charlie", "Delta"] if f".{s}/" in call) for call in calls[1:])
        self.assertEqual(ran, ["Alpha", "Charlie"], completed.stdout)
        self.assertIn("Swift test suites: 2 passed, 0 failed", completed.stdout)

    def test_a_named_suite_the_package_lacks_is_refused(self) -> None:
        completed, calls = self._suites_run("Alpha,Zulu", ["Alpha", "Bravo"])
        self.assertEqual(completed.returncode, 2, completed.stdout)
        self.assertIn("CMUX_SWIFT_TEST_SUITES names Zulu", completed.stdout)
        self.assertEqual(len(calls), 1, calls)

    # Test sources for the pre-build name scan: every way a suite's name reaches
    # the source that a declaration regex could miss.
    SUITE_SOURCES = {
        "Tests/ExampleTests/AlphaTests.swift": "import Testing\n@Suite struct Alpha {\n  @Test func one() {}\n}\n",
        # Attributes on their own lines, a display name, a trait, a global actor.
        "Tests/ExampleTests/BravoTests.swift": (
            "import Testing\n"
            "@Suite(\n"
            "    \"Bravo display name\",\n"
            "    .serialized\n"
            ")\n"
            "@MainActor\n"
            "final class Bravo {\n"
            "  @Test func one() {}\n"
            "}\n"
        ),
        "Tests/ExampleTests/CharlieTests.swift": "import XCTest\nfinal class Charlie: XCTestCase {\n  func testOne() {}\n}\n",
        # A nested suite, and a suite whose tests live in an extension of it.
        "Tests/ExampleTests/Nested.swift": (
            "import Testing\n"
            "enum Outer {}\n"
            "extension Outer {\n"
            "  @Suite(\"Inner\") struct Inner {\n"
            "    @Test func one() {}\n"
            "  }\n"
            "}\n"
            "extension Delta {\n"
            "  @Test func one() {}\n"
            "}\n"
        ),
    }

    def _sources_run(self, only: str, other_package_suite: str = "") -> tuple[subprocess.CompletedProcess[str], list[str]]:
        """A package under Packages/ with test sources; another package beside it
        declares other_package_suite in its own tests."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            self._write_fake_swift(temp, "print('Test run with 1 test passed after 0.001 seconds.')\n")
            package = temp / "Packages" / "macOS" / "ExampleTests"
            for relative, text in self.SUITE_SOURCES.items():
                (package / relative).parent.mkdir(parents=True, exist_ok=True)
                (package / relative).write_text(text, encoding="utf-8")
            if other_package_suite:
                other = temp / "Packages" / "macOS" / "OtherKit"
                (other / "Tests" / "OtherKitTests").mkdir(parents=True)
                (other / "Package.swift").write_text("// OtherKit\n", encoding="utf-8")
                (other / "Tests" / "OtherKitTests" / "Suite.swift").write_text(
                    f"import Testing\n@Suite\nstruct {other_package_suite} {{}}\n", encoding="utf-8")
            env = self._jobs_env(temp, ["Alpha", "Bravo", "Charlie", "Inner", "Delta"], "2")
            env["CMUX_SWIFT_TEST_SUITES"] = only
            completed = run_runner(package, env)
            calls_path = temp / "calls.txt"
            calls = calls_path.read_text(encoding="utf-8").splitlines() if calls_path.exists() else []
            return completed, calls

    def test_a_name_no_test_source_mentions_is_refused_before_the_build(self) -> None:
        """A typo cost a whole build (11 and 58 minutes on the fleet, 2026-11-16)
        before the check after `swift test list` refused it. Now no swift build
        or list runs: the fake records every such call."""
        for only in ("Zulu", "Alpha,Zulu", "ExampleTests.Zulu", "Alph"):
            with self.subTest(only=only):
                completed, calls = self._sources_run(only)
                self.assertEqual(completed.returncode, 2, completed.stdout)
                bad = only.split(",")[-1]
                self.assertIn(f"CMUX_SWIFT_TEST_SUITES names {bad}, which is not a suite of", completed.stdout)
                self.assertEqual(calls, [], completed.stdout)
                self.assertNotIn("ci-phase build-and-list", completed.stdout)

    def test_a_refused_name_says_which_package_has_it(self) -> None:
        completed, calls = self._sources_run("MacScreenHubTests", other_package_suite="MacScreenHubTests")
        self.assertEqual(completed.returncode, 2, completed.stdout)
        self.assertIn("MacScreenHubTests is in Packages/macOS/OtherKit", completed.stdout)
        self.assertEqual(calls, [], completed.stdout)

    def test_names_the_test_sources_declare_pass_the_scan(self) -> None:
        """Bare and Target.Suite names, a multi-line attribute, an XCTest class, a
        nested suite with a display name and a suite extended elsewhere all pass
        the scan and run after the build."""
        for only, ran in (
            ("Alpha", ["Alpha"]),
            ("ExampleTests.Alpha", ["Alpha"]),
            ("Bravo", ["Bravo"]),
            ("Charlie,Inner,Delta", ["Charlie", "Delta", "Inner"]),
        ):
            with self.subTest(only=only):
                completed, calls = self._sources_run(only)
                self.assertEqual(completed.returncode, 0, completed.stdout)
                self.assertIn("test list", calls[0])
                self.assertEqual(
                    sorted(next(s for s in ran if f".{s}/" in call) for call in calls[1:]), ran, completed.stdout)

    def test_a_package_without_test_sources_leaves_the_names_to_the_build(self) -> None:
        """No source to scan: the scan cannot tell, so the build and its list decide."""
        completed, calls = self._suites_run("Zulu", ["Alpha"])
        self.assertEqual(completed.returncode, 2, completed.stdout)
        self.assertIn("CMUX_SWIFT_TEST_SUITES names Zulu", completed.stdout)
        self.assertIn("test list", calls[0])

    def test_an_invalid_suite_list_is_refused_before_the_build(self) -> None:
        for only in ("Alpha;rm", ",Alpha", "Alpha,", "Al pha", "^Alpha/"):
            with self.subTest(only=only):
                completed, calls = self._suites_run(only, ["Alpha"])
                self.assertEqual(completed.returncode, 2, completed.stdout)
                self.assertIn("CMUX_SWIFT_TEST_SUITES", completed.stdout)
                self.assertEqual(calls, [])


# The fake toolchain for CMUX_SWIFT_TEST_DIRECT=1: `swift` lists and builds,
# `xcrun` finds the tools, and the fake xctest and swiftpm-testing-helper record
# each run (argv, working directory, the environment SwiftPM gives them) and
# act out FAKE_BEHAVIOR[<test or suite name>]: pass, fail, crash, hang, empty.
FAKE_DIRECT_SWIFT = r"""#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
with open(os.environ["CMUX_SWIFT_TEST_CALLS"], "a") as calls:
    calls.write("swift " + " ".join(args) + "\n")
xctests = os.environ["FAKE_XCTESTS"].split()
swift_tests = os.environ["FAKE_SWIFT_TESTS"].split()
if args[:2] == ["test", "list"]:
    listed = xctests if "--disable-swift-testing" in args else sorted(xctests + swift_tests)
    if "--disable-swift-testing" in args and os.environ.get("FAKE_EVENTS"):
        # The list ends only after the catalog compile started (event order).
        import time
        with open(os.environ["FAKE_EVENTS"], "a") as events:
            events.write("start xctest-list\n")
        deadline = time.monotonic() + float(os.environ["FAKE_WAIT_SECONDS"])
        while time.monotonic() < deadline:
            with open(os.environ["FAKE_EVENTS"]) as events:
                if any(line.split()[:2] == ["start", "catalogs"] for line in events):
                    break
            time.sleep(0.02)
        with open(os.environ["FAKE_EVENTS"], "a") as events:
            events.write("end xctest-list\n")
    print("\n".join(listed))
    raise SystemExit(0)
if args[:1] == ["build"] and "--show-bin-path" in args:
    print(os.environ["FAKE_BIN_PATH"])
    raise SystemExit(0)
print("swift was asked to run tests in direct mode")
raise SystemExit(99)
"""

FAKE_DIRECT_XCRUN = r"""#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
root = os.environ["FAKE_TOOLS"]
if args == ["--find", "xctest"]:
    print(root + "/Developer/usr/bin/xctest")
elif args == ["--find", "swift-test"]:
    print(root + "/Toolchain/usr/bin/swift-test")
elif args == ["--sdk", "macosx", "--show-sdk-platform-path"]:
    print(root + "/MacOSX.platform")
elif args == ["--sdk", "macosx", "--show-sdk-path"]:
    print(root + "/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
else:
    raise SystemExit(f"fake xcrun: unexpected {args}")
"""

FAKE_DIRECT_RUNNER = r"""#!/usr/bin/env python3
import json, os, re, signal, sys, time
tool = os.path.basename(sys.argv[0])
args = sys.argv[1:]
env = {key: os.environ.get(key) for key in
       ("SWIFT_TESTING_ENABLED", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "SDKROOT")}
with open(os.environ["CMUX_DIRECT_CALLS"], "a") as calls:
    calls.write(json.dumps({"tool": tool, "args": args, "cwd": os.getcwd(), "env": env}) + "\n")
behavior = json.loads(os.environ.get("FAKE_BEHAVIOR", "{}"))
def act(names):
    for name in names:
        for key, value in behavior.items():
            if key in name:
                return value
    return "pass"
if tool == "xctest":
    selected = args[args.index("-XCTest") + 1].split(",")
    action = act(selected)
    for name in selected:
        print(f"Test Case '-[{name}]' started.", flush=True)
else:
    pattern = args[args.index("--filter") + 1]
    selected = [name for name in os.environ["FAKE_SWIFT_TESTS"].split() if re.search(pattern, name)]
    action = act(selected)
    print("Test run started.", flush=True)
if action == "hang":
    time.sleep(600)
if action == "crash":
    os.kill(os.getpid(), signal.SIGTRAP)
if action == "empty":
    raise SystemExit(0)
failed = action == "fail"
if tool == "xctest":
    verdict = "failed" if failed else "passed"
    print(f"Test Suite 'Selected tests' {verdict} at 2026-10-09 00:00:00.000.")
    print(f"\t Executed {len(selected)} tests, with {int(failed)} failures (0 unexpected) in 0.001 (0.001) seconds")
else:
    print(f"Test run with {len(selected)} tests {'failed' if failed else 'passed'} after 0.001 seconds.")
raise SystemExit(1 if failed else 0)
"""


class DirectBundleSuiteTests(unittest.TestCase):
    """CMUX_SWIFT_TEST_DIRECT=1: after the one build, every suite runs the built
    test bundle the way `swift test` does (xctest -XCTest for XCTest cases,
    swiftpm-testing-helper for Swift Testing), without a SwiftPM process per
    suite. Fleet run 2026-10-09: 8 parallel `swift test --skip-build` processes
    still opened .build/build.db, and "database is locked" failed AccountsModel,
    ActionCatalog, ActionCatalogLocalization, ActionContract and ActionRegistry
    after 3 retries."""

    XCTESTS = ["Example.XcSuite/testA", "Example.XcSuite/testB"]
    SWIFT_TESTS = ["Example.StSuite/one()", "Example.StSuite/two()", "Example.topLevel()"]

    def _setup(self, temp: pathlib.Path, behavior: dict[str, str] | None = None,
               xctests: list[str] | None = None, swift_tests: list[str] | None = None) -> tuple[pathlib.Path, dict[str, str]]:
        bin_dir = temp / "bin"
        bin_dir.mkdir()
        write_fake_swift(bin_dir / "swift", FAKE_DIRECT_SWIFT)
        (bin_dir / "xcrun").write_text(FAKE_DIRECT_XCRUN, encoding="utf-8")
        (bin_dir / "xcrun").chmod(0o755)
        # The runner's `python3` is this interpreter. /usr/bin/python3 on macOS
        # is an xcrun shim that exports the real SDK's SDKROOT, which the
        # runner then keeps over the fake xcrun's SDK (cmux-lawrence-2).
        (bin_dir / "python3").symlink_to(sys.executable)
        install_stub_sampler(bin_dir)
        tools = temp / "tools"
        for relative in ("Developer/usr/bin/xctest", "Toolchain/usr/libexec/swift/pm/swiftpm-testing-helper"):
            path = tools / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            # sys.executable, not /usr/bin/env: macOS strips DYLD_* from the
            # environment of SIP-protected binaries, so the record would miss them.
            path.write_text(
                FAKE_DIRECT_RUNNER.replace("#!/usr/bin/env python3", f"#!{sys.executable}", 1),
                encoding="utf-8",
            )
            path.chmod(0o755)
        (tools / "Toolchain/usr/bin").mkdir(parents=True)
        (tools / "MacOSX.platform/Developer/SDKs/MacOSX.sdk").mkdir(parents=True)
        package = temp / "Example"
        bundle = package / ".build" / "arm64-apple-macosx" / "debug" / "ExamplePackageTests.xctest"
        (bundle / "Contents" / "MacOS").mkdir(parents=True)
        (bundle / "Contents" / "MacOS" / "ExamplePackageTests").write_text("", encoding="utf-8")
        keep_warm_build(package)
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["CMUX_SWIFT_TEST_DIRECT"] = "1"
        env["CMUX_SWIFT_TEST_SUITE_JOBS"] = "2"
        env["CMUX_SWIFT_TEST_CALLS"] = str(temp / "swift-calls.txt")
        env["CMUX_DIRECT_CALLS"] = str(temp / "direct-calls.jsonl")
        env["FAKE_TOOLS"] = str(tools)
        env["FAKE_BIN_PATH"] = str(bundle.parent)
        env["FAKE_XCTESTS"] = " ".join(self.XCTESTS if xctests is None else xctests)
        env["FAKE_SWIFT_TESTS"] = " ".join(self.SWIFT_TESTS if swift_tests is None else swift_tests)
        env["FAKE_BEHAVIOR"] = json.dumps(behavior or {})
        for key in ("DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "SDKROOT", "SWIFT_TESTING_ENABLED", "DEVELOPER_DIR"):
            env.pop(key, None)
        return package, env

    @staticmethod
    def _direct_calls(temp: pathlib.Path) -> list[dict]:
        path = temp / "direct-calls.jsonl"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]

    def test_suites_run_the_built_bundle_like_swift_test(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            swift_calls = (temp / "swift-calls.txt").read_text(encoding="utf-8").splitlines()
            self.assertFalse([call for call in swift_calls if "--filter" in call], swift_calls)
            self.assertIn("test list", swift_calls[0])
            self.assertNotIn("--skip-build", swift_calls[0])
            tools = temp / "tools"
            bundle = package / ".build" / "arm64-apple-macosx" / "debug" / "ExamplePackageTests.xctest"
            binary = bundle / "Contents" / "MacOS" / "ExamplePackageTests"
            platform = tools / "MacOSX.platform" / "Developer"
            expected_env = {
                "DYLD_FRAMEWORK_PATH": f"{platform}/Library/Frameworks:{platform}/Library/PrivateFrameworks",
                "DYLD_LIBRARY_PATH": f"{platform}/usr/lib",
                "SDKROOT": str(platform / "SDKs" / "MacOSX.sdk"),
            }
            calls = self._direct_calls(temp)
            xctest = [call for call in calls if call["tool"] == "xctest"]
            helper = [call for call in calls if call["tool"] == "swiftpm-testing-helper"]
            # XCTest: one xctest run with SwiftPM's comma-joined test specifiers.
            self.assertEqual(len(xctest), 1, calls)
            self.assertEqual(
                xctest[0]["args"],
                ["-XCTest", "Example.XcSuite/testA,Example.XcSuite/testB", str(bundle)],
            )
            self.assertEqual(xctest[0]["env"], {**expected_env, "SWIFT_TESTING_ENABLED": "0"})
            # Swift Testing: the helper loads the bundle binary and filters itself.
            self.assertEqual(
                sorted(call["args"][3] for call in helper),
                sorted(["^Example\\.StSuite/", "^Example\\.topLevel\\(\\)($|/)"]),
                calls,
            )
            for call in helper:
                self.assertEqual(
                    call["args"],
                    ["--test-bundle-path", str(binary), "--filter", call["args"][3], str(binary),
                     "--testing-library", "swift-testing"],
                )
                self.assertEqual(call["env"], {**expected_env, "SWIFT_TESTING_ENABLED": None})
            # SwiftPM runs the tests in the package directory.
            for call in calls:
                self.assertEqual(pathlib.Path(call["cwd"]).resolve(), package.resolve())
            self.assertIn("Swift test suites: 3 passed, 0 failed", completed.stdout)

    def test_catalogs_compile_while_the_xctest_list_runs(self) -> None:
        """hq11 fixed-cost profile (2026-10-09, CmuxNext at 5f12dad9, 4 shards):
        after the build each shard spent 5-12 s compiling the string catalogs and
        then 7-17 s in a second `swift test list` for the XCTest names, one after
        the other. Neither needs the other: the catalogs compile while the XCTest
        list runs, given the bin path so they ask SwiftPM nothing."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            (package / "Sources" / "Example").mkdir(parents=True)
            (package / "Sources" / "Example" / "Localizable.xcstrings").write_text("{}", encoding="utf-8")
            events = temp / "events.txt"
            compile_catalogs = temp / "compile"
            compile_catalogs.write_text(
                "#!/usr/bin/env python3\n"
                "import os, time\n"
                "with open(os.environ['FAKE_EVENTS'], 'a') as e:\n"
                "    e.write(f\"start catalogs {os.environ.get('CMUX_SWIFT_BIN_PATH', '-')}\\n\")\n"
                "# The compile ends only after the XCTest list started (event order).\n"
                "deadline = time.monotonic() + float(os.environ['FAKE_WAIT_SECONDS'])\n"
                "while time.monotonic() < deadline:\n"
                "    with open(os.environ['FAKE_EVENTS']) as e:\n"
                "        if any(line.split()[:2] == ['start', 'xctest-list'] for line in e):\n"
                "            break\n"
                "    time.sleep(0.02)\n"
                "with open(os.environ['FAKE_EVENTS'], 'a') as e:\n"
                "    e.write('end catalogs\\n')\n",
                encoding="utf-8",
            )
            compile_catalogs.chmod(0o755)
            env["CMUX_COMPILE_STRING_CATALOGS"] = str(compile_catalogs)
            env["FAKE_EVENTS"] = str(events)
            env["FAKE_WAIT_SECONDS"] = str(WAIT_FOR_EVENT_SECONDS)

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            lines = events.read_text(encoding="utf-8").splitlines()
            bin_path = next(line.split()[2] for line in lines if line.split()[:2] == ["start", "catalogs"])
            self.assertEqual(bin_path, env["FAKE_BIN_PATH"])
            self.assertTrue(overlapped_in_order(lines, "catalogs", "xctest-list"), lines)
            self.assertIn("Swift test suites: 3 passed, 0 failed", completed.stdout)

    def test_a_failed_catalog_compile_or_xctest_list_fails_before_the_suites(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            (package / "Sources" / "Example").mkdir(parents=True)
            (package / "Sources" / "Example" / "Localizable.xcstrings").write_text("{}", encoding="utf-8")
            compile_catalogs = temp / "compile"
            compile_catalogs.write_text("#!/bin/sh\nexit 4\n", encoding="utf-8")
            compile_catalogs.chmod(0o755)
            env["CMUX_COMPILE_STRING_CATALOGS"] = str(compile_catalogs)

            completed = run_runner(package, env)

            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(self._direct_calls(temp), [], completed.stdout)

            compile_catalogs.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            swift = fake_swift_impl(temp / "bin" / "swift")
            swift.write_text(
                swift.read_text(encoding="utf-8").replace(
                    'if args[:2] == ["test", "list"]:',
                    'if "--disable-swift-testing" in args:\n    raise SystemExit(5)\nif args[:2] == ["test", "list"]:', 1),
                encoding="utf-8",
            )
            completed = run_runner(package, env)

            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(self._direct_calls(temp), [], completed.stdout)

    def test_failures_and_crashes_keep_swift_test_exit_status(self) -> None:
        """swift test exits 1 for a failed test and for a crashed test process
        ("Exited with unexpected signal code"); the summary keeps that."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(
                temp, {"XcSuite": "fail", "StSuite": "crash", "topLevel": "empty"}
            )

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 1, completed.stdout)
            summary = completed.stdout[completed.stdout.index("Swift test suites:"):].splitlines()
            self.assertEqual(summary[0], "Swift test suites: 0 passed, 3 failed", completed.stdout)
            self.assertEqual(
                [line.strip() for line in summary[1:]],
                [
                    "FAIL (exit 1) ^Example\\.StSuite/",
                    "FAIL (exit 1) ^Example\\.XcSuite/",
                    "FAIL (exit 1) ^Example\\.topLevel\\(\\)($|/)",
                ],
                completed.stdout,
            )
            self.assertIn("Exited with unexpected signal code 5", completed.stdout)
            self.assertIn("no completed nonzero", completed.stdout)

    def test_a_hung_bundle_is_retried_then_reported_as_timed_out(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp, {"StSuite": "hang"}, xctests=[], swift_tests=["Example.StSuite/one()"])
            env["CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS"] = "1"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 124, completed.stdout)
            self.assertIn("retrying ^Example\\.StSuite/ once", completed.stdout)
            self.assertEqual(len(self._direct_calls(temp)), 2)
            self.assertIn("FAIL (timed out) ^Example\\.StSuite/", completed.stdout)
            self.assertIn("stub sample of", completed.stdout)

    def test_shards_split_suites_in_direct_mode(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            env["CMUX_SWIFT_TEST_SHARD"] = "2/3"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("Swift test shard 2/3: 1 of 3 suites", completed.stdout)
            calls = self._direct_calls(temp)
            self.assertEqual([call["tool"] for call in calls], ["xctest"], calls)

    def test_a_missing_test_bundle_fails_before_the_suites(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            env["FAKE_BIN_PATH"] = str(temp / "nowhere")

            completed = run_runner(package, env)

            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("no .xctest bundle", completed.stdout)
            self.assertEqual(self._direct_calls(temp), [])

    def test_direct_is_the_default(self) -> None:
        """Fleet 2026-10-09 at 2914cce3af0e (CmuxNext, 1339 suites): the same 1339
        passed both ways; direct halved the summed suite time (2054 s -> 974 s)
        and had no build.db lock retries (18 with swift test at 4 shards)."""
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            del env["CMUX_SWIFT_TEST_DIRECT"]

            completed = run_runner(package, env, default_direct=None)

            self.assertEqual(completed.returncode, 0, completed.stdout)
            swift_calls = (temp / "swift-calls.txt").read_text(encoding="utf-8").splitlines()
            self.assertFalse([call for call in swift_calls if "--filter" in call], swift_calls)
            self.assertEqual(len(self._direct_calls(temp)), 3)

    def test_invalid_direct_value_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            env["CMUX_SWIFT_TEST_DIRECT"] = "yes"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 2, completed.stdout)
            self.assertIn("CMUX_SWIFT_TEST_DIRECT", completed.stdout)
            self.assertFalse((temp / "swift-calls.txt").exists())

    def test_debug_info_option_reaches_every_swift_call(self) -> None:
        """aws-m4pro-8, Xcode 26.6 (2026-10-09): dsymutil of the 444 MB CmuxNext
        test bundle took 8.1 s of every test build. CMUX_SWIFT_TEST_DEBUG_INFO=none
        passes -debug-info-format none to the list build and to every later swift
        call (with other flags they would plan a different build); dwarf adds none.
        none is the default."""
        for value, want in (("none", True), ("dwarf", False), (None, True)):
            for direct in ("1", "0"):
                with self.subTest(value=value, direct=direct), tempfile.TemporaryDirectory() as temp_dir:
                    temp = pathlib.Path(temp_dir).resolve()
                    package, env = self._setup(temp)
                    env.pop("CMUX_SWIFT_TEST_DEBUG_INFO", None)
                    if value is not None:
                        env["CMUX_SWIFT_TEST_DEBUG_INFO"] = value
                    env["CMUX_SWIFT_TEST_DIRECT"] = direct
                    if direct == "0":
                        # The fallback runs the suites through the fake swift.
                        write_fake_swift(
                            temp / "bin" / "swift",
                            "#!/usr/bin/env bash\n"
                            "printf 'swift %s\\n' \"$*\" >> \"$CMUX_SWIFT_TEST_CALLS\"\n"
                            "if [[ \"$*\" == *\"test list\"* ]]; then echo 'Example.StSuite/one()'; exit 0; fi\n"
                            "echo 'Test run with 1 test passed after 0.001 seconds.'\n",
                            encoding="utf-8",
                        )

                    completed = run_runner(package, env, default_direct=None)

                    self.assertEqual(completed.returncode, 0, completed.stdout)
                    swift_calls = (temp / "swift-calls.txt").read_text(encoding="utf-8").splitlines()
                    self.assertGreaterEqual(len(swift_calls), 2, swift_calls)
                    for call in swift_calls:
                        self.assertEqual("-debug-info-format none" in call, want, call)

    def test_invalid_debug_info_value_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir).resolve()
            package, env = self._setup(temp)
            env["CMUX_SWIFT_TEST_DEBUG_INFO"] = "line-tables"

            completed = run_runner(package, env)

            self.assertEqual(completed.returncode, 2, completed.stdout)
            self.assertIn("CMUX_SWIFT_TEST_DEBUG_INFO must be", completed.stdout)
            self.assertFalse((temp / "swift-calls.txt").exists())



def _available_cpus_swift_timeout():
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
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool_swift_timeout(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all tests finished


def _run_one_swift_timeout_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_swift_timeout():
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    if not work:
        return 0

    workers = min(len(work), min(_available_cpus_swift_timeout(), 8))
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    with _managed_fork_pool_swift_timeout(workers) as pool:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_swift_timeout_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

    elapsed = time.perf_counter() - t0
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
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
        len(sys.argv) == 1
        and os.environ.get("TEST_SWIFT_TESTING_SUITE_TIMEOUT_SERIAL") != "1"
        and _available_cpus_swift_timeout() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_swift_timeout())
    unittest.main()
