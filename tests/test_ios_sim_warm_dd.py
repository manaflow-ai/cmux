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
        for build in ('xcodebuild build-for-testing "${ui_build_args[@]}"',
                      'xcodebuild build-for-testing "${ui_prebuild_args[@]}"'):
            at = script.index(build)
            guard = script.rindex('ios_sim_dd_guard "$dd_root/dd-ui"\n', 0, at)
            self.assertNotIn("xcodebuild build", script[guard:at])

    def test_stale_modules_retry_once(self):
        script = script_text()
        main = script.index('"${build_command[@]}" >"$work/build.log"')
        tail = script[main:script.index('app="$dd/Build/Products', main)]
        self.assertIn("stale-pcm-retry-needed.sh", tail)
        self.assertIn('clear-stale-scheme-build-state.sh" "$dd"', tail)

    def test_declares_the_warm_contract_and_marks_a_finished_build(self):
        script = script_text()
        self.assertIn("\n# cmux-ci-warm-contract: swiftpm-v1\n", script)
        self.assertIn('git rev-parse HEAD >"$root/.build/.cmux-ci-built-ref"', script)
        # Marked only once a build succeeded: after each build's status check.
        main = script.index('"${build_command[@]}" >"$work/build.log"')
        check = script.index('tail -40 "$work/build.log"; exit 1; }', main)
        self.assertEqual(script.index("ios_sim_built\n", main), script.index("\n", check) + 1)
        ui = script.index('xcodebuild build-for-testing "${ui_build_args[@]}"')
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
