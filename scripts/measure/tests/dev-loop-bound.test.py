#!/usr/bin/env python3
"""The dev-loop bound judge accepts the newly added Debug Swift edit loop.

No fleet or Xcode build is needed. The fixtures are the JSON contracts emitted by the four existing loops and
debug_link.sh. Run with ``python3 -I scripts/measure/tests/dev-loop-bound.test.py``.
"""
import json
import os
import subprocess
import sys
import tempfile


ROOT = os.path.normpath(os.path.join(os.path.dirname(__file__), "../../.."))
BOUND = os.path.join(ROOT, "scripts", "measure", "dev-loop", "bound.py")
LOOPS = "web_swap,daemon_restart,swift_inject,startup_loop,debug_link"


def write_fixture(out):
    for name in LOOPS.split(",")[:-1]:
        with open(os.path.join(out, name + ".json"), "w") as f:
            json.dump({
                "rounds": [{"end_to_end_ms": 200, "stages_ms": {"edit": 200}}],
                "floors_ms": {"edit": [100]},
                "graph": {"edit": []},
                "error": None,
            }, f)
    with open(os.path.join(out, "debug_link.json"), "w") as f:
        json.dump({"error": None, "rounds_per_arm": 1,
                   "arms": {"base": {"edit_wall_p50_s": 12.5, "edit_categories_p50_s": {"SwiftCompile": 4.0}}}}, f)


def main():
    with tempfile.TemporaryDirectory(prefix="dev-loop-bound-") as out:
        write_fixture(out)
        proc = subprocess.run([sys.executable, "-I", BOUND, out, "--loops", LOOPS],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            raise AssertionError(proc.stdout + proc.stderr)
        report = json.load(open(os.path.join(out, "report.json")))
        assert report["complete"] is True, report
        assert report["loops"]["debug_link"]["measured"] is True, report
        assert "DLC-DEBUG-LINK" in proc.stdout, proc.stdout
        assert "DLC-WORST-RATIO 2.0" in proc.stdout, proc.stdout


if __name__ == "__main__":
    main()
