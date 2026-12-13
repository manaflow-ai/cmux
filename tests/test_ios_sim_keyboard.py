"""The fleet's and ios-live's iPhones skip the keyboard's slide-to-type card (hermetic).

The first keyboard on a new simulator is covered by "Speed up your typing" until Continue is tapped, and it eats
a UI test's taps (keyboard-P0 cell c1, ChatBottomPin, 2026-12-04). scripts/ci/lib/ios-sim-keyboard.sh marks it
shown (com.apple.keyboard.preferences DidShowContinuousPathIntroduction); cmux-next-ios-sim.sh does it on the
UI-test iPhone before any UI test, ios-live's host.sh on every slot boot.
"""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
LIB = ROOT / "scripts/ci/lib/ios-sim-keyboard.sh"
HOST = ROOT / "scripts/ios-live/host.sh"
KEY = "DidShowContinuousPathIntroduction"

# simctl [--set SET] spawn UDID defaults write|read DOMAIN KEY [-bool true]: records the call; a write stores 1
# unless $FIXTURE_STUCK is set; a read prints the stored value (or fails when none).
FAKE_XCRUN = r"""#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE_CALLS"
args=("$@")
[[ "${args[1]}" != --set ]] || args=("${args[0]}" "${args[@]:3}")
if [[ "${args[1]} ${args[3]}" == "spawn defaults" ]]; then
  case "${args[4]}" in
    write) [[ -n "${FIXTURE_STUCK:-}" ]] || printf '1\n' >"$FIXTURE_STATE" ;;
    read) [[ -s "$FIXTURE_STATE" ]] && cat "$FIXTURE_STATE" || { echo "does not exist" >&2; exit 1; } ;;
  esac
fi
"""


class SkipIntroTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ios-sim-keyboard-test-")
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        (self.dir / "xcrun").write_text(FAKE_XCRUN)
        (self.dir / "xcrun").chmod(0o755)
        self.calls = self.dir / "calls"
        self.state = self.dir / "state"

    def bash(self, body, stuck=""):
        env = {**os.environ, "PATH": f"{self.dir}:{os.environ['PATH']}", "FIXTURE_CALLS": str(self.calls),
               "FIXTURE_STATE": str(self.state), "FIXTURE_STUCK": stuck}
        return subprocess.run(["bash", "-c", f"set -euo pipefail; source {shlex.quote(str(LIB))}; {body}"],
                              env=env, capture_output=True, text=True, timeout=30)

    def test_it_writes_the_flag_and_reads_it_back(self):
        p = self.bash('v="$(sim_skip_keyboard_intro UDID1)"; echo "value=$v"')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("value=1", p.stdout)
        self.assertEqual(self.calls.read_text().splitlines(), [
            f"simctl spawn UDID1 defaults write com.apple.keyboard.preferences {KEY} -bool true",
            f"simctl spawn UDID1 defaults read com.apple.keyboard.preferences {KEY}",
        ])

    def test_a_set_is_passed_on(self):
        p = self.bash('sim_skip_keyboard_intro UDID1 /sims >/dev/null')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(all(c.startswith("simctl --set /sims spawn UDID1 ") for c in self.calls.read_text().splitlines()))

    def test_a_write_that_does_not_take_fails(self):
        p = self.bash('v="$(sim_skip_keyboard_intro UDID1)" || { echo "failed"; exit 3; }', stuck="1")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)


class WiringTests(unittest.TestCase):
    def test_the_step_sources_the_helper(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('source "$(dirname "${BASH_SOURCE[0]}")/lib/ios-sim-keyboard.sh"', text)

    def test_the_ui_iphone_skips_the_card_before_any_ui_test(self):
        text = SCRIPT.read_text(encoding="utf-8")
        start = text.index("sim_boot_appearance() {")
        body = text[start:text.index("\n}\n", start)]
        self.assertIn('sim_skip_keyboard_intro "$1"', body)
        primed = text.index('sim_boot_appearance "$ui_udid" "UI test"')
        self.assertGreater(text.index('xcodebuild "$ui_action" "${ui_xcodebuild[@]}"', primed), primed)

    def test_ios_live_slots_skip_the_card_on_boot(self):
        text = HOST.read_text(encoding="utf-8")
        self.assertIn(f"defaults write com.apple.keyboard.preferences {KEY} -bool true", text)
        # Since cac97d8a1d85 the slot boot and its `bootstatus -b` wait run inside sim_boot_and_wait (behind the
        # host-wide boot slot): it returns only once `bootstatus -b` on the slot's set has, with that wait's status.
        boot = text.index('    sim_boot_and_wait "$sims" "$udid"\n')
        self.assertLess(boot, text.index("    keyboard_intro_off\n", boot))
        start = text.index("sim_boot_and_wait() {")
        body = text[start:text.index("\nPYBOOT\n}\n", start)]
        self.assertIn('base = ["xcrun", "simctl"] + (["--set", set_dir] if set_dir else [])', body)
        booted = body.index('subprocess.run(base + ["boot", udid]')
        waited = body.index('rc = subprocess.run(base + ["bootstatus", udid, "-b"]', booted)
        self.assertLess(waited, body.index("sys.exit(rc)", waited))


if __name__ == "__main__":
    unittest.main()
