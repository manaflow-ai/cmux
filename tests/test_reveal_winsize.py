#!/usr/bin/env python3
"""scripts/measure/reveal-winsize.py judges a reveal by the sizes its probe logged: a bounce that returns to the size
the terminal had (54x208 -> 53x205 -> 54x208) is a failure however short, and a status row on any row but the last is
the stale row such a bounce leaves. Also runs scripts/measure/reveal-winsize-probe.py under a pty and checks it logs
a bounce its debounce never repaints for. No app."""

import fcntl, importlib.util, json, os, pty, signal, struct, sys, tempfile, termios, threading, time, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts/measure/reveal-winsize.py")
PROBE = os.path.join(ROOT, "scripts/measure/reveal-winsize-probe.py")


def load():
    spec = importlib.util.spec_from_file_location("reveal_winsize", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ev(kind, t, rows, cols):
    return {"ev": kind, "t": t, "rows": rows, "cols": cols}


class RevealWinsizeTests(unittest.TestCase):
    def setUp(self):
        self.m = load()

    def test_a_bounce_back_to_the_same_size_is_a_change(self):
        events = [ev("start", 1.0, 54, 208), ev("winsize", 2.000, 53, 205), ev("winsize", 2.0094, 54, 208)]
        changes = self.m.size_changes(events, since=1.5)
        self.assertEqual(len(changes), 1)
        self.assertEqual((changes[0]["rows"], changes[0]["cols"]), (53, 205))
        self.assertAlmostEqual(changes[0]["held_ms"], 9.4, places=1)

    def test_no_size_change_is_clean(self):
        events = [ev("start", 1.0, 54, 208), ev("redraw", 1.1, 54, 208)]
        self.assertEqual(self.m.size_changes(events, since=1.5), [])

    def test_sizes_before_the_baseline_do_not_count(self):
        events = [ev("start", 1.0, 30, 80), ev("winsize", 1.2, 54, 208)]
        self.assertEqual(self.m.size_changes(events, since=1.5), [])

    def test_a_status_row_above_the_last_row_is_stale(self):
        clean = "header\nbody\n status: auto mode on (shift+tab to cycle)  tick 3"
        stale = "header\n status: auto mode on (shift+tab to cycle)  tick 2\n status: auto mode on (shift+tab to cycle)  tick 3"
        self.assertEqual(self.m.stale_status_rows(clean), [])
        self.assertEqual(self.m.stale_status_rows(stale), [2])

    def test_the_probe_logs_a_bounce_and_does_not_repaint_for_it(self):
        with tempfile.TemporaryDirectory() as folder:
            log = os.path.join(folder, "probe.log")
            ready = os.path.join(folder, "ready")
            pid, fd = pty.fork()
            if pid == 0:
                fcntl.ioctl(sys.stdout.fileno(), termios.TIOCSWINSZ, struct.pack("HHHH", 54, 208, 0, 0))
                os.execv(sys.executable, [sys.executable, "-I", PROBE, log, "--ready", ready])

            def drain():
                while True:
                    try:
                        if not os.read(fd, 65536):
                            return
                    except OSError:
                        return

            threading.Thread(target=drain, daemon=True).start()
            try:
                deadline = time.monotonic() + 10
                while not os.path.exists(ready) and time.monotonic() < deadline:
                    time.sleep(0.02)  # sleep-ok: waiting for the probe's ready file
                self.assertTrue(os.path.exists(ready), "the probe did not start")
                fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 53, 205, 0, 0))
                time.sleep(0.01)  # sleep-ok: the bounce's hold, as the report measured (5-60 ms)
                fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 54, 208, 0, 0))
                time.sleep(0.4)  # sleep-ok: past the probe's debounce
            finally:
                os.kill(pid, signal.SIGTERM)
                os.waitpid(pid, 0)
            events = self.m.read_log(log)
            kinds = [e["ev"] for e in events]
            self.assertIn("sigwinch", kinds)
            self.assertTrue(any(e["ev"] == "winsize" and (e["rows"], e["cols"]) == (53, 205) for e in events), json.dumps(events))
            redraws = [e for e in events if e["ev"] == "redraw"]
            self.assertEqual(len(redraws), 1, f"the probe repainted for a bounce: {redraws}")


if __name__ == "__main__":
    unittest.main()
