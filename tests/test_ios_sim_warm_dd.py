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


def script_text():
    return SCRIPT.read_text(encoding="utf-8")


def guard_function(script):
    start = script.index("ios_sim_dd_guard() {")
    return script[start:script.index("\n}\n", start) + 3]


STALE_SIGN = re.compile(r"has been modified since the (?:module|precompiled) file '|Failed to query serialized "
                        r"dependencies at '|fatal error: module file '[^']*' not found")
"""The controller's stale_modules signature (cmuxterm-hq build-fleet/cmd/controller/fleet_alerts.go)."""


def kit_test_loop(script):
    """The kit's `xcodebuild test`, its stale-module retry and the note after it: from `for kit_try` to the
    `fi` that closes the note."""
    start = script.index("  for kit_try in 1 2; do\n")
    done = script.index("\n  done\n", start)
    return script[start:script.index("\n  fi\n", done) + 6]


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
        # The kit's only `xcodebuild test` is the one in that loop.
        code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
        self.assertEqual(code.count("xcodebuild test -scheme CmuxMobileKit-Package"), 1)

    STALE = ("error: file '/x/CmuxMobileLinkFFIFFI.h' has been modified since the module file "
             "'/x/CmuxMobileLinkFFIFFI.pcm' was built: size changed from expected 307661 to 307670\n"
             "Testing cancelled because the build failed.")

    def run_kit_tests(self, first_error, fails=1, clear_status=0):
        """The kit test loop with a fake xcodebuild: its first FAILS runs fail with FIRST_ERROR, any later one
        passes. The clear helper records its path and exits CLEAR_STATUS (2: it refused the path)."""
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-kit-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "cmux-next-ios/CmuxMobileKit").mkdir(parents=True)
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "work").mkdir()
        (root / "bin").mkdir()
        real = SCRIPT.parents[2] / "scripts/cmux-next/stale-pcm-retry-needed.sh"
        (root / "scripts/cmux-next/stale-pcm-retry-needed.sh").write_text(real.read_text(encoding="utf-8"))
        (root / "scripts/cmux-next/clear-stale-scheme-build-state.sh").write_text(
            f'echo "$1" >>"{root}/cleared"\nexit {clear_status}\n', encoding="utf-8")
        xcodebuild = root / "bin/xcodebuild"
        xcodebuild.write_text(
            "#!/bin/sh\n"
            f'echo "$*" >>"{root}/runs"\n'
            'for a; do case "$prev" in -resultBundlePath) [ ! -e "$a" ] || { echo "exists: $a"; exit 64; }; mkdir "$a";; esac; prev="$a"; done\n'
            f'n=$(wc -l <"{root}/runs"); if [ "$n" -le {fails} ]; then echo "$FIRST_ERROR"; exit 65; fi\n'
            'echo "** TEST SUCCEEDED **"\n',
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
            'note() { printf "%s\\n" "$*" | tee -a "$summary"; }\n'
            + 'cd "$root"\n'
            + kit_test_loop(script_text())
            + 'echo "status $test_status"\n',
            encoding="utf-8",
        )
        done = subprocess.run(["bash", str(harness)], capture_output=True, text=True, check=False,
                              env={"PATH": f"{root}/bin:/usr/bin:/bin", "FIRST_ERROR": first_error})
        read = lambda name: (root / name).read_text(encoding="utf-8") if (root / name).exists() else ""
        return done, read("runs").splitlines(), read("cleared"), read("SUMMARY.md"), read("work/test.log"), root

    def test_kit_tests_clear_a_stale_dd_test_and_run_again(self):
        done, runs, cleared, summary, log, root = self.run_kit_tests(self.STALE)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 0", done.stdout)
        self.assertEqual(len(runs), 2)
        self.assertIn(f"-derivedDataPath {root}/dd/dd-test", runs[1])
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertIn(f"- stale precompiled modules in {root}/dd/dd-test: cleared, tested again", summary)
        self.assertIn("TEST SUCCEEDED", log)
        self.assertNotIn("kit tests did not run", summary)

    def test_kit_tests_other_failures_are_the_verdict(self):
        done, runs, cleared, summary, log, _ = self.run_kit_tests("error: cannot find 'Foo' in scope")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual(len(runs), 1)
        self.assertEqual(cleared, "")
        self.assertNotIn("kit tests did not run", summary)
        self.assertNotIn("cleared", summary)
        self.assertIn("cannot find 'Foo'", log)

    def test_kit_tests_stale_twice_run_twice_and_keep_the_last_bundle(self):
        # Review L1 of cmux#70526: the second try is the last, whatever it says. Without `|| $kit_try -eq 2`
        # a slot stale twice cleared dd-test again, noted a second retry and deleted the verdict's bundle.
        done, runs, cleared, summary, log, root = self.run_kit_tests(self.STALE, fails=2)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual(len(runs), 2)
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertEqual(summary.count("cleared, tested again"), 1)
        self.assertTrue((root / "work/kit.xcresult").is_dir(), "the last try's result bundle was deleted")
        self.assert_says_no_test_ran(done, root)

    def test_kit_tests_a_refused_clear_keeps_the_first_try(self):
        # Review L2 of cmux#70526: under set -e a clear the helper refuses (exit 2) killed the step before its
        # kit verdict, logs and kit-tests.json; dd and dd-ui tolerate it. The first try is the verdict.
        done, runs, cleared, summary, log, root = self.run_kit_tests(self.STALE, clear_status=2)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual(len(runs), 1)
        self.assertEqual(cleared, f"{root}/dd/dd-test\n")
        self.assertIn("the clear was refused, so the first try is the verdict", summary)
        self.assertNotIn("cleared, tested again", summary)
        self.assertTrue((root / "work/kit.xcresult").is_dir(), "the first try's result bundle was deleted")
        self.assert_says_no_test_ran(done, root)

    def assert_says_no_test_ran(self, done, root):
        # Review of cmuxterm-hq#44492: the stale line was only in test.log, so the controller read exit 65 as a red
        # test result. It goes to the step log (note tees to stdout) in a form the stale_modules signature matches.
        said = [line for line in done.stdout.splitlines() if line.startswith("- kit tests did not run")]
        self.assertEqual(len(said), 1, done.stdout)
        self.assertIn(f"stale precompiled modules in {root}/dd/dd-test", said[0])
        self.assertRegex(said[0], STALE_SIGN)

    def test_kit_tests_tests_that_ran_are_the_verdict_whatever_they_printed(self):
        # Review L3 of cmux#70526: the stale-module text in a run whose tests ran and failed (a test's own
        # output) is not a stale dd-test; only a build that stopped the testing retries.
        done, runs, cleared, summary, log, _ = self.run_kit_tests(
            "error: file '/x/A.h' has been modified since the module file '/x/A.pcm' was built\n"
            "** TEST FAILED **")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("status 65", done.stdout)
        self.assertEqual(len(runs), 1)
        self.assertEqual(cleared, "")
        self.assertNotIn("kit tests did not run", summary)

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
            f'xcode_binary_module_guard() {{ echo "guard $*" >"{root}/calls"; return {rc}; }}\n'
            + guard_function(script_text())
            + f'ios_sim_dd_guard "{dd}"\necho after\n',
            encoding="utf-8",
        )
        done = subprocess.run(["bash", str(harness)], capture_output=True, text=True, check=False)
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
