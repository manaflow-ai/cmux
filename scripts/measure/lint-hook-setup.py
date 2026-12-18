#!/usr/bin/env python3
"""Where tests/test_web_lint_prepush.py spends its time: each class's setUp total against the whole run.

Run from the repo root: taskset -c 0 python3 scripts/measure/lint-hook-setup.py (one CPU, as the CI pool gives the
web-lint-hook-tests step under contention). cmux-ci test --route fleet -- taskset -c 0 python3 scripts/measure/lint-hook-setup.py
"""
import sys, time, unittest, collections
sys.path.insert(0, "tests")
import test_web_lint_prepush as m
spent = collections.Counter(); count = collections.Counter()
for name in dir(m):
    cls = getattr(m, name)
    if isinstance(cls, type) and issubclass(cls, unittest.TestCase) and "setUp" in cls.__dict__:
        orig = cls.__dict__["setUp"]
        def wrap(self, _orig=orig, _n=name):
            t = time.monotonic(); _orig(self); spent[_n] += time.monotonic() - t; count[_n] += 1
        cls.setUp = wrap
t = time.monotonic()
r = unittest.TextTestRunner(verbosity=0).run(unittest.defaultTestLoader.loadTestsFromModule(m))
total = time.monotonic() - t
print(f"TOTAL {total:.1f}s tests={r.testsRun}")
for n in spent: print(f"SETUP {n}: {spent[n]:.1f}s over {count[n]} tests ({spent[n]/count[n]:.2f}s each)")
