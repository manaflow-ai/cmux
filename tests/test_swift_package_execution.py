#!/usr/bin/env python3
"""Exercise the package CI step with SwiftPM process results and console output."""

from __future__ import annotations

import concurrent.futures
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[1]


LANE = ROOT / "scripts/ci/package-test-lane.sh"
# The workflow step names, and the lane script phase each one's code lives in.
PHASES = {"Run Swift package unit tests": "packages"}


def package_step(name: str) -> str:
    return f"bash '{LANE}' {PHASES[name]}\n"


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class SwiftPackageExecutionTests(unittest.TestCase):
    _NONEMPTY_CASES = (
        "Build complete!\n✔ Test run with 0 tests passed after 0.001 seconds.\n",
        "Build complete!\n◇ Test run started.\n◇ Test example() started.\n",
        "Build complete!\n",
    )
    _COMPLETED_CASES = (
        "✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\n",
        "✔ Test run with 2 tests passed after 0.001 seconds.\n",
        "Test Suite 'All tests' passed at 2026-09-23 00:00:00.\n"
        "\tExecuted 2 tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\n"
        "✔ Test run with 0 tests passed after 0.001 seconds.\n",
    )
    _PASSED_LINE = "✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.\n"
    _OTHER_FAILURE_CASES = (
        (_PASSED_LINE, 1),
        ("error: unexpected binary framework\n" + _PASSED_LINE, 42),
        ("error: unexpected binary framework\n" + _PASSED_LINE
         + "error: Exited with unexpected signal code 10\n", 1),
    )

    @classmethod
    def setUpClass(cls) -> None:
        # Pre-create shared read-only fake swift executable on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._shared_bin = Path(tempfile.mkdtemp(prefix="swift-pkg-exec-bin-"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_bin, True)
        swift = cls._shared_bin / "swift"
        swift.write_text(textwrap.dedent("""\
            #!/usr/bin/env bash
            cat "$FAKE_SWIFT_OUTPUT"
            exit "$FAKE_SWIFT_STATUS"
            """))
        swift.chmod(0o755)

        specs: list[tuple[str, dict]] = []
        for idx, output in enumerate(cls._NONEMPTY_CASES):
            specs.append((f"nonempty_{idx}", {"output": output}))
        for idx, output in enumerate(cls._COMPLETED_CASES):
            specs.append((f"completed_{idx}", {"output": output}))
        specs.extend([
            ("cosmetic_zero", {
                "output": "error: unexpected binary framework\n✔ Test run with 0 tests passed after 0.001 seconds.\n",
                "status": 1, "package": "GhosttyFixture", "ghosttykit": True,
            }),
            ("cosmetic_success", {
                "output": "error: unexpected binary framework\n✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.\n",
                "status": 1, "package": "GhosttyFixture", "ghosttykit": True,
            }),
            ("cosmetic_warning", {
                "output": "error: unexpected binary framework\n"
                          "warning: 'swift-crypto': skipping cache due to an error: The file “maintenance.lock” doesn’t exist.\n"
                          "✔ Test run with 227 tests in 27 suites passed after 0.001 seconds.\n",
                "status": 1, "package": "GhosttyFixture", "ghosttykit": True,
            }),
            ("cosmetic_source_err", {
                "output": "error: unexpected binary framework\nFoo.swift:1:2: error: x\n"
                          "✔ Test run with 227 tests in 27 suites passed after 0.001 seconds.\n",
                "status": 1, "package": "GhosttyFixture", "ghosttykit": True,
            }),
            ("non_ghosttykit", {
                "output": "error: unexpected binary framework\n✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.\n",
                "status": 1,
            }),
            ("assertion_failure", {
                "output": "✘ Test run with 2 tests failed after 0.001 seconds with 1 issue.\n",
                "status": 1,
            }),
            ("failed_pkg_continues", {
                "output": "Foo.swift:1:2: error: broken package\n",
                "status": 1, "selected_packages": ["FirstPackage", "SecondPackage"],
            }),
        ])
        for idx, (output, status) in enumerate(cls._OTHER_FAILURE_CASES):
            specs.append((f"other_fail_{idx}", {
                "output": output, "status": status, "package": "GhosttyFixture", "ghosttykit": True,
            }))

        workers = min(_usable_cpus(), len(specs), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_spec, specs))
        else:
            cls._results = dict(cls._run_spec(spec) for spec in specs)

    @classmethod
    def _run_spec(cls, spec: tuple[str, dict]) -> tuple[str, subprocess.CompletedProcess[str]]:
        name, kwargs = spec
        return name, cls._run_step(**kwargs)

    @classmethod
    def _run_step(
        cls, output: str, status: int = 0, package: str = "CmuxUpdater",
        step: str = "Run Swift package unit tests", ghosttykit: bool = False,
        selected_packages: list[str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="swift-package-execution-") as directory:
            root = Path(directory)
            selected_packages = selected_packages or [package]
            for selected_package in selected_packages:
                (root / "Packages/macOS" / selected_package).mkdir(parents=True)
                # The lane accepts only a package directory with a manifest
                # (ebd7bcd5a43); swift itself is a stub here.
                (root / "Packages/macOS" / selected_package / "Package.swift").write_text("// swift-tools-version:5.9\n")
            if ghosttykit:
                # A binaryTarget on the root xcframework, like a GhosttyKit package's manifest.
                (root / "Packages/macOS" / package / "Package.swift").write_text(
                    '.binaryTarget(name: "GhosttyKit", path: "../../../GhosttyKit.xcframework")\n'
                )
            (root / "scripts").mkdir()
            (root / "scripts/ci").symlink_to(ROOT / "scripts/ci", target_is_directory=True)
            log = root / "swift-output.txt"
            log.write_text(output)
            selected = root / "selected.txt"
            selected.write_text("".join(f"{selected_package}\n" for selected_package in selected_packages))
            env = {
                **os.environ,
                # A home of its own: the lane may add the checkout to the global git config's safe.directory.
                "HOME": str(root), "GIT_CONFIG_GLOBAL": str(root / ".gitconfig"),
                "PATH": str(cls._shared_bin) + os.pathsep + os.environ["PATH"],
                "FAKE_SWIFT_OUTPUT": str(log),
                "FAKE_SWIFT_STATUS": str(status),
                "SELECTED_PACKAGES": str(selected),
                "SELECTED_COUNT": str(len(selected_packages)),
                "HOME": str(root),
                "GIT_CONFIG_GLOBAL": str(root / ".gitconfig"),
                "RUNNER_TEMP": str(root),
                "TMPDIR": str(root),
            }
            return subprocess.run(
                ["bash", "-c", package_step(step)], cwd=root, env=env,
                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
            )

    def test_success_requires_a_completed_nonempty_test_run(self) -> None:
        for idx, output in enumerate(self._NONEMPTY_CASES):
            with self.subTest(output=output):
                result = self._results[f"nonempty_{idx}"]
                self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_completed_swift_testing_and_xctest_runs_pass(self) -> None:
        for idx, output in enumerate(self._COMPLETED_CASES):
            with self.subTest(output=output):
                result = self._results[f"completed_{idx}"]
                self.assertEqual(result.returncode, 0, result.stdout)

    def test_cosmetic_binary_diagnostic_cannot_hide_zero_tests(self) -> None:
        result = self._results["cosmetic_zero"]
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_cosmetic_binary_diagnostic_still_allows_real_success(self) -> None:
        result = self._results["cosmetic_success"]
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_cosmetic_binary_diagnostic_ignores_swiftpm_warning_error_text(self) -> None:
        result = self._results["cosmetic_warning"]
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_cosmetic_binary_diagnostic_still_rejects_source_error(self) -> None:
        result = self._results["cosmetic_source_err"]
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_binary_diagnostic_is_tolerated_only_for_ghosttykit_packages(self) -> None:
        result = self._results["non_ghosttykit"]
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_assertion_failure_exit_stays_red(self) -> None:
        result = self._results["assertion_failure"]
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_a_failed_package_is_reported_and_later_packages_still_run(self) -> None:
        # A failure must not hide the results of the packages after it, and
        # the summary table names the failed package; the lane fails at the end.
        result = self._results["failed_pkg_continues"]
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(result.stdout.count("::group::swift test "), 2, result.stdout)
        table = result.stdout.split("Swift package test results:\n", 1)[1]
        self.assertRegex(table, r"FirstPackage +failed \(exit 1\)")
        self.assertRegex(table, r"SecondPackage +failed \(exit 1\)")

    def test_binary_diagnostic_exception_does_not_hide_other_process_failures(self) -> None:
        for idx, (output, status) in enumerate(self._OTHER_FAILURE_CASES):
            with self.subTest(output=output, status=status):
                result = self._results[f"other_fail_{idx}"]
                self.assertEqual(result.returncode, status, result.stdout)


if __name__ == "__main__":
    unittest.main()
