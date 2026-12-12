#!/usr/bin/env python3
"""cpu-duress.py's host load arms: each arm's argv, the spinners start at the arm's priority and end by pid, a bad
arm is refused, and cpu-duress.sh passes load_arms/load_per_core through (ask-1c94131fae)."""
import importlib.util
import os
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
spec = importlib.util.spec_from_file_location("cpu_duress", os.path.join(ROOT, "scripts/cmux-next/cpu-duress.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

assert mod.load_argv("none") is None
assert mod.load_argv("normal") == ["yes"]
assert mod.load_argv("nice10") == ["nice", "-n", "10", "yes"]
assert mod.load_argv("background") == ["taskpolicy", "-b", "yes"]
assert mod.load_arms("none,normal,nice10,background") == ["none", "normal", "nice10", "background"]
assert mod.load_arms("") == []
try:
    mod.load_arms("normal,turbo")
    raise AssertionError("turbo accepted")
except ValueError as error:
    assert "turbo" in str(error)
assert mod.start_load("none", 3) == []

base = os.getpriority(os.PRIO_PROCESS, 0)
for arm, want in (("normal", base), ("nice10", min(base + 10, 19))):
    spinners = mod.start_load(arm, 2)
    try:
        assert len(spinners) == 2
        for p in spinners:
            # `nice` execs `yes`, so the pid is the spinner's once it has started.
            for _ in range(50):
                if os.getpriority(os.PRIO_PROCESS, p.pid) == want:
                    break
                subprocess.run(["sleep", "0.05"])
            assert os.getpriority(os.PRIO_PROCESS, p.pid) == want, (arm, os.getpriority(os.PRIO_PROCESS, p.pid))
            assert p.poll() is None
    finally:
        mod.stop_load(spinners)
    assert all(p.returncode is not None for p in spinners)

refused = subprocess.run([sys.executable, os.path.join(ROOT, "scripts/cmux-next/cpu-duress.py"), "--out", "/dev/null",
                          "--claude", "/bin/true", "--load-arms", "turbo"], capture_output=True, text=True)
assert refused.returncode == 2 and "turbo" in refused.stderr, refused.stderr

sh = open(os.path.join(ROOT, "scripts/measure/cpu-duress.sh")).read()
assert "load_arms=* | load_per_core=*" in sh and '"--${name//_/-}"' in sh
bad = subprocess.run(["bash", os.path.join(ROOT, "scripts/measure/cpu-duress.sh"), "bogus=1"], capture_output=True,
                     text=True)
assert bad.returncode == 2 and "unknown argument bogus=1" in bad.stderr, bad.stderr
print("PASS cpu-duress-load-arms")
