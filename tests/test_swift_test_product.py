#!/usr/bin/env python3
"""A suite run starts its own target's test bundle, never all of the package's (scripts/ci/swift_test_product.py)."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swift_test_product  # noqa: E402

HEAVY = "swift-test-run-main-thread-heavy-suites-in-their-own-process.sh"


def package(root: Path, sources: dict[str, str], built=None) -> Path:
    for target, text in sources.items():
        (root / "Tests" / target).mkdir(parents=True)
        (root / "Tests" / target / "Some.swift").write_text(text)
    for target in sources if built is None else built:
        (root / swift_test_product.PRODUCTS / f"{target}.xctest").mkdir(parents=True)
    return root


class ProductOfAFilter(unittest.TestCase):
    SOURCES = {"CmuxNextAppTests": "struct RowTests {}\nstruct SharedTests {}",
               "CmuxNextTabsTests": "struct TabTests {}\nstruct MySharedTestsToo {}"}

    def of(self, wanted, sources=None, built=None):
        with tempfile.TemporaryDirectory() as root:
            return swift_test_product.product_of(package(Path(root), sources or self.SOURCES, built), wanted)

    def test_a_filter_that_names_its_target(self):
        for wanted in ("CmuxNextAppTests", "CmuxNextAppTests.RowTests", "CmuxNextAppTests.RowTests/aRow",
                       r"^CmuxNextAppTests\.RowTests/"):
            self.assertEqual(self.of(wanted), "CmuxNextAppTests", wanted)

    def test_a_bare_suite_name_only_one_targets_sources_hold(self):
        self.assertEqual(self.of("RowTests"), "CmuxNextAppTests")
        self.assertEqual(self.of("TabTests/aTab"), "CmuxNextTabsTests")

    def test_a_comment_line_in_another_target_is_no_second_match(self):
        tabs = self.SOURCES["CmuxNextTabsTests"]
        for comment in ("/// RowTests drive the store end to end.", "    // see `RowTests`"):
            sources = {**self.SOURCES, "CmuxNextTabsTests": f"{comment}\n{tabs}"}
            self.assertEqual(self.of("RowTests", sources), "CmuxNextAppTests", comment)
        self.assertIsNone(self.of("RowTests", {**self.SOURCES, "CmuxNextTabsTests": "let a = RowTests.run() // a"}))

    def test_a_name_two_targets_could_match_runs_every_bundle(self):
        self.assertIsNone(self.of("SharedTests"))  # the filter is unanchored: it matches MySharedTestsToo as well
        self.assertIsNone(self.of("CmuxNext"))
        self.assertIsNone(self.of("AppTests"))
        self.assertIsNone(self.of("CmuxNextAppTests", {**self.SOURCES, "MyCmuxNextAppTests": ""}))

    def test_an_unknown_name_a_regex_or_an_unbuilt_product_runs_every_bundle(self):
        self.assertIsNone(self.of("NoSuchTests"))
        self.assertIsNone(self.of("(RowTests|TabTests)"))
        self.assertIsNone(self.of("CmuxNextAppTests.RowTests", built=["CmuxNextTabsTests"]))


class EveryOneSuiteRunNamesItsProduct(unittest.TestCase):
    def run_heavy(self, root: Path, output: str):
        steps, tools = root / "scripts/ci/cmux-next-steps", root / "scripts/cmux-next"
        steps.mkdir(parents=True), tools.mkdir(parents=True)
        for name in ("job_deadline.sh", "swift_test_product.py"):
            (root / "scripts/ci" / name).write_bytes((ROOT / "scripts/ci" / name).read_bytes())
        (steps / HEAVY).write_bytes((ROOT / "scripts/ci/cmux-next-steps" / HEAVY).read_bytes())
        (tools / "main-thread-heavy-suites.py").write_text(
            "print('CmuxNextAppTests.RowTests 600 300')\nprint('CmuxNextTabsTests.TabTests 600 300')\n")
        sampler = tools / "swift-test-with-hang-sampler.sh"
        sampler.write_text('#!/bin/bash\necho "ran: $*"\n' + output + "\n")
        sampler.chmod(0o755)
        where = package(root / "Packages/macOS/CmuxNext", ProductOfAFilter.SOURCES, built=["CmuxNextAppTests"])
        env = {key: value for key, value in os.environ.items() if key != "JOB_END_EPOCH"}
        return subprocess.run(["bash", "-e", str(steps / HEAVY)], cwd=where, env={**env, "SWIFT_TARGETS": "all"},
                             capture_output=True, text=True, timeout=60)

    def test_the_main_thread_heavy_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            ran = self.run_heavy(Path(tmp), "echo '✔ Test run with 3 tests in 1 suite passed after 1 seconds.'")
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertEqual([line for line in ran.stdout.splitlines() if line.startswith("ran: ")], [
            r"ran: --skip-build --no-parallel --test-product CmuxNextAppTests --filter CmuxNextAppTests\.RowTests\b",
            r"ran: --skip-build --no-parallel --filter CmuxNextTabsTests\.TabTests\b"])

    def test_a_heavy_suite_that_ran_no_test_is_red(self):
        """`swift test` ends with 0 when its filter matches nothing (a wrong bundle, a renamed suite)."""
        for summary, code in (("✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.", 1),
                              ("✔ Test run with 3 tests in 1 suite passed after 0.001 seconds.", 0),
                              ("Executed 2 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds", 0)):
            with self.subTest(summary), tempfile.TemporaryDirectory() as tmp:
                ran = self.run_heavy(Path(tmp), f"echo '{summary}'")
                self.assertEqual(ran.returncode, code, ran.stdout + ran.stderr)
                self.assertEqual("::error title=main-thread-heavy suite ran no test::CmuxNextAppTests.RowTests" in ran.stdout,
                                 code == 1, ran.stdout)

    def test_a_red_heavy_suite_is_red_though_its_output_is_copied(self):
        with tempfile.TemporaryDirectory() as tmp:
            ran = self.run_heavy(Path(tmp), "echo '✘ Test run with 3 tests in 1 suite failed after 1 seconds.'; exit 1")
        self.assertEqual(ran.returncode, 1)
        self.assertIn("::error title=main-thread-heavy suite red::CmuxNextAppTests.RowTests", ran.stdout)
        self.assertNotIn("ran no test", ran.stdout)

    def test_the_package_suite_lane(self):
        text = (ROOT / "scripts/ci/package-test-lane.sh").read_text(encoding="utf-8")
        self.assertIn('--skip-build ${product[@]+"${product[@]}"} --filter "$(swift_filter "$filter")"', text)

    def test_targeted_swiftbuild_builds_only_needed_target_and_lists_bundles(self):
        import shutil
        with tempfile.TemporaryDirectory(prefix="lane-targeted-") as tmp_s:
            scratch = Path(tmp_s)
            repo = scratch / "cmux"
            (repo / "scripts").mkdir(parents=True)
            os.symlink(ROOT / "scripts/ci", repo / "scripts/ci")
            pkg = repo / "Packages/macOS/Multi"
            (pkg / "Tests/TargetATests").mkdir(parents=True)
            (pkg / "Tests/TargetBTests").mkdir(parents=True)
            (pkg / "Package.swift").write_text(
                '// swift-tools-version: 6.0\n'
                'import PackageDescription\n'
                'let package = Package(name: "Multi", targets: [\n'
                '    .testTarget(name: "TargetATests"),\n'
                '    .testTarget(name: "TargetBTests"),\n'
                '])\n',
                encoding="utf-8",
            )
            (pkg / "Tests/TargetATests/ATests.swift").write_text(
                "struct ASuite { @Test func ok() {} }\nfinal class AXCTests: XCTestCase { func testXC() {} }\n",
                encoding="utf-8",
            )
            (pkg / "Tests/TargetBTests/BTests.swift").write_text(
                "struct BSuite { @Test func broken() {} }\n", encoding="utf-8"
            )
            git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            for cmd in (("init", "-q"), ("add", "-A"), ("commit", "-q", "-m", "init")):
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=t",
                                "-c", "user.email=t@t", "-C", str(repo), *cmd], env=git_env, check=True)

            dev = scratch / "Xcode.app/Contents/Developer"
            tc_bin = dev / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
            tc_libexec = dev / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm"
            platform = dev / "Platforms/MacOSX.platform"
            sdk = platform / "Developer/SDKs/MacOSX.sdk"
            for d in (tc_bin, tc_libexec, sdk):
                d.mkdir(parents=True)

            bin_products = pkg / ".build/out/Products/Debug"
            log = scratch / "calls.log"
            bin_dir = scratch / "bin"
            bin_dir.mkdir()
            real_git = shutil.which("git") or "/usr/bin/git"
            (scratch / "gitconfig").write_text("", encoding="utf-8")
            (bin_dir / "git").write_text(f"#!/bin/bash\nunset DEVELOPER_DIR\nexport GIT_CONFIG_GLOBAL=\"{scratch / 'gitconfig'}\" GIT_CONFIG_NOSYSTEM=1\nexec \"{real_git}\" \"$@\"\n")
            (bin_dir / "git").chmod(0o755)
            (tc_bin / "swift-test").write_text("#!/bin/bash\nexit 0\n")
            (tc_bin / "xctest").write_text(
                "#!/bin/bash\n"
                'echo "xctest $*" >> "$FAKE_LOG"\n'
                "echo \"Test Suite 'Selected tests' started at 2026-12-26 00:00:00.000.\"\n"
                "echo \"Test Suite 'Selected tests' passed at 2026-12-26 00:00:00.001.\"\n"
                'echo "	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds"\n'
            )
            (tc_libexec / "swiftpm-xctest-helper").write_text(
                "#!/bin/bash\n"
                'bundle="$1"; out="$2"\n'
                'if [[ "$bundle" == *TargetATests.xctest ]]; then\n'
                '  cat > "$out" <<JSON\n{"name":"All Tests","tests":[{"name":"TargetATests.xctest","tests":[{"name":"TargetATests.AXCTests","tests":[{"name":"testXC"}]}]}]}\nJSON\n'
                'else\n'
                '  cat > "$out" <<JSON\n{"name":"All Tests","tests":[]}\nJSON\n'
                "fi\n"
            )
            (tc_libexec / "swiftpm-testing-helper").write_text(
                "#!/bin/bash\n"
                'echo "helper $*" >> "$FAKE_LOG"\n'
                'for a in "$@"; do\n'
                '  if [ "$a" = --list-tests ]; then\n'
                '    if [[ "$*" == *OnlyXCTests* ]]; then exit 69; fi\n'
                '    echo "TargetATests.ASuite/ok()"\n'
                '    exit 0\n'
                '  fi\n'
                'done\n'
                'echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."\n'
            )
            (bin_dir / "xcrun").write_text(
                "#!/bin/bash\n"
                'case "$*" in\n'
                f'  *"--find swift-test"*) echo "{tc_bin / "swift-test"}" ;;\n'
                f'  *"--find xctest"*) echo "{tc_bin / "xctest"}" ;;\n'
                f'  *"--show-sdk-platform-path"*) echo "{platform}" ;;\n'
                f'  *"--show-sdk-path"*) echo "{sdk}" ;;\n'
                '  *) exit 1 ;;\n'
                "esac\n"
            )
            (bin_dir / "swift").write_text(
                "#!/bin/bash\n"
                'case "$1 ${2:-}" in "package resolve"|"--version "*) exit 0 ;; esac\n'
                'for a in "$@"; do\n'
                f'  if [ "$a" = --show-bin-path ]; then echo "{bin_products}"; exit 0; fi\n'
                'done\n'
                'echo "swift $*" >> "$FAKE_LOG"\n'
                'if [ "$1" = build ]; then\n'
                '  target=""\n'
                '  prev=""\n'
                '  for a in "$@"; do\n'
                '    if [ "$prev" = --target ]; then target="$a"; fi\n'
                '    prev="$a"\n'
                '  done\n'
                '  if [ -n "$target" ]; then\n'
                f'    mkdir -p "{bin_products}/$target.xctest/Contents/MacOS"\n'
                f'    : > "{bin_products}/$target.xctest/Contents/MacOS/$target"\n'
                '  fi\n'
                '  echo "Build complete!"\n'
                'elif [ "$1" = test ]; then\n'
                '  if [ "${2:-}" = list ]; then echo "TargetATests.ASuite/ok()"; echo "TargetATests.AXCTests/testXC"; exit 0; fi\n'
                '  echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."\n'
                'fi\n'
            )
            for tool in (tc_bin / "swift-test", tc_bin / "xctest", tc_libexec / "swiftpm-xctest-helper",
                         tc_libexec / "swiftpm-testing-helper", bin_dir / "xcrun", bin_dir / "swift"):
                tool.chmod(0o755)

            (scratch / "tmp").mkdir()
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "FAKE_LOG": str(log),
                   "DEVELOPER_DIR": str(dev), "RUNNER_TEMP": str(scratch / "tmp"),
                   "CMUX_PACKAGE_LANE_TEST_OS": "Darwin"}
            for name in ("GITHUB_OUTPUT", "GITHUB_ACTIONS", "EVENT_NAME", "FULL_SUITE", "CMUX_SWIFT_TEST_DEBUG_INFO",
                         "CMUX_SWIFT_SANITIZE", "CMUX_SWIFT_SUITE_CONFIGURATION", "CMUX_CI_CPU_BUDGET",
                         "CMUX_SWIFT_SUITE_TARGETED_BUILD"):
                env.pop(name, None)

            r = subprocess.run(["bash", "scripts/ci/package-test-lane.sh", "suite", "Packages/macOS/Multi", "ASuite,AXCTests"],
                               cwd=repo, env=env, capture_output=True, text=True, timeout=120)
            calls = log.read_text() if log.exists() else ""
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("swift build --target TargetATests ", calls)
            self.assertNotIn("--build-tests", calls)
            self.assertNotIn("TargetBTests", calls)
            self.assertIn("xctest -XCTest TargetATests.AXCTests/testXC", calls)
            self.assertIn("--filter ASuite", calls)

            log.write_text("")
            r2 = subprocess.run(["bash", "scripts/ci/package-test-lane.sh", "suite", "Packages/macOS/Multi", "ASuite"],
                                cwd=repo, env={**env, "CMUX_SWIFT_SUITE_TARGETED_BUILD": "0"},
                                capture_output=True, text=True, timeout=120)
            calls2 = log.read_text() if log.exists() else ""
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("swift build --build-tests ", calls2)

            only_xc = bin_products / "OnlyXCTests.xctest"
            (only_xc / "Contents/MacOS").mkdir(parents=True)
            (only_xc / "Contents/MacOS/OnlyXCTests").write_text("")
            r3 = subprocess.run(
                [sys.executable, str(repo / "scripts/ci/run_swift_test_bundle.py"), "--list",
                 "--bundle", str(only_xc), "--xctest-helper", str(tc_libexec / "swiftpm-xctest-helper"),
                 "--helper", str(tc_libexec / "swiftpm-testing-helper"),
                 "--platform", str(platform), "--sdk", str(sdk),
                 "--out", str(scratch / "only_xc_all.txt"), "--xctest-out", str(scratch / "only_xc_xc.txt")],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r3.returncode, 0, r3.stderr)



    def test_parallel_list_bundles_preserves_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "tools"
            platform = tools / "MacOSX.platform"
            sdk = platform / "Developer/SDKs/MacOSX.sdk"
            (platform / "Developer/Library/Frameworks").mkdir(parents=True)
            sdk.mkdir(parents=True)
            xc_helper = tools / "swiftpm-xctest-helper"
            st_helper = tools / "swiftpm-testing-helper"
            xc_helper.write_text(
                "#!/bin/bash\n"
                "bundle=\"$1\"; out=\"$2\"; name=$(basename \"$bundle\" .xctest)\n"
                "cat > \"$out\" <<JSON\n"
                "{\"name\": \"All\", \"tests\": [{\"name\": \"$name.XCSuite\", \"tests\": [{\"name\": \"testOne\"}]}]}\n"
                "JSON\n"
            )
            st_helper.write_text(
                "#!/bin/bash\n"
                "bin=\"$2\"; name=$(basename \"$bin\")\n"
                "echo \"$name.STSuite/ok()\"\n"
            )
            xc_helper.chmod(0o755)
            st_helper.chmod(0o755)
            bundles = []
            for name in ("FirstTests", "SecondTests", "ThirdTests"):
                b = root / f"{name}.xctest"
                (b / "Contents/MacOS").mkdir(parents=True)
                (b / "Contents/MacOS" / name).write_text("")
                bundles.append(b)
            out_all = root / "all.txt"
            out_xc = root / "xc.txt"
            cmd = [
                sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"), "--list",
                "--xctest-helper", str(xc_helper), "--helper", str(st_helper),
                "--platform", str(platform), "--sdk", str(sdk),
                "--out", str(out_all), "--xctest-out", str(out_xc),
            ]
            for b in bundles:
                cmd.extend(["--bundle", str(b)])
            r = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(
                out_xc.read_text(encoding="utf-8").splitlines(),
                ["FirstTests.XCSuite/testOne", "SecondTests.XCSuite/testOne", "ThirdTests.XCSuite/testOne"],
            )
            self.assertEqual(
                out_all.read_text(encoding="utf-8").splitlines(),
                [
                    "FirstTests.XCSuite/testOne", "SecondTests.XCSuite/testOne", "ThirdTests.XCSuite/testOne",
                    "FirstTests.STSuite/ok()", "SecondTests.STSuite/ok()", "ThirdTests.STSuite/ok()",
                ],
            )

    def test_xcframework_macos_slice_added_to_dyld_framework_path(self):
        import plistlib

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "tools"
            platform = tools / "MacOSX.platform"
            sdk = platform / "Developer/SDKs/MacOSX.sdk"
            (platform / "Developer/Library/Frameworks").mkdir(parents=True)
            sdk.mkdir(parents=True)
            scratch = root / "Pkg/.build"
            bin_dir = scratch / "out/Products/Debug"
            bundle = bin_dir / "AppTests.xctest"
            (bundle / "Contents/MacOS").mkdir(parents=True)
            (bundle / "Contents/MacOS/AppTests").write_text("")
            xcf = scratch / "artifacts/sparkle/Sparkle/Sparkle.xcframework"
            mac_slice = xcf / "macos-arm64_x86_64"
            ios_slice = xcf / "ios-arm64"
            cat_slice = xcf / "ios-arm64_x86_64-maccatalyst"
            (mac_slice / "Sparkle.framework").mkdir(parents=True)
            (ios_slice / "Sparkle.framework").mkdir(parents=True)
            (cat_slice / "Sparkle.framework").mkdir(parents=True)
            (xcf / "Info.plist").write_bytes(plistlib.dumps({
                "AvailableLibraries": [
                    {"LibraryIdentifier": "macos-arm64_x86_64", "LibraryPath": "Sparkle.framework",
                     "SupportedPlatform": "macos"},
                    {"LibraryIdentifier": "ios-arm64", "LibraryPath": "Sparkle.framework",
                     "SupportedPlatform": "ios"},
                    {"LibraryIdentifier": "ios-arm64_x86_64-maccatalyst", "LibraryPath": "Sparkle.framework",
                     "SupportedPlatform": "ios", "SupportedPlatformVariant": "maccatalyst"},
                ]
            }))
            dyld_out = root / "dyld.txt"
            xc_helper = tools / "swiftpm-xctest-helper"
            st_helper = tools / "swiftpm-testing-helper"
            xc_helper.write_text(
                f"#!{sys.executable}\n"
                "import os, pathlib, sys\n"
                f"pathlib.Path({str(dyld_out)!r}).write_text(os.environ.get('DYLD_FRAMEWORK_PATH', ''), encoding='utf-8')\n"
                'pathlib.Path(sys.argv[2]).write_text(\'{"name":"All","tests":[]}\', encoding="utf-8")\n'
            )
            st_helper.write_text("#!/bin/bash\necho 'AppTests.S/t()'\n")
            xc_helper.chmod(0o755)
            st_helper.chmod(0o755)
            r = subprocess.run(
                [
                    sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"), "--list",
                    "--bundle", str(bundle),
                    "--xctest-helper", str(xc_helper), "--helper", str(st_helper),
                    "--platform", str(platform), "--sdk", str(sdk),
                    "--out", str(root / "all.txt"), "--xctest-out", str(root / "xc.txt"),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            parts = dyld_out.read_text(encoding="utf-8").strip().split(":")
            self.assertIn(str(bin_dir), parts)
            self.assertIn(str(mac_slice), parts)
            self.assertLess(parts.index(str(bin_dir)), parts.index(str(mac_slice)))
            self.assertNotIn(str(ios_slice), parts)
            self.assertNotIn(str(cat_slice), parts)

    def test_package_test_lane_multi_target_preserves_removed_frameworks(self):
        import shutil
        with tempfile.TemporaryDirectory(prefix="lane-fw-preserve-") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            os.symlink(ROOT / "scripts/ci", repo / "scripts/ci")
            pkg = repo / "Packages/macOS/Multi"
            for rel in ("Tests/TargetATests", "Tests/TargetBTests", "Tests/TargetCTests"):
                (pkg / rel).mkdir(parents=True)
            (pkg / "Package.swift").write_text(
                '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "Multi", targets: [\n'
                '  .testTarget(name: "TargetATests"),\n  .testTarget(name: "TargetBTests"),\n  .testTarget(name: "TargetCTests"),\n])\n'
            )
            (pkg / "Tests/TargetATests/A.swift").write_text("import Testing\n@Suite struct ASuite { @Test func ok() {} }\n")
            (pkg / "Tests/TargetBTests/B.swift").write_text("import Testing\n@Suite struct BSuite { @Test func ok() {} }\n")
            (pkg / "Tests/TargetCTests/C.swift").write_text("import Testing\n@Suite struct CSuite { @Test func ok() {} }\n")
            git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            for cmd in (("init", "-q"), ("add", "-A"), ("commit", "-q", "-m", "init")):
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=t",
                                "-c", "user.email=t@t", "-C", str(repo), *cmd], env=git_env, check=True)
            dev = root / "Xcode.app/Contents/Developer"
            tc_bin = dev / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
            tc_libexec = dev / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm"
            platform = dev / "Platforms/MacOSX.platform"
            sdk = platform / "Developer/SDKs/MacOSX.sdk"
            bin_dir = root / "bin"
            for d in (tc_bin, tc_libexec, platform / "Developer/Library/Frameworks", sdk, bin_dir):
                d.mkdir(parents=True, exist_ok=True)
            bin_products = pkg / ".build/out/Products/Debug"
            real_git = shutil.which("git") or "/usr/bin/git"
            (root / "gitconfig").write_text("", encoding="utf-8")
            (bin_dir / "git").write_text(f'#!/bin/bash\nunset DEVELOPER_DIR\nexport GIT_CONFIG_GLOBAL="{root / "gitconfig"}" GIT_CONFIG_NOSYSTEM=1\nexec "{real_git}" "$@"\n')
            (bin_dir / "git").chmod(0o755)
            (tc_bin / "swift-test").write_text("#!/bin/bash\nexit 0\n")
            (tc_bin / "xctest").write_text("#!/bin/bash\nexit 0\n")
            (tc_libexec / "swiftpm-xctest-helper").write_text(
                '#!/bin/bash\n'
                'bundle="$1"\n'
                'if [ "$(basename "$bundle")" = TargetATests.xctest ]; then\n'
                '  [ -f "$(dirname "$bundle")/Sparkle.framework/Versions/B/Sparkle" ] || { echo "missing Sparkle.framework" >&2; exit 1; }\n'
                'fi\n'
                'printf \'{"name":"All","tests":[]}\\n\' > "$2"\n'
            )
            (tc_libexec / "swiftpm-testing-helper").write_text(
                '#!/bin/bash\n'
                'for a in "$@"; do\n'
                '  if [ "$a" = --list-tests ]; then\n'
                '    name=$(basename "$2")\n'
                '    if [ "$name" = TargetATests ]; then echo "TargetATests.ASuite/ok()"; exit 0; fi\n'
                '    if [ "$name" = TargetBTests ]; then echo "TargetBTests.BSuite/ok()"; exit 0; fi\n'
                '    exit 69\n'
                '  fi\n'
                'done\n'
                'echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."\n'
            )
            (bin_dir / "xcrun").write_text(
                '#!/bin/bash\n'
                'case "$*" in\n'
                f'  *"--find swift-test"*) echo "{tc_bin / "swift-test"}" ;;\n'
                f'  *"--find xctest"*) echo "{tc_bin / "xctest"}" ;;\n'
                f'  *"--show-sdk-platform-path"*) echo "{platform}" ;;\n'
                f'  *"--show-sdk-path"*) echo "{sdk}" ;;\n'
                '  *) exit 1 ;;\n'
                'esac\n'
            )
            (bin_dir / "swift").write_text(
                '#!/bin/bash\n'
                'case "$1 ${2:-}" in "package resolve"|"--version "*) echo "Swift version 6.4.2"; exit 0 ;; esac\n'
                'for a in "$@"; do\n'
                f'  if [ "$a" = --show-bin-path ]; then echo "{bin_products}"; exit 0; fi\n'
                'done\n'
                'target=""; prev=""\n'
                'for a in "$@"; do\n'
                '  if [ "$prev" = --target ]; then target="$a"; fi\n'
                '  prev="$a"\n'
                'done\n'
                'if [ -n "$target" ]; then\n'
                f'  mkdir -p "{bin_products}/$target.xctest/Contents/MacOS"\n'
                f'  : > "{bin_products}/$target.xctest/Contents/MacOS/$target"\n'
                '  if [ "$target" = TargetATests ]; then\n'
                f'    mkdir -p "{bin_products}/Sparkle.framework/Versions/B"\n'
                f'    echo sparkle > "{bin_products}/Sparkle.framework/Versions/B/Sparkle"\n'
                '  elif [ "$target" = TargetBTests ]; then\n'
                f'    rm -rf "{bin_products}/Sparkle.framework"\n'
                '  fi\n'
                'fi\n'
                'echo "Build complete!"\n'
            )
            for t in (tc_bin / "swift-test", tc_bin / "xctest", tc_libexec / "swiftpm-xctest-helper",
                      tc_libexec / "swiftpm-testing-helper", bin_dir / "xcrun", bin_dir / "swift"):
                t.chmod(0o755)
            (root / "runner-tmp").mkdir()
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                   "DEVELOPER_DIR": str(dev), "RUNNER_TEMP": str(root / "runner-tmp"),
                   "CMUX_PACKAGE_LANE_TEST_OS": "Darwin"}
            for name in ("GITHUB_OUTPUT", "GITHUB_ACTIONS", "EVENT_NAME", "FULL_SUITE", "CMUX_SWIFT_TEST_DEBUG_INFO",
                         "CMUX_SWIFT_SANITIZE", "CMUX_SWIFT_SUITE_CONFIGURATION", "CMUX_CI_CPU_BUDGET",
                         "CMUX_SWIFT_SUITE_TARGETED_BUILD"):
                env.pop(name, None)
            r = subprocess.run(
                ["bash", "scripts/ci/package-test-lane.sh", "suite", "Packages/macOS/Multi", "ASuite,BSuite"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertTrue((bin_products / "Sparkle.framework/Versions/B/Sparkle").is_file())
    def test_list_bundles_runs_xctest_and_swift_testing_helpers_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            bundle = root / "SingleTargetTests.xctest"
            binary = bundle / "Contents" / "MacOS" / "SingleTargetTests"
            binary.parent.mkdir(parents=True)
            binary.write_text("#!/bin/sh\n", encoding="utf-8")
            binary.chmod(0o755)
            xc_mark = root / "xc-started"
            st_mark = root / "st-started"
            overlap_mark = root / "overlapped"
            xc_helper = root / "xctest-helper"
            xc_helper.write_text(
                "#!/bin/bash\n"
                f"touch '{xc_mark}'\n"
                f"for _ in $(seq 1 40); do [ -f '{st_mark}' ] && {{ touch '{overlap_mark}'; break; }}; sleep 0.05; done\n"
                "printf '{\"name\":\"SingleTargetTests.XCSuite\",\"tests\":[{\"name\":\"testXC\"}]}\n' > \"$2\"\n",
                encoding="utf-8",
            )
            xc_helper.chmod(0o755)
            st_helper = root / "testing-helper"
            st_helper.write_text(
                "#!/bin/bash\n"
                f"touch '{st_mark}'\n"
                f"for _ in $(seq 1 40); do [ -f '{xc_mark}' ] && {{ touch '{overlap_mark}'; break; }}; sleep 0.05; done\n"
                "echo SingleTargetTests.STSuite/testST\n",
                encoding="utf-8",
            )
            st_helper.chmod(0o755)
            out_file = root / "all.txt"
            xc_file = root / "xc.txt"
            res = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"), "--list",
                 "--bundle", str(bundle), "--xctest-helper", str(xc_helper), "--helper", str(st_helper),
                 "--platform", str(root / "MacOSX.platform"), "--out", str(out_file), "--xctest-out", str(xc_file)],
                env={**os.environ, "CMUX_CI_CPU_BUDGET": "4"},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue(overlap_mark.exists(), "xctest-helper and swiftpm-testing-helper did not run concurrently")
            self.assertEqual(xc_file.read_text(encoding="utf-8").splitlines(), ["SingleTargetTests.XCSuite/testXC"])
            self.assertEqual(out_file.read_text(encoding="utf-8").splitlines(),
                             ["SingleTargetTests.XCSuite/testXC", "SingleTargetTests.STSuite/testST"])

    def test_linux_binary_list_and_run_bypass_swiftpm_and_handle_xctest_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            calls = root / "bin_calls.log"
            bin_path = root / "DemoPackageTests.xctest"
            bin_path.write_text(
                "#!/bin/bash\n"
                f"echo \"$*\" >> '{calls}'\n"
                "if [ \"$1\" = --dump-tests-json ]; then\n"
                "  printf '{\"name\":\"All tests\",\"tests\":[{\"name\":\"debug.xctest\",\"tests\":[{\"name\":\"DemoTests.XCSuite\",\"tests\":[{\"name\":\"testOne\"},{\"name\":\"testTwo\"}]}]}]}\\n'\n"
                "  exit 0\n"
                "fi\n"
                "if [ \"$1\" = --testing-library ] && [ \"$3\" = --list-tests ]; then\n"
                "  if [ \"${XCTEST_ONLY:-0}\" = 1 ]; then exit 69; fi\n"
                "  printf 'DemoTests.STSuite/ok()\\n'\n"
                "  exit 0\n"
                "fi\n"
                "if [ \"$1\" = --testing-library ] && [ \"$3\" = --filter ]; then\n"
                "  printf '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\\n'\n"
                "  exit 0\n"
                "fi\n"
                "printf \"Test Suite 'Selected tests' passed at 2026-12-29 00:00:00.000\\n\"\n"
                "printf '\\t Executed 2 tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n'\n",
                encoding="utf-8",
            )
            bin_path.chmod(0o755)
            out_all = root / "all.txt"
            out_xc = root / "xc.txt"
            res = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"), "--list",
                 "--linux-binary", str(bin_path), "--out", str(out_all), "--xctest-out", str(out_xc)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(out_xc.read_text(encoding="utf-8").splitlines(),
                             ["DemoTests.XCSuite/testOne", "DemoTests.XCSuite/testTwo"])
            self.assertEqual(out_all.read_text(encoding="utf-8").splitlines(),
                             ["DemoTests.XCSuite/testOne", "DemoTests.XCSuite/testTwo", "DemoTests.STSuite/ok()"])

            calls.write_text("", encoding="utf-8")
            run_res = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"),
                 "--linux-binary", str(bin_path), "--cwd", str(root),
                 "--tests", str(out_all), "--xctest-tests", str(out_xc),
                 "--filter", "^DemoTests($|[./(])"],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(run_res.returncode, 0, run_res.stdout + run_res.stderr)
            recorded = calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(recorded[0], "DemoTests.XCSuite/testOne,DemoTests.XCSuite/testTwo")
            self.assertEqual(recorded[1], "--testing-library swift-testing --filter ^DemoTests($|[./(])")

            res_xc_only = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/run_swift_test_bundle.py"), "--list",
                 "--linux-binary", str(bin_path), "--out", str(out_all), "--xctest-out", str(out_xc)],
                env={**os.environ, "XCTEST_ONLY": "1"},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res_xc_only.returncode, 0, res_xc_only.stdout + res_xc_only.stderr)
            self.assertEqual(out_all.read_text(encoding="utf-8").splitlines(),
                             ["DemoTests.XCSuite/testOne", "DemoTests.XCSuite/testTwo"])

    def test_linux_suite_uses_direct_xctest_and_caps_swt_width_to_cpu_budget(self):
        import shutil
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            scripts_ci = repo / "scripts/ci"
            scripts_ci.mkdir(parents=True)
            for entry in (ROOT / "scripts/ci").iterdir():
                if entry.name == "swift-linux-packages.txt":
                    continue
                os.symlink(entry, scripts_ci / entry.name)
            pkg = repo / "Packages/Shared/Demo"
            pkg.mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            (repo / "scripts/ci/swift-linux-packages.txt").write_text(
                "Packages/Shared/Demo DemoTests -\n", encoding="utf-8"
            )
            swift_calls = root / "swift_calls.log"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake_swift = bin_dir / "swift"
            fake_swift.write_text(
                "#!/bin/bash\n"
                f"echo \"$*\" >> '{swift_calls}'\n"
                "if [ \"$1\" = --version ]; then echo 'Swift version 6.3.3'; exit 0; fi\n"
                "if [ \"$1\" = package ] && [ \"$2\" = resolve ]; then exit 0; fi\n"
                "if [ \"$1\" = build ] && [ \"$2\" = --build-tests ]; then\n"
                f"  mkdir -p '{pkg}/.build/x86_64-unknown-linux-gnu/debug'\n"
                f"  cat > '{pkg}/.build/x86_64-unknown-linux-gnu/debug/DemoPackageTests.xctest' <<'BIN'\n"
                "#!/bin/bash\n"
                "if [ \"$1\" = --dump-tests-json ]; then echo '{\"name\":\"All\",\"tests\":[]}'; exit 0; fi\n"
                "if [ \"$1\" = --testing-library ] && [ \"$3\" = --list-tests ]; then echo 'DemoTests.S/ok()'; exit 0; fi\n"
                "echo '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.'\n"
                "BIN\n"
                f"  chmod +x '{pkg}/.build/x86_64-unknown-linux-gnu/debug/DemoPackageTests.xctest'\n"
                "  echo 'Build complete! (0.10s)'\n"
                "  exit 0\n"
                "fi\n"
                "echo 'unexpected swift invocation' >&2\n"
                "exit 99\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            env = {k: v for k, v in os.environ.items() if k != "SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"}
            env.update({
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "CMUX_PACKAGE_LANE_TEST_OS": "Linux",
                "CMUX_CI_CPU_BUDGET": "2",
                "RUNNER_TEMP": str(root / "tmp"),
            })
            (root / "tmp").mkdir()
            res = subprocess.run(
                ["bash", "scripts/ci/package-test-lane.sh", "suite", "Packages/Shared/Demo", "DemoTests"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=2", res.stdout)
            calls_text = swift_calls.read_text(encoding="utf-8")
            self.assertNotIn("test list", calls_text)
            self.assertNotIn("test --skip-build", calls_text)
            self.assertNotIn("--filter", calls_text)

    def test_warm_multi_target_collapses_to_build_tests_with_skip_update_and_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            pkg = repo / "Packages/macOS/MultiWarm"
            for rel in ("scripts/ci", "scripts/ci/package-test-lane"):
                (repo / rel).mkdir(parents=True, exist_ok=True)
            for name in (
                "package-test-lane.sh",
                "swift-test-debug-info.sh",
                "swift_static_suites.py",
                "run_swift_test_bundle.py",
                "hung_test_watchdog.py",
                "run_with_timeout.py",
                "ci_process_tree.py",
                "require_swift_test_execution.py",
                "swiftpm-binary-module-guard.sh",
                "swiftpm_prefetch_binary_artifacts.py",
                "github-egress-direct.sh",
                "swift_test_product.py",
            ):
                src = ROOT / "scripts/ci" / name
                if src.is_file():
                    (repo / "scripts/ci" / name).write_bytes(src.read_bytes())
                    (repo / "scripts/ci" / name).chmod(src.stat().st_mode)
            (repo / "scripts/ci/package-test-lane/swift_suite_outcomes.py").write_text("import sys; sys.exit(0)\n")
            (repo / "scripts/ci/swift_package_submodules.py").write_text("import sys\n")

            targets = ["T1Tests", "T2Tests", "T3Tests", "T4Tests", "T5Tests"]
            pkg.mkdir(parents=True)
            (pkg / "Package.resolved").write_text('{"pins": [], "version": 2}\n')
            target_decls = ",\n".join(f'        .testTarget(name: "{t}")' for t in targets)
            (pkg / "Package.swift").write_text(
                f'// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "MultiWarm", targets: [\n{target_decls}\n])\n'
            )
            for t in targets:
                d = pkg / "Tests" / t
                d.mkdir(parents=True)
                (d / f"{t}.swift").write_text(f"import Testing\n@Suite struct {t}Suite {{ @Test func ok() {{}} }}\n")

            # Verify swift_static_suites.py test-targets lists all 5 declared targets.
            tt_res = subprocess.run(
                [sys.executable, str(repo / "scripts/ci/swift_static_suites.py"), "test-targets", str(pkg)],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(tt_res.stdout.splitlines(), targets)

            dev = root / "Xcode.app/Contents/Developer"
            tc_bin = dev / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
            tc_libexec = dev / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm"
            platform = dev / "Platforms/MacOSX.platform"
            sdk = platform / "Developer/SDKs/MacOSX.sdk"
            for d in (tc_bin, tc_libexec, platform / "Developer/Library/Frameworks", sdk, root / "bin", root / "tmp"):
                d.mkdir(parents=True, exist_ok=True)
            bin_products = pkg / ".build/out/Products/Debug"
            bin_products.mkdir(parents=True)
            log = root / "calls.log"
            for tool in (tc_bin / "swift-test", tc_bin / "xctest", tc_libexec / "swiftpm-xctest-helper"):
                tool.write_text("#!/bin/bash\nexit 0\n")
                tool.chmod(0o755)
            (tc_libexec / "swiftpm-testing-helper").write_text(
                "#!/bin/bash\n"
                'for a in "$@"; do\n'
                '  if [ "$a" = --list-tests ]; then\n'
                '    for t in T1Tests T2Tests T3Tests T4Tests; do echo "${t}.${t}Suite/ok()"; done\n'
                '    exit 0\n'
                '  fi\n'
                'done\n'
                'echo "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."\n'
            )
            (tc_libexec / "swiftpm-testing-helper").chmod(0o755)
            (root / "bin/xcrun").write_text(
                "#!/bin/bash\n"
                'case "$*" in\n'
                f'  *"--find swift-test"*) echo "{tc_bin}/swift-test" ;;\n'
                f'  *"--find xctest"*) echo "{tc_bin}/xctest" ;;\n'
                f'  *"--show-sdk-platform-path"*) echo "{platform}" ;;\n'
                f'  *"--show-sdk-path"*) echo "{sdk}" ;;\n'
                '  *) exit 1 ;;\n'
                'esac\n'
            )
            (root / "bin/xcrun").chmod(0o755)
            (root / "bin/xcodebuild").write_text("#!/bin/bash\necho 'Xcode 27.2'\n")
            (root / "bin/xcodebuild").chmod(0o755)
            (root / "bin/swift").write_text(
                "#!/bin/bash\n"
                'if [ "$1" = --version ]; then echo "Apple Swift version 6.4.2"; exit 0; fi\n'
                'if [ "$1" = package ]; then exit 0; fi\n'
                'for a in "$@"; do\n'
                f'  if [ "$a" = --show-bin-path ]; then echo "{bin_products}"; exit 0; fi\n'
                'done\n'
                'echo "swift $*" >> "$FAKE_LOG"\n'
                'if [ "$1" = build ] && [ "$2" = --build-tests ] && [ "${FAIL_BUILD_TESTS:-0}" = 1 ]; then\n'
                '  echo "error: unrelated T5Tests failed to compile"\n'
                '  exit 1\n'
                'fi\n'
                'if [ "$1" = build ]; then\n'
                '  target=""\n'
                '  prev=""\n'
                '  for a in "$@"; do\n'
                '    if [ "$prev" = --target ]; then target="$a"; fi\n'
                '    prev="$a"\n'
                '  done\n'
                '  if [ -n "$target" ]; then\n'
                f'    mkdir -p "{bin_products}/$target.xctest/Contents/MacOS"\n'
                f'    : > "{bin_products}/$target.xctest/Contents/MacOS/$target"\n'
                '  fi\n'
                '  echo "Build complete! (0.10 sec)"\n'
                'fi\n'
            )
            (root / "bin/swift").chmod(0o755)

            env = {
                **os.environ,
                "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                "FAKE_LOG": str(log),
                "DEVELOPER_DIR": str(dev),
                "RUNNER_TEMP": str(root / "tmp"),
                "CMUX_PACKAGE_LANE_TEST_OS": "Darwin",
            }
            for k in ("GITHUB_OUTPUT", "GITHUB_ACTIONS", "CMUX_SWIFT_TEST_DEBUG_INFO", "CMUX_SWIFT_SANITIZE",
                      "CMUX_SWIFT_SUITE_CONFIGURATION", "CMUX_SWIFT_SUITE_TARGETED_BUILD",
                      "CMUX_SWIFT_SUITE_WARM_BUILD_TESTS_MIN_TARGETS", "CMUX_SWIFTPM_SKIP_UPDATE"):
                env.pop(k, None)

            import concurrent.futures
            import shutil

            filters_arg = "T1TestsSuite,T2TestsSuite,T3TestsSuite,T4TestsSuite"
            swift_body = (root / "bin/swift").read_text()

            def _run_snap():
                return subprocess.run(
                    [
                        "bash", "-c",
                        f'set -euo pipefail; source "{repo}/scripts/ci/swiftpm-binary-module-guard.sh"; '
                        f'bin="{root}/fw-bin"; snap="{root}/fw-snap"; mkdir -p "$bin/Sparkle.framework"; '
                        'echo v1 > "$bin/Sparkle.framework/ver"; '
                        'swiftpm_snapshot_frameworks "$bin" "$snap"; '
                        'echo sentinel > "$snap/Sparkle.framework/keep"; '
                        'swiftpm_snapshot_frameworks "$bin" "$snap"; '
                        'test -f "$snap/Sparkle.framework/keep"; '
                        'touch -t 203001010000 "$bin/Sparkle.framework"; '
                        'echo v2 > "$bin/Sparkle.framework/ver"; '
                        'swiftpm_snapshot_frameworks "$bin" "$snap"; '
                        'test ! -f "$snap/Sparkle.framework/keep"; '
                        'grep -qx v2 "$snap/Sparkle.framework/ver"',
                    ],
                    capture_output=True, text=True, check=False,
                )

            # Seed the binary-module-guard stamp once so the warm/fallback copies preserve their pre-populated .build.
            subprocess.run(
                [
                    "bash", "-c",
                    'set -euo pipefail; source scripts/ci/swiftpm-binary-module-guard.sh; '
                    'swiftpm_binary_module_guard Packages/macOS/MultiWarm Packages/macOS/MultiWarm/.build',
                ],
                cwd=repo, env=env, capture_output=True, text=True, check=True, timeout=30,
            )

            def _run_case(case_id: str, warm_all: bool, fail_build_tests: bool):
                croot = root / f"case-{case_id}"
                crepo = croot / "repo"
                shutil.copytree(repo, crepo)
                cbin_products = crepo / "Packages/macOS/MultiWarm/.build/out/Products/Debug"
                cbin_products.mkdir(parents=True, exist_ok=True)
                for t in (targets if warm_all else targets[:4]):
                    (cbin_products / f"{t}.xctest/Contents/MacOS").mkdir(parents=True, exist_ok=True)
                    (cbin_products / f"{t}.xctest/Contents/MacOS/{t}").write_text("")
                cbin = croot / "bin"
                cbin.mkdir(parents=True, exist_ok=True)
                for tool_name in ("xcrun", "xcodebuild"):
                    os.symlink(root / "bin" / tool_name, cbin / tool_name)
                (cbin / "swift").write_text(swift_body.replace(str(bin_products), str(cbin_products)))
                (cbin / "swift").chmod(0o755)
                ctmp = croot / "tmp"
                ctmp.mkdir(parents=True, exist_ok=True)
                clog = croot / "calls.log"
                cenv = {
                    **env,
                    "PATH": f"{cbin}:{os.environ['PATH']}",
                    "FAKE_LOG": str(clog),
                    "RUNNER_TEMP": str(ctmp),
                }
                if fail_build_tests:
                    cenv["FAIL_BUILD_TESTS"] = "1"
                res = subprocess.run(
                    ["bash", "scripts/ci/package-test-lane.sh", "suite", "Packages/macOS/MultiWarm", filters_arg],
                    cwd=crepo, env=cenv, capture_output=True, text=True, timeout=60,
                )
                calls = clog.read_text().splitlines() if clog.exists() else []
                return res, calls

            with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                f1 = pool.submit(_run_case, "cold", False, False)
                f2 = pool.submit(_run_case, "warm", True, False)
                f3 = pool.submit(_run_case, "fallback", True, True)
                f4 = pool.submit(_run_snap)
                r1, calls1 = f1.result()
                r2, calls2 = f2.result()
                r3, calls3 = f3.result()
                snap_res = f4.result()

            # Case 1: Cold/partial slot (T5Tests.xctest missing) stays on 4 individual --target calls with --skip-update.
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(calls1), 4, calls1)
            self.assertTrue(all("--target " in c and "--skip-update" in c for c in calls1), calls1)

            # Case 2: Warm slot (all 5 declared .xctest bundles exist) collapses 4 targets -> ONE --build-tests --skip-update.
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual(len(calls2), 1, calls2)
            self.assertIn("swift build --build-tests ", calls2[0])
            self.assertIn("--skip-update", calls2[0])

            # Case 3: Warm --build-tests fails on unrelated T5Tests -> falls back cleanly to 4 targeted builds (zero false positive).
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertEqual(len(calls3), 5, calls3)
            self.assertIn("--build-tests", calls3[0])
            self.assertEqual(sum(1 for c in calls3[1:] if "--target " in c), 4, calls3)

            # Case 4: swiftpm_snapshot_frameworks skips unchanged frameworks on subsequent calls and updates newer ones.
            self.assertEqual(snap_res.returncode, 0, snap_res.stdout + snap_res.stderr)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_SWIFT_TEST_PRODUCT_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()

