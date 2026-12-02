#!/usr/bin/env python3
"""idle_cpu.py names who asks each idle acpmux daemon for what (`_acpmux/callers`, read with the bundle's
`acpmux daemon stats --json` at the daemon's own socket). Both daemons of an idle app woke in a burst every
30 s (cmux20-bench, 2026-12-01, 5 s windows: 11-14 wakes in each 6th window, 1-4 between), and the
isolated daemon idle test has no such timer: a client asks, and only the daemon's caller table names it.
Run: python3 -I scripts/cmux-next/tests/test_idle_cpu_daemon_callers.py (not a CI job)."""
import ctypes, os, sys, unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
if sys.platform == "darwin":
    import idle_cpu  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import idle_cpu  # noqa: E402

LSOF = """p20
f3
n/tmp/cmux-fresh-x/home/.acpmux/acpmux.sock
f9
n->0x1234
f12
n/tmp/cmux-fresh-x/home/.acpmux/run/other.sock
"""


class DaemonCallers(unittest.TestCase):
    def test_the_listening_socket_of_a_daemon(self):
        self.assertEqual(idle_cpu.listening_sockets(LSOF),
                         ["/tmp/cmux-fresh-x/home/.acpmux/acpmux.sock", "/tmp/cmux-fresh-x/home/.acpmux/run/other.sock"])

    def test_no_socket_is_no_path(self):
        self.assertEqual(idle_cpu.listening_sockets("p20\nf9\nn->0x1234\n"), [])

    def test_each_daemon_is_read_at_its_socket(self):
        rows = [{"kind": "acpmux-daemon", "pid": 20, "wakeups_per_s": 0.9},
                {"kind": "acpmux-daemon", "pid": 21, "wakeups_per_s": 0.0},
                {"kind": "app", "pid": 10, "wakeups_per_s": 2.0}]
        seen = []

        def run(argv, env):
            seen.append((argv, env.get("ACPMUX_SOCKET")))
            return '{"callers": [{"client": "cmux-next", "requests": 12}]}'

        with mock.patch.object(idle_cpu, "lsof_sockets", lambda pid: ["/s/%d.sock" % pid]):
            got = idle_cpu.daemon_callers("/x.app", rows, {"HOME": "/h"}, minutes=3, run=run)
        # Only a daemon that woke: one of 0 wakes has nothing to name.
        self.assertEqual([g["pid"] for g in got], [20])
        self.assertEqual(got[0]["callers"], {"callers": [{"client": "cmux-next", "requests": 12}]})
        argv, socket = seen[0]
        self.assertEqual(socket, "/s/20.sock")
        self.assertEqual(argv[0], "/x.app/Contents/Resources/bin/acpmux")
        self.assertEqual(argv[1:], ["daemon", "stats", "--json", "--since", "4m", "--top", "30"])

    def test_an_unreadable_daemon_says_why(self):
        rows = [{"kind": "acpmux-daemon", "pid": 20, "wakeups_per_s": 0.9}]
        with mock.patch.object(idle_cpu, "lsof_sockets", lambda pid: []):
            got = idle_cpu.daemon_callers("/x.app", rows, {}, minutes=3, run=lambda a, e: "")
        self.assertIn("error", got[0])


if __name__ == "__main__":
    unittest.main()
