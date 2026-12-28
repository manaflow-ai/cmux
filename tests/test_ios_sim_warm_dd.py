"""cmux-next-ios-sim.sh keeps its DerivedData across steps (hermetic).

Every sim step used to wipe .build/ios-sim, DerivedData included, so a release-build compiled the whole
app from nothing (268-720 s of Swift on 2026-11-28/29 even when the FFI cache hit). DerivedData now
lives in .build/ios-sim-dd, which the step does not wipe: on a fleet worker's warm step slot the next
step builds incrementally. Each kept DerivedData is guarded first (xcode_binary_module_guard), as
check-release-compile.sh guards its own.
"""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-ios-sim.sh"
STALE_HELPER = SCRIPT.parents[1] / "cmux-next/stale-pcm-retry-needed.sh"
FIXTURES = Path(__file__).resolve().parent / "fixtures/ios_sim_kit_stale"
"""Real kit build logs from the two steps the script's comment cites (2026-11-30), each a stale dd-test: 5c6e1116 (the
stale header also failed the FFI bindings: two `cannot find 'uniffi_...' in scope` errors) and 7e3195c5 (the stale
line about 100 lines above the end, out of the tail the step prints). Changed from the fleet's kit-test.log only where
`xcodebuild test` and `build-for-testing` differ: the worker's checkout path is /w, the result-bundle lines are gone,
the swift-frontend command lines are cut short, and the trailer is build-for-testing's (`xcodebuild test` repeats the
errors under "Testing failed:")."""


def script_text():
    return SCRIPT.read_text(encoding="utf-8")


def guard_function(script):
    start = script.index("ios_sim_dd_guard() {")
    return script[start:script.index("\n}\n", start) + 3]


STALE_SIGN = re.compile(r"has been modified since the (?:module|precompiled) file '|Failed to query serialized "
                        r"dependencies at '|fatal error: module file '[^']*' not found|error reading dependency file "
                        r"'([^']+)'")
"""A copy of the controller's stale_modules regex: cmuxterm-hq build-fleet/cmd/controller/fleet_alerts.go:77 (hq main
ac2605e6), itself built from build-fleet/recipes/slot-inputs.py:57 STALE_MODULE_SIGNS. Update it when they change."""


def kit_test_loop(script):
    """The kit's build-for-testing, its stale-module retry, the note after it, and test-without-building or the log's
    tail, through the build/test timing note: from `kit_xcb=(` to that note's line."""
    start = script.index("  kit_xcb=(")
    timing = script.index('  note "- CmuxMobileKit tests: build-for-testing', start)
    return script[start:script.index("\n", timing) + 1]


def script_functions(script):
    """The script's own note() and compile group functions, so a harness writes where the step does."""
    lines = [line for line in script.splitlines()
             if line.startswith(("note() {", "compile_group=\"\"", "compile_open() {", "compile_close() {"))]
    assert len(lines) == 4, lines
    return "\n".join(lines) + "\n"


class KeptDerivedDataTests(unittest.TestCase):
    def test_kept_root_is_not_wiped(self):
        script = script_text()
        self.assertIn('work="$root/.build/ios-sim"\n', script)
        self.assertIn('kept_dd="$root/.build/ios-sim-dd"\n', script)
        self.assertIn('rm -rf "$out" "$work"\n', script)
        self.assertNotRegex(script, r'rm -rf[^\n]*\$kept_dd')
        # A slot runner's own root still wins; else the kept one, never $work.
        roots = re.findall(r'dd_root="\$\{CMUX_DERIVED_DATA_SLOT:-([^}]*)\}"', script)
        self.assertTrue(roots)
        self.assertEqual(set(roots), {"$kept_dd"})

    def test_every_derived_data_path_is_under_the_root(self):
        for path in re.findall(r'-derivedDataPath "([^"]+)"', script_text()):
            self.assertRegex(path, r'^\$(dd|dd_root/[a-z-]+)$')

    def test_guard_runs_before_each_shared_build(self):
        script = script_text()
        main = script.index('"${build_command[@]}" >"$work/build.log"')
        self.assertLess(script.rindex('ios_sim_dd_guard "$dd"\n', 0, main), main)
        for build in ('ui_build_for_testing "${ui_build_args[@]}"',
                      'ui_build_for_testing "${ui_prebuild_args[@]}"'):
            at = script.index(build)
            guard = script.rindex('ios_sim_dd_guard "$dd_root/dd-ui"\n', 0, at)
            self.assertNotIn("xcodebuild build", script[guard:at])

    def test_stale_modules_retry_once(self):
        script = script_text()
        main = script.index('"${build_command[@]}" >"$work/build.log"')
        tail = script[main:script.index('app="$dd/Build/Products', main)]
        self.assertIn("stale-pcm-retry-needed.sh", tail)
        self.assertIn('clear-stale-scheme-build-state.sh" "$dd"', tail)

    def test_kit_tests_retry_stale_modules_once(self):
        # Steps 5c6e1116 and 7e3195c5 (2026-11-30): a stale module in the kept dd-test failed the kit's
        # suite at compile time, and only dd and dd-ui had the retry.
        script = script_text()
        body = kit_test_loop(script)
        self.assertIn('-derivedDataPath "$dd_root/dd-test"', body)
        self.assertIn("stale-pcm-retry-needed.sh", body)
        self.assertIn('clear-stale-scheme-build-state.sh" "$dd_root/dd-test"', body)
        # The kit's only build is the one in that loop (test-without-building then runs its products).
        code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
        self.assertEqual(code.count('xcodebuild build-for-testing "${kit_xcb[@]}"'), 1)
        self.assertIn("for kit_try in 1 2; do", body)

    STALE = ("<unknown>:0: error: file '/x/CmuxMobileLinkFFIFFI.h' has been modified since the module file "
             "'/x/CmuxMobileLinkFFIFFI.pcm' was built: size changed from expected 307661 to 307670\n"
             "** TEST BUILD FAILED **")

    def run_kit_tests(self, *errors, clear_status=0):
        """The kit build and test run with a fake xcodebuild: its Nth run fails with ERRORS[N-1] (exit 65), any later
        one passes. The clear helper records its path and exits CLEAR_STATUS (2: it refused the path). The harness
        runs the script's own note(), which writes the step log (stdout) and SUMMARY.md, and the script runs through
        test-without-building, or the tail of test.log it prints on a failed build."""
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-kit-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "cmux-next-ios/CmuxMobileKit").mkdir(parents=True)
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "work").mkdir()
        (root / "bin").mkdir()
        (root / "out").mkdir()
        for n, error in enumerate(errors, 1):
            (root / f"out/{n}").write_text(error + "\n", encoding="utf-8")
        (root / "scripts/cmux-next/stale-pcm-retry-needed.sh").write_text(STALE_HELPER.read_text(encoding="utf-8"))
        # The measured pass after test-without-building (T43): the real helper, which finds no kit tests in this tree,
        # so it selects none and runs nothing.
        (root / "scripts/ci").mkdir(parents=True)
        (root / "scripts/ci/ios_kit_measured_alone.py").write_text(
            (SCRIPT.parent / "ios_kit_measured_alone.py").read_text(encoding="utf-8"), encoding="utf-8")
        (root / "scripts/ci/ci_process_tree.py").write_text(
            (SCRIPT.parent / "ci_process_tree.py").read_text(encoding="utf-8"), encoding="utf-8")
        (root / "scripts/cmux-next/clear-stale-scheme-build-state.sh").write_text(
            f'echo "$1" >>"{root}/cleared"\nexit {clear_status}\n', encoding="utf-8")
        xcodebuild = root / "bin/xcodebuild"
        xcodebuild.write_text(
            "#!/bin/sh\n"
            f'echo "$*" >>"{root}/runs"\n'
            'for a; do case "$prev" in -resultBundlePath) [ ! -e "$a" ] || { echo "exists: $a"; exit 64; }; mkdir "$a";; esac; prev="$a"; done\n'
            f'n=$(($(wc -l <"{root}/runs")))\n'
            f'if [ -f "{root}/out/$n" ]; then cat "{root}/out/$n"; exit 65; fi\n'
            'echo "** TEST BUILD SUCCEEDED **"\n',
            encoding="utf-8",
        )
        xcodebuild.chmod(0o755)
        for f in ("stale-pcm-retry-needed.sh", "clear-stale-scheme-build-state.sh"):
            (root / "scripts/cmux-next" / f).chmod(0o755)
        harness = root / "kit.sh"
        harness.write_text(
            "set -euo pipefail\n"
            f'root="{root}"; work="{root}/work"; dd_root="{root}/dd"; summary="{root}/SUMMARY.md"\n'
            'test_udid=UDID; kit_env=(); kit_only=()\n'
            + script_functions(script_text())
            + 'cd "$root"\n'
            + kit_test_loop(script_text())
            + 'echo "status $test_status"\n',
            encoding="utf-8",
        )
        done = subprocess.run(["bash", str(harness)], capture_output=True, text=True, check=False,
                              env={"PATH": f"{root}/bin:/usr/bin:/bin"}, stdin=subprocess.DEVNULL)
        read = lambda name: (root / name).read_text(encoding="utf-8") if (root / name).exists() else ""
        runs = read("runs").splitlines()
        builds = [run for run in runs if run.startswith("build-for-testing ")]
        tests = [run for run in runs if run.startswith("test-without-building ")]
        return done, builds, tests, read("cleared"), read("SUMMARY.md"), read("work/test.log"), root

    def test_kit_tests_clear_a_stale_dd_test_and_run_again(self):
        done, builds, tests, cleared, summary, log, root = self.run_kit_tests(self.STALE)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 0", done.stdout)
        self.assertEqual(len(builds), 2)
        self.assertEqual(len(tests), 1)
        self.assertIn(f"-derivedDataPath {root}/dd/dd-test", builds[1])
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertIn(f"- stale precompiled modules in {root}/dd/dd-test: cleared, built again", summary)
        self.assertIn("TEST BUILD SUCCEEDED", log)
        self.assertNotIn("kit tests did not run", done.stdout + summary)

    def test_kit_tests_other_failures_are_the_verdict(self):
        done, builds, tests, cleared, summary, log, _ = self.run_kit_tests("error: cannot find 'Foo' in scope")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual((len(builds), len(tests)), (1, 0))
        self.assertEqual(cleared, "")
        self.assertNotIn("cleared", summary)
        self.assertNotIn("kit tests did not run", done.stdout + summary)
        self.assertIn("cannot find 'Foo'", log)
        self.assertNotRegex(done.stdout, STALE_SIGN)

    def test_kit_tests_stale_twice_build_twice_and_say_no_test_ran(self):
        # Review L1 of cmux#70526: the second build is the last, whatever it says. Without `|| $kit_try -eq 2` a slot
        # stale twice cleared dd-test again and noted a second retry.
        done, builds, tests, cleared, summary, log, root = self.run_kit_tests(self.STALE, self.STALE)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual((len(builds), len(tests)), (2, 0))
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertEqual(summary.count("cleared, built again"), 1)
        self.assert_says_no_test_ran(done, summary, root)

    def test_kit_tests_a_refused_clear_leaves_no_clean_retry(self):
        # Review L2 of cmux#70526: under set -e a clear the helper refuses (exit 2) killed the step before its kit
        # verdict, logs and kit-tests.json; dd and dd-ui tolerate it. Review r4 L2 of cmux#71346: its note does not
        # call the stale build a verdict, since the next note says no test ran.
        done, builds, tests, cleared, summary, log, root = self.run_kit_tests(self.STALE, clear_status=2)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual((len(builds), len(tests)), (1, 0))
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertIn(f"- stale precompiled modules in {root}/dd/dd-test: the clear was refused; no clean retry", summary)
        self.assertNotIn("verdict", summary)
        self.assertNotIn("cleared, built again", summary)
        self.assert_says_no_test_ran(done, summary, root)

    def test_kit_tests_a_stale_last_build_has_no_verdict_whatever_else_failed(self):
        # Review r4 H1 of cmux#71346, with the real logs. A stale header also fails the code that imports it: in
        # 5c6e1116 the generated FFI bindings stopped on `cannot find 'uniffi_...' in scope`. An "error of the build's
        # own" gate read that as the commit's red, noted "that error is the verdict" and never "kit tests did not
        # run", so the step went red on a host fault once the stale line left the printed tail (as in 7e3195c5). A
        # last build that is still stale has no verdict, so any error beside the stale line counts the same.
        own = "/w/Sources/A/Foo.swift:12:5: error: cannot find 'bar' in scope\n"
        logs = {step: (FIXTURES / f"{step}-kit-build.log").read_text(encoding="utf-8")
                for step in ("5c6e1116", "7e3195c5")}
        logs["an error beside it"] = own + self.STALE
        self.assertIn("error: cannot find 'uniffi_cmux_mobile_link_ffi_checksum_func_harness_tuck' in scope",
                      logs["5c6e1116"])
        for name, log in logs.items():
            for case, kw in (("refused clear", {"clear_status": 2}), ("stale twice", {})):
                with self.subTest(log=name, case=case):
                    errors = (log,) if kw else (log, log)
                    done, builds, tests, cleared, summary, _, root = self.run_kit_tests(*errors, **kw)
                    self.assertEqual(done.returncode, 0, done.stderr)
                    self.assertIn("status 65", done.stdout)
                    self.assertEqual(tests, [])
                    self.assertNotIn("verdict", summary)
                    self.assert_says_no_test_ran(done, summary, root)
        # In 7e3195c5 the stale line is out of the tail the step prints: only the note tells the controller.
        tail = "\n".join(logs["7e3195c5"].splitlines()[-60:])
        self.assertNotRegex(tail, STALE_SIGN)

    def test_kit_tests_an_error_that_outlives_the_clear_is_the_verdict(self):
        # Review r4 M1 of cmux#71346: what decides is the step log the controller reads, the printed tail included.
        # A clear that works leaves a log of the commit's own error alone, with no stale line anywhere in the step
        # log, so the controller reads exit 65 as the commit's red (trace row 5b).
        own = "/w/Sources/A/Foo.swift:12:5: error: cannot find 'bar' in scope\n** TEST BUILD FAILED **"
        done, builds, tests, cleared, summary, log, root = self.run_kit_tests(own + "\n" + self.STALE, own)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual((len(builds), len(tests)), (2, 0))
        self.assertIn("cleared, built again", summary)
        self.assertIn("cannot find 'bar' in scope", done.stdout, "the step log lost the tail of the failed build")
        self.assertNotIn("kit tests did not run", done.stdout + summary)
        self.assertNotRegex(done.stdout, STALE_SIGN)

    def test_kit_tests_run_once_built(self):
        done, builds, tests, cleared, summary, log, root = self.run_kit_tests()
        self.assertIn("status 0", done.stdout)
        self.assertEqual((len(builds), len(tests)), (1, 1))
        self.assertIn(f"-resultBundlePath {root}/work/kit.xcresult", tests[0])
        self.assertIn("- CmuxMobileKit tests: build-for-testing", done.stdout)

    def assert_says_no_test_ran(self, done, summary, root):
        # Review of cmuxterm-hq#44492: the stale line was only in test.log, so the controller read exit 65 as a red
        # test result. It goes to the step log (the script's note() tees to stdout) in a form the controller's
        # stale_modules signature matches, and to SUMMARY.md.
        said = [line for line in done.stdout.splitlines() if line.startswith("- kit tests did not run")]
        self.assertEqual(len(said), 1, done.stdout)
        self.assertIn(f"stale precompiled modules in {root}/dd/dd-test", said[0])
        self.assertRegex(said[0], STALE_SIGN)
        self.assertIn(said[0], summary)

    # One line per sign: the helper's three and the controller's dependency-file sign.
    SIGN_LINES = (
        "<unknown>:0: error: file '/x/H.h' has been modified since the module file '/x/M.pcm' was built",
        "<unknown>:0: error: file '/x/H.h' has been modified since the precompiled file '/x/P.pch' was built",
        "error: Failed to query serialized dependencies at '/x/dd/Intermediates.noindex'",
        "fatal error: module file '/x/M.pcm' not found: module file not found",
        "error: error reading dependency file '/x/Foo.d': unexpected end of file",
    )

    def test_the_stale_helper_signs_are_the_controllers(self):
        # Review r4 L1 of cmux#71346: the kit's note had a third hand copy of the signs. It now quotes the line the
        # helper prints, so each sign the helper knows must be one the controller (STALE_SIGN) knows, or the note
        # would carry a line the controller cannot read.
        helper = STALE_HELPER.read_text(encoding="utf-8")
        found = re.search(r'^signs="(.+)"$', helper, re.M)
        self.assertIsNotNone(found, "the helper's signs are not in one signs= line")
        signs, depth, part = [], 0, ""
        for char in found.group(1):
            depth += {"(": 1, ")": -1}.get(char, 0)
            if char == "|" and depth == 0:
                signs.append(part)
                part = ""
            else:
                part += char
        signs.append(part)
        self.assertEqual(len(signs), 3, signs)
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-signs-")
        self.addCleanup(tmp.cleanup)
        for sign in signs:
            with self.subTest(sign=sign):
                lines = [line for line in self.SIGN_LINES if re.search(sign, line)]
                self.assertTrue(lines, f"no sample line for the helper's sign {sign!r}")
                for line in lines:
                    self.assertRegex(line, STALE_SIGN)
                    log = Path(tmp.name) / "build.log"
                    log.write_text(f"warning: one\n{line}\n{line} again\n", encoding="utf-8")
                    quiet = subprocess.run(["bash", str(STALE_HELPER), str(log)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual((quiet.returncode, quiet.stdout), (0, ""))
                    printed = subprocess.run(["bash", str(STALE_HELPER), "--print", str(log)], capture_output=True,
                                             text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual((printed.returncode, printed.stdout), (0, line + "\n"))
        log = Path(tmp.name) / "green.log"
        log.write_text("** TEST BUILD SUCCEEDED **\n", encoding="utf-8")
        for args in ([], ["--print"]):
            done = subprocess.run(["bash", str(STALE_HELPER), *args, str(log)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual((done.returncode, done.stdout), (1, ""))

    def test_note_writes_the_step_log_and_the_summary(self):
        # Review r3 of cmux#71346: the harness ran its own copy of note(), so a note() that wrote only SUMMARY.md
        # passed every test. This runs the script's.
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-note-")
        self.addCleanup(tmp.cleanup)
        summary = Path(tmp.name) / "SUMMARY.md"
        done = subprocess.run(
            ["bash", "-c", f'set -euo pipefail; summary="{summary}"\n' + script_functions(script_text())
             + 'note "- a line"\n'], capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "- a line\n")
        self.assertEqual(summary.read_text(encoding="utf-8"), "- a line\n")

    def test_declares_the_warm_contract_and_marks_a_finished_build(self):
        script = script_text()
        self.assertIn("\n# cmux-ci-warm-contract: swiftpm-v1\n", script)
        self.assertIn('git rev-parse HEAD >"$root/.build/.cmux-ci-built-ref"', script)
        # Marked only once a build succeeded: after each build's status check.
        main = script.index('"${build_command[@]}" >"$work/build.log"')
        check = script.index('tail -40 "$work/build.log"; exit 1; }', main)
        self.assertEqual(script.index("ios_sim_built\n", main), script.index("\n", check) + 1)
        ui = script.index('ui_build_for_testing "${ui_build_args[@]}"')
        ui_check = script.index('note "- UI test build: exit $status"; exit 1; }', ui)
        self.assertLess(ui_check, script.index("ios_sim_built\n", ui))
        self.assertLess(script.index("ios_sim_built\n", ui), script.index("exit 0", ui))

    def run_guard(self, rc, built):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-dd-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        dd = root / "dd"
        dd.mkdir()
        if built:
            (dd / "Build").mkdir()
        harness = root / "guard.sh"
        harness.write_text(
            "set -euo pipefail\n"
            f'root="{root}"; summary="{root}/SUMMARY.md"\n'
            'note() { printf "%s\\n" "$*" | tee -a "$summary"; }\n'
            'ios_sim_seed_source_packages() { :; }\n'
            'ios_sim_dd_prune_embedded() { :; }\n'
            f'xcode_binary_module_guard() {{ echo "guard $*" >"{root}/calls"; return {rc}; }}\n'
            + guard_function(script_text())
            + f'ios_sim_dd_guard "{dd}"\necho after\n',
            encoding="utf-8",
        )
        done = subprocess.run(["bash", str(harness)], capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)
        return done, (root / "calls").read_text(encoding="utf-8"), dd

    def test_guard_notes_kept_or_cold(self):
        done, calls, dd = self.run_guard(0, built=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"- DerivedData: kept in {dd} (incremental)", done.stdout)
        self.assertIn(f"guard {dd.parent} {dd} -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp", calls)
        done, _, dd = self.run_guard(0, built=False)
        self.assertIn(f"- DerivedData: empty in {dd} (cold)", done.stdout)

    def test_fetch_failure_is_infrastructure(self):
        done, _, _ = self.run_guard(75, built=True)
        self.assertEqual(done.returncode, 75)
        self.assertNotIn("after", done.stdout)


if __name__ == "__main__":
    unittest.main()
