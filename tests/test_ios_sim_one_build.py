"""cmux-next-ios-sim.sh test ui= builds the app once (hermetic).

A `test ui=` step with no kit tests used to run two compiles side by side on a 4-core worker: the Demo
simulator app (for the launch check and the artifact) and the UI tests' build-for-testing in dd-ui. Now
the build-for-testing is the step's one build, and its app is the one the launch check installs. With
kit tests (only=) the side-by-side prebuild stays, since the kit tests need the main build first.

The stale-module retry clears a kept .build/ios-sim-dd folder, which clear-stale-scheme-build-state.sh
must accept (it refused one, so the retry could not clear on the fleet).
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
CLEAR = ROOT / "scripts/cmux-next/clear-stale-scheme-build-state.sh"


def script_text():
    return SCRIPT.read_text(encoding="utf-8")


def build_section(script):
    start = script.index('ui_prebuild_pid="" ui_prebuild_t0=0 ui_one_build=0')
    return script[start:script.index('app="$dd/Build/Products/$configuration-iphonesimulator/CmuxMobileApp.app"', start)]


# The step's one build: since #69290 it calls ui_build_for_testing (the stale-module retry lives there).
ONE_BUILD_OPEN = "if [[ $ui_one_build -eq 1 ]]; then\n  status=0"


def helper_body(script):
    start = script.index("ui_build_for_testing() {")
    return script[start:script.index("\n}\n", start)]


def one_build_branch(script):
    section = build_section(script)
    start = section.index(ONE_BUILD_OPEN)
    return section[start:section.index("\nelse\n", start)]


class OneBuildTests(unittest.TestCase):
    def test_no_kit_tests_means_one_build(self):
        section = build_section(script_text())
        self.assertIn("[[ $run_kit -eq 1 ]] || ui_one_build=1", section)

    def test_one_build_is_foreground_build_for_testing(self):
        one = one_build_branch(script_text())
        self.assertIn('ui_build_for_testing "${ui_prebuild_args[@]}" || status=$?\n', one)
        self.assertNotIn('ui_build_for_testing "${ui_prebuild_args[@]}" &', one)
        self.assertIn('xcodebuild build-for-testing "$@" >"$work/ui-build.log" 2>&1 || s=$?\n',
                      helper_body(script_text()))
        self.assertNotIn("build_command", one)

    def test_guard_runs_before_the_one_build(self):
        script = script_text()
        section = build_section(script)
        guard = section.index('ios_sim_dd_guard "$dd_root/dd-ui"\n')
        self.assertLess(guard, section.index(ONE_BUILD_OPEN))

    def test_stale_modules_retry_clears_dd_ui(self):
        script = script_text()
        self.assertIn("ui_build_for_testing ", one_build_branch(script))
        helper = helper_body(script)
        self.assertIn('stale-pcm-retry-needed.sh" "$work/ui-build.log"', helper)
        self.assertIn('clear-stale-scheme-build-state.sh" "$dd_root/dd-ui"', helper)

    def test_marked_built_only_after_its_status_check(self):
        one = one_build_branch(script_text())
        self.assertLess(one.index("exit 1"), one.index("ios_sim_built"))

    def test_launch_check_takes_the_ui_build_app(self):
        one = one_build_branch(script_text())
        self.assertIn('configuration="$ui_config"', one)
        self.assertIn('app="$dd_root/dd-ui/Build/Products/$ui_config-iphonesimulator/CmuxMobileApp.app"', one)
        self.assertIn("ui_prebuild_status=0", one)
        self.assertIn("- one build:", one)

    def test_one_build_status_reaches_the_ui_tests(self):
        # The simulator section's wait reset ui_prebuild_status, so the UI tests ran `test` (a build)
        # after the one build instead of test-without-building. Run that section's real text.
        script = script_text()
        start = script.index("# --- Simulator ---")
        snippet = script[start:script.index("compile_close", start)]
        for one_build, pid_status, want in (("1", "0", "0"), ("0", "", "")):
            out = subprocess.run(
                ["bash", "-c", 'note() { :; }; ui_one_build=$1; ui_prebuild_status=$2; ui_prebuild_pid=""\n'
                 + snippet + '\nprintf "%s" "$ui_prebuild_status"', "x", one_build, pid_status],
                capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout
            self.assertEqual(out, want, f"ui_one_build={one_build}")

    def test_kit_tests_keep_the_main_build_and_side_prebuild(self):
        section = build_section(script_text())
        rest = section[section.index("\nelse\n", section.index(ONE_BUILD_OPEN)):]
        self.assertIn('"${build_command[@]}" >"$work/build.log"', rest)
        bg = section.index('ui_build_for_testing "${ui_prebuild_args[@]}" &')
        self.assertIn("if [[ $ui_one_build -eq 0 ]]", section[:bg])

    def test_artifact_is_named_by_its_configuration(self):
        script = script_text()
        self.assertIn('"$out/CmuxMobileApp-$configuration-simulator.app.zip"', script)
        self.assertNotIn("CmuxMobileApp-Demo-simulator.app.zip", script)


class ClearKeptDerivedDataTests(unittest.TestCase):
    """The retry may clear one kept ios-sim DerivedData folder of its own checkout, nothing wider."""

    def run_clear(self, rel):
        # Outside /tmp and Library/Caches/cmux-next-ci, which the clear script allows on its own.
        base = None
        for candidate in (Path.home() / ".cache", Path("/var/tmp")):
            try:
                candidate.mkdir(parents=True, exist_ok=True)
                resolved = str(candidate.resolve())
            except OSError:
                continue
            if (
                resolved not in ("/tmp", "/private/tmp")
                and not resolved.startswith(("/tmp/", "/private/tmp/"))
                and "/Library/Caches/cmux-next-ci/" not in (resolved + "/")
            ):
                base = candidate
                break
        if base is None:
            self.fail("no non-/tmp directory available for ClearKeptDerivedDataTests")
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-clear-", dir=base)
        self.addCleanup(tmp.cleanup)
        checkout = Path(tmp.name).resolve()
        (checkout / "scripts/cmux-next").mkdir(parents=True)
        shutil.copy(CLEAR, checkout / "scripts/cmux-next" / CLEAR.name)
        target = checkout / rel
        (target / "Build/Intermediates.noindex").mkdir(parents=True)
        clean_env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("RUNNER_TEMP", "CMUX_NEXT_RELEASE_CAS_ROOT")
        }
        done = subprocess.run(
            ["bash", str(checkout / "scripts/cmux-next" / CLEAR.name), str(target)],
            capture_output=True,
            text=True,
            check=False,
            env=clean_env,
            stdin=subprocess.DEVNULL,
        )
        return done, target

    def test_clears_a_kept_folder(self):
        for rel in (".build/ios-sim-dd/dd", ".build/ios-sim-dd/dd-ui"):
            done, target = self.run_clear(rel)
            self.assertEqual(done.returncode, 0, (rel, done.stdout, done.stderr))

    def test_refuses_the_root_or_deeper(self):
        for rel in (".build/ios-sim-dd", ".build/ios-sim-dd/dd/Build"):
            done, target = self.run_clear(rel)
            self.assertNotEqual(done.returncode, 0, rel)
            self.assertTrue((target / "Build").exists(), rel)


if __name__ == "__main__":
    unittest.main()
