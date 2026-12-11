#!/usr/bin/env python3
"""crash_gate_no_socket: the crash gate names a first frame that never drew as an infra/display failure of its runner."""
import os, sys, unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next"))
import crash_gate_no_socket as gate  # noqa: E402

# The main thread of run 46310537586's no-socket-frozen.txt, trimmed.
IDLE = """    1437 Thread_12753032   DispatchQueue_1: com.apple.main-thread  (serial)
    + 1437 -[NSApplication run]  (in AppKit) + 396
    +   1437 _BlockUntilNextEventMatchingListInMode  (in HIToolbox) + 48
    +     1433 __CFRunLoopServiceMachPort  (in CoreFoundation) + 160
    +       1433 mach_msg2_trap  (in libsystem_kernel.dylib) + 8"""
BUSY = """    1437 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 1437 -[NSApplication run]  (in AppKit) + 396
    +   1437 WorkspaceSpawner.start()  (in CmuxNextApp) + 12"""


def message(alive=True, stack=IDLE, runner="cmux-austin-mini-1-glaeda-5"):
    return gate.no_socket_message("frozen", "/tmp/s.sock", "absent", "/m/s.sock", "absent", alive,
                                  {"error": "[Errno 2] No such file or directory"}, stack, runner)


class NoSocketMessageTests(unittest.TestCase):
    def test_idle_main_thread_is_infra_display_on_the_named_runner(self):
        text = message()
        self.assertIn("infra/display", text)
        self.assertIn("first frame never drew", text)
        self.assertIn("cmux-austin-mini-1-glaeda-5", text)
        self.assertNotIn("a Debug build is required", text)

    def test_busy_main_thread_is_not_called_infra(self):
        text = message(stack=BUSY)
        self.assertNotIn("infra/display", text)
        self.assertIn("busy", text)

    def test_exited_app_says_it_exited(self):
        text = message(alive=False, stack="")
        self.assertIn("exited before", text)
        self.assertNotIn("infra/display", text)

    def test_unset_runner_name_is_said(self):
        self.assertIn("RUNNER_NAME unset", message(runner=""))

    def test_the_stack_is_kept_beside_the_line(self):
        self.assertIn("main thread (no-socket-frozen.txt)", message())
        self.assertIn("/tmp/s.sock is absent", message())



class GateNamesItsSocketTests(unittest.TestCase):
    """The gate hands the app the socket it polls (CMUX_NEXT_SOCKET_PATH) instead of guessing it from the copy's name:
    the build fleet's app (`com.cmuxterm.app.debug.ci.scheme.<hash>`) keeps its own socket under a renamed copy, and
    run 47231268137 read that as "first frame never drew" on ultra2-glaeda-8 while the window was up."""

    def test_launch_env_sets_the_socket_override(self):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next",
                            "crash-ends-app-gate.py")
        with open(path, encoding="utf-8") as file:
            source = file.read()
        self.assertIn('"CMUX_NEXT_SOCKET_PATH": sock', source)


class SampleDiagnosticTests(unittest.TestCase):
    def test_sample_timeout_does_not_abort_the_crash_scenarios(self):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next",
                            "crash-ends-app-gate.py")
        with open(path, encoding="utf-8") as file:
            source = file.read()
        self.assertIn("except subprocess.TimeoutExpired:", source)
        self.assertIn("if before is not None and PRIMARY not in before:", source)


if __name__ == "__main__":
    unittest.main()
