#!/usr/bin/env python3
"""idle_cpu.py names who asks each idle acpmux daemon for what (`_acpmux/callers` on the daemon's own
socket). Both daemons of an idle app woke in a burst every
30 s (cmux20-bench, 2026-12-01, 5 s windows: 11-14 wakes in each 6th window, 1-4 between), and the
isolated daemon idle test has no such timer: a client asks, and only the daemon's caller table names it.
Run: python3 -I scripts/cmux-next/tests/test_idle_cpu_daemon_callers.py (not a CI job)."""
import ctypes, json, os, sys, unittest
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

    def test_a_renamed_socket_is_looked_for_as_the_homes_acpmux_sock(self):
        # lsof keeps the name the daemon bound before its rename into place.
        self.assertEqual(idle_cpu.socket_candidates(["/h/.acpmux/builds/b/.bea0e0/s", "/h/.acpmux/builds/b/.bea0e0/s",
                                                     "/h/.acpmux/builds/b/acpmux.mcp.sock"]),
                         ["/h/.acpmux/builds/b/acpmux.sock", "/h/.acpmux/builds/b/.bea0e0/acpmux.sock",
                          "/h/.acpmux/builds/b/.bea0e0/s", "/h/.acpmux/builds/acpmux.sock",
                          "/h/.acpmux/builds/b/acpmux.mcp.sock"])

    def test_each_daemon_is_read_at_its_socket(self):
        rows = [{"kind": "acpmux-daemon", "pid": 20, "wakeups_per_s": 0.9},
                {"kind": "acpmux-daemon", "pid": 21, "wakeups_per_s": 0.0},
                {"kind": "app", "pid": 10, "wakeups_per_s": 2.0}]
        seen = []

        def ask(path, method, params):
            seen.append((path, method, params))
            return {"callers": [{"client": "cmux-next", "requests": 12}]}

        with mock.patch.object(idle_cpu, "lsof_sockets", lambda pid: ["/s/%d.sock" % pid]):
            got = idle_cpu.daemon_callers(rows, minutes=3, ask=ask)
        # Only a daemon that woke: one of 0 wakes has nothing to name.
        self.assertEqual([g["pid"] for g in got], [20])
        self.assertEqual(got[0]["callers"], {"callers": [{"client": "cmux-next", "requests": 12}]})
        self.assertEqual(seen[0], ("/acpmux.sock", "_acpmux/callers", {"sinceSecs": 240, "top": 30, "by": "requests"}))

    def test_a_socket_that_fails_tries_the_next_and_says_why(self):
        rows = [{"kind": "acpmux-daemon", "pid": 20, "wakeups_per_s": 0.9}]
        answers = {"/a": {"error": "denied"}, "/b": {"callers": []}, "/acpmux.sock": {"error": "absent"}}
        with mock.patch.object(idle_cpu, "lsof_sockets", lambda pid: ["/a", "/b"]):
            got = idle_cpu.daemon_callers(rows, minutes=3, ask=lambda p, m, q: answers[p])
        self.assertEqual(got[0]["socket"], "/b")
        with mock.patch.object(idle_cpu, "lsof_sockets", lambda pid: ["/a"]):
            got = idle_cpu.daemon_callers(rows, minutes=3, ask=lambda p, m, q: answers[p])
        self.assertEqual(got[0]["error"], {"sockets": ["/acpmux.sock", "/a"], "errors": ["absent", "denied"]})

    def test_a_reply_is_read_off_the_socket(self):
        import socket, tempfile, threading
        path = os.path.join(tempfile.mkdtemp(), "d.sock")
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)

        def serve():
            conn, _ = server.accept()
            request = json.loads(conn.makefile().readline())
            conn.sendall(b'{"jsonrpc":"2.0","method":"note"}\n' +
                         json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": {"m": request["method"]}}).encode() + b"\n")
            conn.close()
        threading.Thread(target=serve, daemon=True).start()
        self.assertEqual(idle_cpu.ask_socket(path, "_acpmux/callers", {}), {"m": "_acpmux/callers"})
        server.close()


class IdleReasks(unittest.TestCase):
    """An idle app's client that reconnects or rereads on a timer fails the run (Leo, 2026-12-01: "but the
    rendering shouldn't affect them"): hidden chat pages reconnected every few seconds while their chats waited."""

    CALLERS = [{"pid": 20, "callers": {"callers": [
        {"client": "cmux-react-agent-pane", "origin": "app", "methods": [
            {"method": "_acpmux/events", "perMinute": 99.5}, {"method": "_acpmux/permission_groups", "perMinute": 3.2}]},
        {"client": "cmux-next-person", "origin": "local", "methods": [
            {"method": "initialize", "perMinute": 25.0}, {"method": "_acpmux/person_enroll", "perMinute": 12.5}]},
        {"client": "cmux-tui-project-chats", "origin": "local", "methods": [
            {"method": "_acpmux/chat_projects", "perMinute": 0.5}]},
        {"client": "quiet", "origin": "local", "methods": [{"method": "initialize", "perMinute": 1.0}]},
    ]}}]

    def test_reconnects_and_rereads_above_the_budget_are_named_busiest_first(self):
        got = idle_cpu.idle_reasks(self.CALLERS)
        self.assertEqual([(r["client"], r["method"]) for r in got], [
            ("cmux-react-agent-pane", "_acpmux/events"), ("cmux-next-person", "initialize"),
            ("cmux-next-person", "_acpmux/person_enroll")])
        self.assertEqual(got[0], {"pid": 20, "client": "cmux-react-agent-pane", "origin": "app",
                                  "method": "_acpmux/events", "per_minute": 99.5})

    def test_once_a_minute_and_other_methods_pass(self):
        quiet = [{"pid": 20, "callers": {"callers": [{"client": "quiet", "methods": [
            {"method": "initialize", "perMinute": 1.0}, {"method": "_acpmux/permission_groups", "perMinute": 30}]}]}}]
        self.assertEqual(idle_cpu.idle_reasks(quiet), [])
        self.assertEqual(idle_cpu.idle_reasks([{"pid": 20, "error": {"sockets": []}}]), [])

    def test_the_budget_is_the_flag(self):
        self.assertEqual(len(idle_cpu.idle_reasks(self.CALLERS, budget=50)), 1)


if __name__ == "__main__":
    unittest.main()
