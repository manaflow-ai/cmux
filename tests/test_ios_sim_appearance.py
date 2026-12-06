"""cmux-next-ios-sim.sh primes the UI-test iPhone's appearance, so XCUIDevice.appearance works (hermetic).

On the simulator, `XCUIDevice.shared.appearance = .dark` only changes the screen after `simctl ui` has changed the
booted device's appearance twice (to the other look and back); before that the getter reads dark while every app
and screenshot stays light (scripts/ci/lib/ios-sim-appearance.sh). The step's UI-test iPhone is primed right after
it is made, before any UI test, recording or reboot.
"""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
LIB = ROOT / "scripts/ci/lib/ios-sim-appearance.sh"

# simctl [--set SET] ui UDID appearance [LOOK]: records the call; a set changes the look in $FIXTURE_STATE unless
# $FIXTURE_STUCK names one the device keeps; a read prints the look.
FAKE_XCRUN = r"""#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE_CALLS"
args=("$@")
[[ "${args[1]}" != --set ]] || args=("${args[0]}" "${args[@]:3}")
if [[ "${args[0]} ${args[1]} ${args[3]}" == "simctl ui appearance" ]]; then
  if [[ ${#args[@]} -ge 5 ]]; then
    [[ -n "${FIXTURE_STUCK:-}" ]] || printf '%s\n' "${args[4]}" >"$FIXTURE_STATE"
  else
    cat "$FIXTURE_STATE"
  fi
fi
"""


class PrimeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ios-sim-appearance-test-")
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        (self.dir / "xcrun").write_text(FAKE_XCRUN)
        (self.dir / "xcrun").chmod(0o755)
        self.calls = self.dir / "calls"
        self.state = self.dir / "state"

    def bash(self, body, start="light", stuck=""):
        self.state.write_text(start + "\n")
        env = {**os.environ, "PATH": f"{self.dir}:{os.environ['PATH']}", "FIXTURE_CALLS": str(self.calls),
               "FIXTURE_STATE": str(self.state), "FIXTURE_STUCK": stuck}
        return subprocess.run(["bash", "-c", f"set -euo pipefail; source {shlex.quote(str(LIB))}; {body}"],
                              env=env, capture_output=True, text=True, timeout=30)

    def test_a_light_device_goes_to_dark_and_back(self):
        # `simctl ui light` on a light device is a no-op that primes nothing: the prime goes through dark.
        p = self.bash('v="$(sim_prime_appearance UDID1)"; echo "value=$v"', start="light")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("value=light", p.stdout)
        self.assertEqual(self.calls.read_text().splitlines(), [
            "simctl ui UDID1 appearance",
            "simctl ui UDID1 appearance dark",
            "simctl ui UDID1 appearance light",
            "simctl ui UDID1 appearance",
        ])

    def test_a_dark_device_still_gets_two_real_changes(self):
        # Already dark, `dark, light` would change it once (2026-12-04: one change left XCUIDevice.appearance
        # broken on a device that was dark), so it goes light, dark, light.
        p = self.bash('v="$(sim_prime_appearance UDID1 light)"; echo "value=$v"', start="dark")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("value=light", p.stdout)
        self.assertEqual(self.calls.read_text().splitlines()[1:-1], [
            "simctl ui UDID1 appearance light",
            "simctl ui UDID1 appearance dark",
            "simctl ui UDID1 appearance light",
        ])

    def test_dark_ends_dark_and_a_set_is_passed_on(self):
        p = self.bash('v="$(sim_prime_appearance UDID1 dark /sims)"; echo "value=$v"', start="dark")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("value=dark", p.stdout)
        self.assertEqual(self.calls.read_text().splitlines(), [
            "simctl --set /sims ui UDID1 appearance",
            "simctl --set /sims ui UDID1 appearance light",
            "simctl --set /sims ui UDID1 appearance dark",
            "simctl --set /sims ui UDID1 appearance",
        ])

    def test_a_look_that_does_not_take_fails(self):
        p = self.bash('v="$(sim_prime_appearance UDID1 light)" || { echo "failed with $v"; exit 3; }',
                      start="dark", stuck="1")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn("failed with dark", p.stdout)

    def test_an_unknown_look_is_refused(self):
        p = self.bash('sim_prime_appearance UDID1 sepia')
        self.assertEqual(p.returncode, 2, p.stdout + p.stderr)
        self.assertFalse(self.calls.exists())


class WiringTests(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text(encoding="utf-8")

    def test_the_step_sources_the_helper(self):
        self.assertIn('source "$(dirname "${BASH_SOURCE[0]}")/lib/ios-sim-appearance.sh"', self.text)

    def test_the_ui_iphone_is_primed_before_any_ui_test(self):
        made = self.text.index('ui_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "cmux-next-ios-sim-ui-')
        primed = self.text.index('sim_boot_appearance "$ui_udid" "UI test"', made)
        # Between creating the iPhone and priming it, nothing runs a test or records it.
        between = self.text[made:primed]
        for word in ("xcodebuild", "recordVideo", "ui_profile_start", "ui_duress_runs", "ui_cold_tests"):
            self.assertNotIn(word, between)
        # Every UI run, recording and cold reboot comes after the prime.
        for call in ('xcodebuild "$ui_action" "${ui_xcodebuild[@]}"', 'recordVideo $(sim_display "$ui_udid")',
                     "ui_duress_runs\n", "ui_cold_tests plain"):
            self.assertGreater(self.text.index(call, made), primed, call)

    def test_the_wrapper_boots_then_primes_light(self):
        # The prime needs a booted device. Since cac97d8a1d85 the boot and its `bootstatus -b` wait run inside
        # sim_boot_and_wait (behind the host-wide boot slot), so the wrapper calls it first and it returns only
        # once `bootstatus -b` has, with that wait's status (a failed wait still stops the step under `set -e`).
        start = self.text.index("sim_boot_appearance() {")
        body = self.text[start:self.text.index("\n}\n", start)]
        self.assertLess(body.index('  sim_boot_and_wait "$1"\n'), body.index('sim_prime_appearance "$1" light'))
        start = self.text.index("sim_boot_and_wait() {")
        boot = self.text[start:self.text.index("\nPYBOOT\n}\n", start)]
        booted = boot.index('subprocess.run(base + ["boot", udid]')
        waited = boot.index('rc = subprocess.run(base + ["bootstatus", udid, "-b"]', booted)
        self.assertLess(waited, boot.index("sys.exit(rc)", waited))


if __name__ == "__main__":
    unittest.main()
