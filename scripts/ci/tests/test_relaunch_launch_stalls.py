"""relaunch_restore_check's launch stalls: each round keeps the relaunched app's main-thread stalls of its first
seconds, placed on the launch marks' clock, so a gap between two marks names what held the main thread (run 2:
~290-370 ms between `cef.step.create_window` and `cef.step.first_window` with little marked in between).

Run: python3 -I scripts/ci/tests/test_relaunch_launch_stalls.py"""

import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    import relaunch_restore_check as R  # noqa: E402
except ImportError as error:
    raise unittest.SkipTest(f"relaunch_restore_check does not import here: {error}")

SPAWN = 5_000_000_000


def record(at_ms, ms, frames, task=None, cpu=None):
    out = {"kind": "stall", "start_uptime_ns": SPAWN + at_ms * 1_000_000, "duration_ms": ms,
           "cpu_ms": ms if cpu is None else cpu, "frames": frames}
    if task:
        out["task_owner"] = task
    return out


class LaunchStallTests(unittest.TestCase):
    def stalls(self, records, spawned=SPAWN):
        with mock.patch.object(R, "call", return_value={"records": records}) as call:
            got = R.launch_stalls(mock.Mock(sock="s"), spawned)
        return got, call

    def test_places_stalls_on_the_spawn_clock_in_order_with_the_apps_frames(self):
        got, call = self.stalls([
            record(1100, 180.4, ["libsystem_kernel mach_msg2_trap + 8", "CmuxNextApp HomeChief.read + 40",
                                 "Chromium Framework +0x1234"], task="home.local_chief", cpu=170),
            record(880, 62, ["CmuxNextApp AppServices.startNonPaintServices + 12"]),
        ])
        self.assertEqual(call.call_args.args[1], "debug.hangs")
        self.assertEqual([s["at_ms"] for s in got], [880, 1100])
        late = got[1]
        self.assertEqual((late["ms"], late["cpu_ms"], late["task"]), (180, 170, "home.local_chief"))
        self.assertEqual(late["frames"], ["CmuxNextApp HomeChief.read + 40", "Chromium Framework +0x1234"])

    def test_keeps_the_raw_stack_when_no_frame_is_the_apps(self):
        got, _ = self.stalls([record(500, 70, ["libsystem_kernel mach_msg2_trap + 8", "CoreFoundation __CFRunLoopRun"])])
        self.assertEqual(got[0]["frames"], ["libsystem_kernel mach_msg2_trap + 8", "CoreFoundation __CFRunLoopRun"])

    def test_drops_stalls_before_the_spawn_and_past_the_window(self):
        got, _ = self.stalls([record(-20, 90, []), record(7000, 90, []), record(300, 90, [])])
        self.assertEqual([s["at_ms"] for s in got], [300])

    def test_keeps_at_most_the_first_few(self):
        got, _ = self.stalls([record(100 * i, 60, []) for i in range(20)])
        self.assertEqual(len(got), R.STALLS_KEPT)
        self.assertEqual(got[0]["at_ms"], 0)

    def test_no_clock_reads_nothing(self):
        got, call = self.stalls([record(300, 90, [])], spawned=0)
        self.assertEqual(got, [])
        call.assert_not_called()

    def test_an_unreachable_app_reads_no_stalls(self):
        with mock.patch.object(R, "call", return_value={"error": "refused"}):
            self.assertEqual(R.launch_stalls(mock.Mock(sock="s"), SPAWN), [])


if __name__ == "__main__":
    unittest.main()
