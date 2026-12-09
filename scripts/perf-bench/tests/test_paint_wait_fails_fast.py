#!/usr/bin/env python3
"""xbench: a browser's paint wait that runs out once is not waited again that run. Run 46360356723 was stopped
by the build controller past its limit: Dia never painted its launch link or first tab, and each launch, round
and tab waited the whole 30 s again. Now the first miss is the measure, later waits of that kind (for that
browser only) are recorded unmeasured at once, and a browser that paints keeps being measured.
Run: python3 -I scripts/perf-bench/tests/test_paint_wait_fails_fast.py"""
import os, sys, types, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
_PROCS_STUB = None
try:
    import procs  # noqa: F401
except OSError:
    _PROCS_STUB = sys.modules["procs"] = types.ModuleType("procs")
try:
    import xbench  # noqa: E402
finally:
    if _PROCS_STUB is not None and sys.modules.get("procs") is _PROCS_STUB:
        del sys.modules["procs"]


class FakeServer:
    """A beacon server whose `fcp` comes only from the tabs in `paints`; it counts each wait and its limit."""

    def __init__(self, paints):
        self.paints = paints
        self.waits = []

    def wait(self, ev, tab_id=None, after=0, timeout=10):
        self.waits.append((tab_id, timeout))
        return {"t": after + 100} if tab_id in self.paints else None


def bare_run(server):
    run = xbench.Run.__new__(xbench.Run)  # no folders, helper or real server
    run.server = server
    run.never_painted = set()
    return run


class PaintWaitFailsFast(unittest.TestCase):
    def setUp(self):
        self._log = xbench.log
        xbench.log = lambda *_: None

    def tearDown(self):
        xbench.log = self._log

    def test_a_browser_that_never_paints_waits_once_per_kind(self):
        server = FakeServer(paints=set())
        run = bare_run(server)
        results = [run.paint_wait("dia", "launch-link", f"launch{i}", 30) for i in range(6)]
        self.assertEqual(results[0], (None, False), "the first wait is a real wait that missed")
        self.assertEqual(results[1:], [(None, True)] * 5, "later waits of that kind are skipped, not waited")
        self.assertEqual(len(server.waits), 1, "only one 30 s wait for six launches")

    def test_a_miss_skips_only_that_browser_and_that_kind(self):
        server = FakeServer(paints={"chrome-n1", "dia-n1"})
        run = bare_run(server)
        run.paint_wait("dia", "launch-link", "dia-l1", 30)
        painted, skipped = run.paint_wait("dia", "newtab-paint", "dia-n1", 15, after=5)
        self.assertEqual((painted, skipped), ({"t": 105}, False), "another kind of wait still measures")
        painted, skipped = run.paint_wait("chrome", "launch-link", "chrome-n1", 30)
        self.assertFalse(skipped, "another browser's wait of the same kind still measures")
        self.assertEqual(painted, {"t": 100})

    def test_a_browser_that_paints_is_measured_every_time(self):
        server = FakeServer(paints={f"t{i}" for i in range(4)})
        run = bare_run(server)
        for i in range(4):
            painted, skipped = run.paint_wait("cmux-chromium", "newtab-paint", f"t{i}", 15)
            self.assertFalse(skipped)
            self.assertIsNotNone(painted)
        self.assertEqual(len(server.waits), 4)
        self.assertEqual(run.never_painted, set())

    def test_every_paint_wait_in_the_bench_goes_through_paint_wait(self):
        # A new `server.wait("fcp", ...)` outside paint_wait would bring the per-launch 30 s waits back.
        source = open(os.path.join(HERE, "..", "xbench.py")).read()
        body = source.split("def paint_wait", 1)
        self.assertEqual(len(body), 2)
        others = source.replace(body[1].split("\n    def ", 1)[0], "")
        self.assertNotIn('server.wait("fcp"', others,
                         'a paint wait bypasses Run.paint_wait; route it there so a browser that never paints is '
                         'waited for once')


if __name__ == "__main__":
    unittest.main()
