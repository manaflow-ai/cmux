#!/usr/bin/env python3
"""run-swift-testing-suites.sh keeps its evidence folder out of the shared temp dirs.

A fleet step built CmuxNext for 63 minutes, then failed at once with
"filters.txt: No such file or directory" and ran no tests: a host disk cleaner
had removed the evidence folder (tmp.XXXXXXXXXX, made by a bare `mktemp -d`,
which on macOS always lands in the account's per-user temp dir whatever TMPDIR
says) while the build ran, because nothing had written to it for an hour.

The fake build here does to the folder its test list is written in what that
cleaner did: it removes it when it is a mktemp folder directly in a shared temp
root (TMPDIR, /tmp, macOS's DARWIN_USER_TEMP_DIR). The run must still pass.
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import socket
import subprocess
import tempfile
import unittest
import multiprocessing
import sys
import threading
import time
from pathlib import Path

RUNNER = pathlib.Path(__file__).resolve().parents[1] / "run-swift-testing-suites.sh"
DEADLINE_SECONDS = 180

# `swift --version` and `swift package resolve` answer the binary-module guard the
# runner calls before its build; `test list` acts out the sweep, then lists one
# test; every other call (the suite run) passes.
FAKE_SWIFT = r'''#!/usr/bin/env python3
import fcntl, os, re, shutil, subprocess, sys
args = sys.argv[1:]
if args[:1] == ["--version"]:
    print("Swift version 6.2 (cmux test fake)")
    raise SystemExit(0)
if args[:2] == ["package", "resolve"]:
    raise SystemExit(0)
if "test" in args and "list" in args:
    if hasattr(fcntl, "F_GETPATH"):
        out = fcntl.fcntl(1, fcntl.F_GETPATH, bytes(1024)).split(b"\0")[0].decode()
    else:
        out = os.readlink("/proc/self/fd/1")
    roots = [os.environ.get("TMPDIR", ""), "/tmp"]
    if sys.platform == "darwin":
        roots.append(subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip())
    roots = {os.path.realpath(r) for r in roots if r}
    folder = os.path.dirname(os.path.realpath(out))
    if os.path.dirname(folder) in roots and re.match(r"tmp\.[A-Za-z0-9]+$", os.path.basename(folder)):
        shutil.rmtree(folder)
        with open(os.environ["SWEPT_RECORD"], "w") as record:
            record.write(folder + "\n")
    print("ExampleTests.FirstSuite/testOne()")
    raise SystemExit(0)
print("Test run with 1 test passed after 0.001 seconds.")
'''


class EvidenceFolderTests(unittest.TestCase):
    def test_a_temp_dir_swept_during_the_build_keeps_the_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            swept = temp / "swept.txt"
            bin_dir = temp / "bin"
            bin_dir.mkdir()
            swift = bin_dir / "swift"
            swift.write_text(FAKE_SWIFT, encoding="utf-8")
            swift.chmod(0o755)
            package = temp / "ExampleTests"
            package.mkdir()
            env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "CI_"))}
            env.update(PATH=f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}", SWEPT_RECORD=str(swept),
                       CMUX_SWIFT_TEST_DIRECT="0")

            completed = subprocess.run([str(RUNNER), str(package)], cwd=temp, env=env, text=True,
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS)

            self.assertFalse(swept.exists(), "the evidence folder sat in a shared temp root: "
                             + (swept.read_text() if swept.exists() else ""))
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("FirstSuite", completed.stdout)
            # The EXIT trap removes the folder it made in the package.
            self.assertEqual(sorted(p.name for p in package.glob("tmp-swift-suites.*")), [])



class TargetedSuiteBuildTests(unittest.TestCase):
    """run-swift-testing-suites.sh builds only needed test targets on macOS SwiftBuild."""

    def _setup_multi_target(self, temp: pathlib.Path, *, swift_extra: str = ""):
        dev = temp / "Xcode.app/Contents/Developer"
        tc_bin = dev / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
        tc_libexec = dev / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm"
        platform = dev / "Platforms/MacOSX.platform"
        sdk = platform / "Developer/SDKs/MacOSX.sdk"
        bin_dir = temp / "bin"
        for d in (tc_bin, tc_libexec, platform / "Developer/Library/Frameworks", sdk, bin_dir):
            d.mkdir(parents=True, exist_ok=True)

        pkg = temp / "Multi"
        (pkg / "Tests/TargetATests").mkdir(parents=True)
        (pkg / "Tests/TargetBTests").mkdir(parents=True)
        (pkg / "Tests/TargetCTests").mkdir(parents=True)
        (pkg / "Package.swift").write_text(
            "// swift-tools-version: 6.0\n"
            "import PackageDescription\n"
            "let package = Package(name: \"Multi\", targets: [\n"
            "    .testTarget(name: \"TargetATests\"),\n"
            "    .testTarget(name: \"TargetBTests\"),\n"
            "    .testTarget(name: \"TargetCTests\"),\n"
            "])\n",
            encoding="utf-8",
        )
        (pkg / "Tests/TargetATests/A.swift").write_text(
            "import Testing\n"
            "@Suite struct ASuite { @Test func ok() {} }\n"
            "final class AXCTests: XCTestCase { func testXC() {} }\n",
            encoding="utf-8",
        )
        (pkg / "Tests/TargetBTests/B.swift").write_text(
            "import Testing\n"
            "@Suite struct SubASuite { @Test func ok() {} }\n"
            "@Suite struct BSuite { @Test func ok() {} }\n",
            encoding="utf-8",
        )
        (pkg / "Tests/TargetCTests/C.swift").write_text(
            "import Testing\n"
            "@Suite struct CSuite { @Test func ok() {} }\n",
            encoding="utf-8",
        )

        bin_products = pkg / ".build/out/Products/Debug"
        log = temp / "calls.log"
        (tc_bin / "swift-test").write_text("#!/bin/bash\nexit 0\n")
        (tc_bin / "xctest").write_text(
            "#!/bin/bash\n"
            "echo \"xctest $*\" >> \"$FAKE_LOG\"\n"
            "echo \"Test Suite 'Selected tests' passed at 2026-12-27 00:00:00.000.\"\n"
            "echo \"Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\"\n"
        )
        (tc_libexec / "swiftpm-xctest-helper").write_text(
            "#!/bin/bash\n"
            "bundle=\"$1\"; out=\"$2\"; name=$(basename \"$bundle\" .xctest)\n"
            "if [ \"$name\" = TargetATests ]; then\n"
            "  printf '{\"name\": \"All\", \"tests\": [{\"name\": \"TargetATests.AXCTests\", \"tests\": [{\"name\": \"testXC\"}]}]}\n' > \"$out\"\n"
            "else\n"
            "  printf '{\"name\": \"All\", \"tests\": []}\n' > \"$out\"\n"
            "fi\n"
        )
        (tc_libexec / "swiftpm-testing-helper").write_text(
            "#!/bin/bash\n"
            "echo \"swiftpm-testing-helper $*\" >> \"$FAKE_LOG\"\n"
            "for a in \"$@\"; do\n"
            "  if [ \"$a\" = --list-tests ]; then\n"
            "    name=$(basename \"$2\")\n"
            "    if [ \"$name\" = TargetATests ]; then echo \"TargetATests.ASuite/ok()\"; exit 0; fi\n"
            "    if [ \"$name\" = TargetBTests ]; then echo \"TargetBTests.BSuite/ok()\"; exit 0; fi\n"
            "    exit 69\n"
            "  fi\n"
            "done\n"
            "echo \"✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\"\n"
        )
        (bin_dir / "xcrun").write_text(
            "#!/bin/bash\n"
            "case \"$*\" in\n"
            f"  *\"--find swift-test\"*) echo \"{tc_bin / 'swift-test'}\" ;;\n"
            f"  *\"--find xctest\"*) echo \"{tc_bin / 'xctest'}\" ;;\n"
            f"  *\"--show-sdk-platform-path\"*) echo \"{platform}\" ;;\n"
            f"  *\"--show-sdk-path\"*) echo \"{sdk}\" ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n"
        )
        (bin_dir / "swift").write_text(
            "#!/bin/bash\n"
            "case \"$1 ${2:-}\" in \"package resolve\"|\"--version \"*) echo 'Swift version 6.4.2'; exit 0 ;; esac\n"
            "for a in \"$@\"; do\n"
            f"  if [ \"$a\" = --show-bin-path ]; then echo \"{bin_products}\"; exit 0; fi\n"
            "done\n"
            "echo \"swift $*\" >> \"$FAKE_LOG\"\n"
            f"{swift_extra}\n"
            "if [ \"$1\" = build ]; then\n"
            "  target=\"\"; prev=\"\"\n"
            "  for a in \"$@\"; do\n"
            "    if [ \"$prev\" = --target ]; then target=\"$a\"; fi\n"
            "    prev=\"$a\"\n"
            "  done\n"
            "  if [ -n \"$target\" ]; then\n"
            f"    mkdir -p \"{bin_products}/$target.xctest/Contents/MacOS\"\n"
            f"    : > \"{bin_products}/$target.xctest/Contents/MacOS/$target\"\n"
            "  fi\n"
            "  echo \"Build complete!\"\n"
            "elif [ \"$1\" = test ] && [ \"${2:-}\" = list ]; then\n"
            f"  mkdir -p \"{bin_products}/TargetATests.xctest/Contents/MacOS\"\n"
            f"  : > \"{bin_products}/TargetATests.xctest/Contents/MacOS/TargetATests\"\n"
            "  echo \"TargetATests.ASuite/ok()\"\n"
            "  echo \"TargetATests.AXCTests/testXC\"\n"
            "fi\n"
        )
        for tool in (tc_bin / "swift-test", tc_bin / "xctest", tc_libexec / "swiftpm-xctest-helper",
                     tc_libexec / "swiftpm-testing-helper", bin_dir / "xcrun", bin_dir / "swift"):
            tool.chmod(0o755)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "CI_"))}
        env.update(
            PATH=f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}",
            FAKE_LOG=str(log),
            DEVELOPER_DIR=str(dev),
            CMUX_MAIN_THREAD_CHECKER="off",
        )
        return pkg, env, log

    def test_targeted_swiftbuild_builds_only_needed_targets_and_lists_directly(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        with tempfile.TemporaryDirectory() as temp_dir:
            pkg, env, log = self._setup_multi_target(pathlib.Path(temp_dir))
            env["CMUX_SWIFT_TEST_SUITES"] = "ASuite,AXCTests"
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls = log.read_text(encoding="utf-8") if log.exists() else ""
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("swift build --target TargetATests ", calls)
            self.assertNotIn("TargetBTests", calls)  # SubASuite must not spuriously pull in TargetBTests
            self.assertNotIn("TargetCTests", calls)
            self.assertNotIn("swift test list", calls)
            self.assertIn("xctest -XCTest TargetATests.AXCTests/testXC", calls)
            self.assertIn("Swift test suites: 2 passed, 0 failed", completed.stdout)

            # Opt-out restores full swift test list path.
            log.write_text("", encoding="utf-8")
            completed2 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir,
                env={**env, "CMUX_SWIFT_SUITE_TARGETED_BUILD": "0"}, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls2 = log.read_text(encoding="utf-8")
            self.assertEqual(completed2.returncode, 0, completed2.stdout)
            self.assertIn("swift test list ", calls2)
            self.assertNotIn("--target", calls2)

    def test_manifest_missing_dep_skips_unverified_clean_rebuild(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        missing_dep_fail = (
            "if [ \"$1\" = build ]; then\n"
            "  echo \"warning: 'TargetATests-product' is missing a dependency on 'MissingMod' because dependency scan of Swift module 'TargetATests' found it\"\n"
            "  echo \"error: Ld /tmp/out/Products/Debug/TargetATests.xctest/Contents/MacOS/TargetATests normal (in target 'TargetATests-product')\"\n"
            "  echo \"Undefined symbols for architecture arm64:\"\n"
            "  echo \"  nominal type descriptor for MissingMod.Client, referenced from: TargetATests\"\n"
            "  echo \"ld: symbol(s) not found for architecture arm64\"\n"
            "  exit 1\n"
            "fi\n"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            pkg, env, log = self._setup_multi_target(pathlib.Path(temp_dir), swift_extra=missing_dep_fail)
            (pkg / ".build").mkdir(parents=True, exist_ok=True)
            # Match swiftpm_binary_module_guard stamp so the guard keeps this warm .build.
            digest = hashlib.sha256(b"Swift version 6.4.2\n").hexdigest()
            (pkg / ".build/.cmux-binary-module-inputs").write_text(digest + "\n", encoding="utf-8")
            (pkg / ".build/.cmux-ci-unverified").write_text("1\n", encoding="utf-8")
            (pkg / ".build/keep-marker").write_text("alive\n", encoding="utf-8")
            env["CMUX_SWIFT_TEST_SUITES"] = "ASuite"
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls = [l for l in log.read_text(encoding="utf-8").splitlines() if l.startswith("swift build --target")]
            self.assertEqual(completed.returncode, 1, completed.stdout)
            self.assertEqual(len(calls), 1, f"must fail fast without clean rebuild: {calls}\n{completed.stdout}")
            self.assertIn("Missing Package.swift dependency", completed.stdout)
            self.assertTrue((pkg / ".build/keep-marker").exists())

    def test_stale_module_failure_recovers_on_verified_warm_build(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        stale_once = (
            "if [ \"$1\" = build ] && [ ! -f \"$FAKE_LOG.retried\" ]; then\n"
            "  : > \"$FAKE_LOG.retried\"\n"
            "  echo \"error: file 'foo.h' has been modified since the module file 'Foo.pcm' was built\"\n"
            "  exit 1\n"
            "fi\n"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            pkg, env, log = self._setup_multi_target(pathlib.Path(temp_dir), swift_extra=stale_once)
            env["CMUX_SWIFT_TEST_SUITES"] = "ASuite"
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls = [l for l in log.read_text(encoding="utf-8").splitlines() if l.startswith("swift build --target")]
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(len(calls), 2, calls)
            self.assertIn("Stale precompiled module", completed.stdout)


    def test_export_settings_uses_targeted_build_on_swiftbuild(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            pkg, env, log = self._setup_multi_target(temp)
            # Replace TargetATests with export suites so targeted build picks only TargetATests.
            (pkg / "Tests/TargetATests/A.swift").write_text(
                "import Testing\n"
                "@Suite struct ManagedPreferencesManifestTests { @Test func ok() {} }\n"
                "@Suite struct SettingsSchemaExportTests { @Test func ok() {} }\n",
                encoding="utf-8",
            )
            (temp / "Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper").write_text(
                "#!/bin/bash\n"
                "echo \"swiftpm-testing-helper $*\" >> \"$FAKE_LOG\"\n"
                "for a in \"$@\"; do\n"
                "  if [ \"$a\" = --list-tests ]; then\n"
                "    echo \"TargetATests.ManagedPreferencesManifestTests/ok()\"\n"
                "    echo \"TargetATests.SettingsSchemaExportTests/ok()\"\n"
                "    exit 0\n"
                "  fi\n"
                "done\n"
                "echo \"✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\"\n"
            )
            (temp / "Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper").chmod(0o755)
            # Provide stub compile-string-catalogs and settings-exports.txt.
            compile_stub = temp / "compile-catalogs.sh"
            compile_stub.write_text("#!/bin/bash\nexit 0\n")
            compile_stub.chmod(0o755)
            # Place a fake export file referenced by scripts/cmux-next/settings-exports.txt when overlaid.
            export_list = RUNNER.parents[1] / "cmux-next/settings-exports.txt"
            if not export_list.is_file():
                self.skipTest("runs in cmux overlay where scripts/cmux-next/settings-exports.txt exists")
            for line in export_list.read_text(encoding="utf-8").splitlines():
                rel = line.split("#", 1)[0].strip()
                if rel:
                    out_file = temp / rel
                    out_file.parent.mkdir(parents=True, exist_ok=True)
                    out_file.write_text("exported\n", encoding="utf-8")
            env["CMUX_CI_REQUIRED_MACOS_SDK_MAJOR"] = "export-settings"
            env["CMUX_COMPILE_STRING_CATALOGS"] = str(compile_stub)
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=DEADLINE_SECONDS,
            )
            calls = log.read_text(encoding="utf-8") if log.exists() else ""
            self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
            self.assertIn("swift build --target TargetATests ", calls)
            self.assertNotIn("--build-tests", calls)
            self.assertNotIn("TargetBTests", calls)
            self.assertIn("BEGIN_ARTIFACT:", completed.stdout)

    def test_targeted_multi_target_preserves_frameworks_deleted_by_subsequent_target_build(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            bin_products = temp / "Multi/.build/out/Products/Debug"
            swift_fw_sim = (
                'if [ "$1" = build ]; then\n'
                '  case " $* " in\n'
                '    *" --target TargetATests "*)\n'
                f'      mkdir -p "{bin_products}/Sparkle.framework/Versions/B"\n'
                f'      echo sparkle > "{bin_products}/Sparkle.framework/Versions/B/Sparkle"\n'
                f'      ln -sfn B "{bin_products}/Sparkle.framework/Versions/Current"\n'
                f'      ln -sfn Versions/Current/Sparkle "{bin_products}/Sparkle.framework/Sparkle"\n'
                '      ;;\n'
                '    *" --target TargetBTests "*)\n'
                f'      rm -rf "{bin_products}/Sparkle.framework"\n'
                '      ;;\n'
                '  esac\n'
                'fi\n'
            )
            pkg, env, _ = self._setup_multi_target(temp, swift_extra=swift_fw_sim)
            xc_helper = temp / "Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-xctest-helper"
            orig_xc = xc_helper.read_text(encoding="utf-8")
            xc_helper.write_text(
                '#!/bin/bash\n'
                'bundle="$1"\n'
                'if [ "$(basename "$bundle")" = TargetATests.xctest ]; then\n'
                '  fw="$(dirname "$bundle")/Sparkle.framework/Versions/B/Sparkle"\n'
                '  if [ ! -f "$fw" ]; then\n'
                '    echo "error: Library not loaded: @rpath/Sparkle.framework/Versions/B/Sparkle" >&2\n'
                '    exit 1\n'
                '  fi\n'
                'fi\n'
                + orig_xc.split("\n", 1)[1],
                encoding="utf-8",
            )
            xc_helper.chmod(0o755)
            env["CMUX_SWIFT_TEST_SUITES"] = "ASuite,BSuite"
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertTrue((bin_products / "Sparkle.framework/Versions/B/Sparkle").is_file())
            self.assertTrue((bin_products / "Sparkle.framework/Sparkle").is_symlink())
            self.assertIn("Swift test suites: 2 passed, 0 failed", completed.stdout)

    def test_direct_zero_still_uses_targeted_build_and_test_product(self) -> None:
        if os.uname().sysname == "Linux":
            self.skipTest("macOS SwiftBuild targeted mode only runs on Darwin")
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            swift_run_test = (
                'if [ "$1" = test ] && [ "${2:-}" != list ]; then\n'
                '  echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."\n'
                '  exit 0\n'
                'fi\n'
            )
            pkg, env, log = self._setup_multi_target(temp, swift_extra=swift_run_test)
            env["CMUX_SWIFT_TEST_SUITES"] = "ASuite"
            env["CMUX_SWIFT_TEST_DIRECT"] = "0"
            completed = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls = log.read_text(encoding="utf-8") if log.exists() else ""
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("swift build --target TargetATests ", calls)
            self.assertNotIn("TargetBTests", calls)
            self.assertNotIn("swift test list", calls)
            self.assertIn("--test-product TargetATests", calls)
            self.assertIn("Swift test suites: 1 passed, 0 failed", completed.stdout)

            # Even when targeted builds are opted out, CMUX_SWIFT_TEST_DIRECT=0 passes --test-product.
            log.write_text("", encoding="utf-8")
            completed2 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir,
                env={**env, "CMUX_SWIFT_SUITE_TARGETED_BUILD": "0"}, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls2 = log.read_text(encoding="utf-8")
            self.assertEqual(completed2.returncode, 0, completed2.stdout)
            self.assertIn("swift test list ", calls2)
            self.assertIn("--test-product TargetATests", calls2)

            # With Package.resolved present, --skip-update and --disable-xctest (for pure
            # Swift Testing suites discovered from targeted bundles) are passed to swift test.
            (pkg / "Package.resolved").write_text('{"pins":[],"version":2}\n', encoding="utf-8")
            log.write_text("", encoding="utf-8")
            completed3 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            calls3 = log.read_text(encoding="utf-8")
            self.assertEqual(completed3.returncode, 0, completed3.stdout)
            test_lines = [ln for ln in calls3.splitlines() if ln.startswith("swift test ") and "--skip-build" in ln]
            self.assertEqual(len(test_lines), 1, calls3)
            self.assertIn("--skip-update", test_lines[0])
            self.assertIn("--disable-xctest", test_lines[0])
            self.assertNotIn("--disable-swift-testing", test_lines[0])

    def test_web_bundles_overlaps_with_resolve_and_propagates_failure(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            pkg = temp / "Packages/macOS/CmuxNext"
            pkg.mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.2\n", encoding="utf-8")
            marker = temp / "resolve-started"
            wb_done = temp / "wb-saw-resolve"
            wb_script = temp / "ensure-web-bundles.sh"
            wb_script.write_text(
                "#!/bin/bash\n"
                "echo web-bundles-ran\n"
                "if [ \"${WB_FAIL:-0}\" = 1 ]; then echo web-bundles-boom >&2; exit 42; fi\n"
                f"for _ in $(seq 1 50); do [ -f '{marker}' ] && {{ touch '{wb_done}'; break; }}; sleep 0.05; done\n"
                "exit 0\n",
                encoding="utf-8",
            )
            wb_script.chmod(0o755)
            stub_dir = temp / "bin"
            stub_dir.mkdir()
            swift = stub_dir / "swift"
            swift.write_text(
                "#!/bin/bash\n"
                f"if [ \"$1\" = package ] && [ \"$2\" = resolve ]; then touch '{marker}'; sleep 0.2; exit 0; fi\n"
                "if [ \"$1\" = --version ]; then echo 'Swift 6.2'; exit 0; fi\n"
                "if [ \"$1\" = test ] && [ \"$2\" = list ]; then echo 'Pkg.Suite/testOne'; exit 0; fi\n"
                "if [ \"$1\" = test ]; then echo 'Test run with 1 test in 1 suite passed after 0.01 seconds.'; exit 0; fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            swift.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{stub_dir}:{os.environ.get('PATH', '')}",
                "CMUX_SWIFT_TEST_DIRECT": "0",
                "CMUX_SWIFT_SUITE_TARGETED_BUILD": "0",
                "CMUX_NEXT_SKIP_TUI_TREE": "1",
                "CMUX_ENSURE_WEB_BUNDLES": str(wb_script),
                "CMUX_SWIFTPM_PREFETCH_OFF": "1",
            }
            # 1) Overlap proof: ensure-web-bundles.sh observes swift package resolve running concurrently.
            ok = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(ok.returncode, 0, ok.stdout)
            self.assertTrue(wb_done.exists(), f"web-bundles did not overlap with swift package resolve:\n{ok.stdout}")
            self.assertIn("web-bundles-ran", ok.stdout)
            self.assertIn("ci-phase web-bundles", ok.stdout)
            # 2) Failure propagation: non-zero ensure-web-bundles.sh exits with exact status before swift test runs.
            bad = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=temp_dir, env={**env, "WB_FAIL": "1"}, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(bad.returncode, 42, bad.stdout)
            self.assertIn("web-bundles-boom", bad.stdout)

    def test_targeted_discovery_overlaps_guard_and_uses_cached_bin_path(self) -> None:
        src = RUNNER.read_text(encoding="utf-8")
        start_discovery = src.index('python3 "$script_dir/swift_static_suites.py" targets --exact-suites')
        guard_call = src.index('swiftpm_binary_module_guard "$package_path" || {', start_discovery)
        wait_discovery = src.index('wait "$targeted_targets_job" || true', guard_call)
        self.assertLess(start_discovery, guard_call)
        self.assertLess(guard_call, wait_discovery)
        self.assertIn('swiftpm_cached_bin_path "$package_path"', src)


class _FakeSwiftSuitesPrismd:
    def __init__(self, sock_path: pathlib.Path) -> None:
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(16)
        self._sock.settimeout(0.05)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(1.0)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                buf += chunk
            head, rest = buf.split(b"\r\n\r\n", 1)
            lines = head.decode("latin1").split("\r\n")
            method, path, _ = lines[0].split(" ", 2)
            hdrs = {}
            for ln in lines[1:]:
                if ":" in ln:
                    k, v = ln.split(":", 1)
                    hdrs[k.strip().lower()] = v.strip()
            clen = int(hdrs.get("content-length", "0"))
            while len(rest) < clen:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                rest += chunk
            body = rest[:clen]
            with self._lock:
                self.requests.append((method, path))
                if method == "POST" and path == "/v1/ac/has":
                    keys = json.loads(body.decode("utf-8")).get("keys", [])
                    present = [k for k in keys if f"/v1/ac/{k}" in self.store]
                    out = json.dumps({"present": present}).encode("utf-8")
                    resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(out)}\r\nConnection: close\r\n\r\n".encode() + out
                elif method == "GET":
                    val = self.store.get(path)
                    if val is not None:
                        resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\nConnection: close\r\n\r\n".encode() + val
                    else:
                        resp = b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                elif method == "PUT":
                    self.store[path] = body
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                else:
                    resp = b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.sendall(resp)
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)


class PrismSuiteCacheTests(unittest.TestCase):
    """run-swift-testing-suites.sh reuses verified passes via prismd L1 AC before building."""

    def test_prebuild_hit_skips_swift_and_guards_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="rs-prism-") as temp_dir:
            root = pathlib.Path(temp_dir)
            repo = root / "repo"
            pkg = repo / "Packages" / "macOS" / "CmuxPhonePush"
            (pkg / "Tests" / "CmuxPhonePushTests").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / ".gitignore").write_text("tmp-*/\n.build/\n", encoding="utf-8")
            (pkg / "Package.swift").write_text(
                '// swift-tools-version: 6.0\n'
                'import PackageDescription\n'
                'let package = Package(name: "CmuxPhonePush", targets: [.testTarget(name: "CmuxPhonePushTests")])\n',
                encoding="utf-8",
            )
            (pkg / "Tests" / "CmuxPhonePushTests" / "PushTests.swift").write_text(
                "import Testing\n@Suite struct PushSuite { @Test func ok() {} }\n",
                encoding="utf-8",
            )
            (repo / "scripts" / "ci" / "overlay-helper.sh").write_text("echo v1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                [
                    "git", "-C", str(repo),
                    "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "init",
                ],
                check=True,
            )

            bin_dir = root / "bin"
            bin_dir.mkdir()
            swift_calls = root / "swift.calls"
            (bin_dir / "swift").write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "if args[:1] == ['--version']:\n"
                "    print('Swift version 6.2 (prism fake)')\n"
                "    raise SystemExit(0)\n"
                "with open(os.environ['SWIFT_CALLS'], 'a') as fh:\n"
                "    fh.write(' '.join(args) + '\\n')\n"
                "if args[:2] == ['package', 'resolve']:\n"
                "    raise SystemExit(0)\n"
                "if 'test' in args and 'list' in args:\n"
                "    print('CmuxPhonePushTests.PushSuite/ok()')\n"
                "    raise SystemExit(0)\n"
                "print('✔ Test run with 1 test in 1 suite passed after 0.001 seconds.')\n",
                encoding="utf-8",
            )
            (bin_dir / "swift").chmod(0o755)
            for name, body in (
                ("xcodebuild", "#!/bin/sh\necho 'Xcode 27.2'\n"),
                ("xcrun", "#!/bin/sh\necho '24A100'\n"),
                ("sw_vers", "#!/bin/sh\necho '15.5'\n"),
            ):
                p = bin_dir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)

            sock_path = root / "p.sock"
            srv = _FakeSwiftSuitesPrismd(sock_path)
            self.addCleanup(srv.close)

            base_env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "CI_"))}
            base_env.update(
                PATH=f"{bin_dir}:{base_env.get('PATH', '/usr/bin:/bin')}",
                PRISM_DAEMON_SOCKET=str(sock_path),
                SWIFT_CALLS=str(swift_calls),
                CMUX_SWIFT_TEST_DIRECT="0",
                CMUX_SWIFT_SUITE_TARGETED_BUILD="0",
                CMUX_SWIFT_TEST_SUITES="PushSuite",
            )

            # 1. Cold run: builds & runs suite, records clean pass into prismd (scope=ci-swift-suite).
            r1 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=repo, env=base_env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(r1.returncode, 0, r1.stdout)
            self.assertTrue(swift_calls.exists() and swift_calls.read_text().strip())
            self.assertEqual(len(srv.store), 1)
            self.assertTrue(all(k.startswith("/v1/ac/ci-swift-suite/") for k in srv.store))

            # 2. Warm run: pre-build prismd L1 hit exits 0 with ZERO swift build/test calls!
            swift_calls.unlink()
            r2 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=repo, env=base_env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout)
            self.assertIn("PASS PushSuite (prismd)", r2.stdout)
            self.assertIn("1 cached via prismd", r2.stdout)
            self.assertFalse(swift_calls.exists(), "warm prismd hit must skip swift build/test completely")

            # 3. Admission (--repeat 2), GUI, retry, and Rule #0 opt-out all fail closed and run swift.
            for extra_args, env_ovr in (
                (["--repeat", "2"], {}),
                ([], {"CMUX_SUITE_NO_PRISM_CACHE": "1"}),
                ([], {"CMUX_SWIFT_RETRY_FAILED": "1"}),
                ([], {"CMUX_TEST_REQUIRE_GUI": "1"}),
                ([], {"PRISM_DAEMON_SOCKET": ""}),
            ):
                if swift_calls.exists():
                    swift_calls.unlink()
                rx = subprocess.run(
                    [str(RUNNER), str(pkg), *extra_args], cwd=repo, env={**base_env, **env_ovr}, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
                )
                self.assertEqual(rx.returncode, 0, rx.stdout)
                self.assertNotIn("cached via prismd", rx.stdout)
                self.assertTrue(swift_calls.exists(), f"expected swift to run for {extra_args} {env_ovr}")

            # 4a. Unrelated scripts/ci/ overlay churn preserves the scoped prismd hit!
            (repo / "scripts" / "ci" / "overlay-helper.sh").write_text("echo v2\n", encoding="utf-8")
            if swift_calls.exists():
                swift_calls.unlink()
            r_unrelated = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=repo, env=base_env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(r_unrelated.returncode, 0, r_unrelated.stdout)
            self.assertIn("1 cached via prismd", r_unrelated.stdout)
            self.assertFalse(swift_calls.exists())

            # 4b. RFD 0284 ci-stable overlay of a scoped script misses clean key, records overlay key, then hits!
            (repo / "scripts" / "ci" / "swift-test-debug-info.sh").write_text("#!/bin/sh\n# overlay v2\n", encoding="utf-8")
            if swift_calls.exists():
                swift_calls.unlink()
            r_ovl1 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=repo, env=base_env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(r_ovl1.returncode, 0, r_ovl1.stdout)
            self.assertNotIn("cached via prismd", r_ovl1.stdout)
            self.assertEqual(len(srv.store), 2)

            swift_calls.unlink()
            r_ovl2 = subprocess.run(
                [str(RUNNER), str(pkg)], cwd=repo, env=base_env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS,
            )
            self.assertEqual(r_ovl2.returncode, 0, r_ovl2.stdout)
            self.assertIn("1 cached via prismd", r_ovl2.stdout)
            self.assertFalse(swift_calls.exists())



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
        and os.environ.get('TEST_SWIFT_SUITES_EVIDENCE_DIR_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
