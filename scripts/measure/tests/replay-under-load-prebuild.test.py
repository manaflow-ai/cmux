#!/usr/bin/env python3
"""replay-under-load.sh prebuilds the production Vite pane before starting CPU stressors, and
replay-under-load.bench.ts reuses CMUX_BENCH_PANE_DIR via sharedPaneDir() except for profile/trace/dom-floor."""
import pathlib

root = pathlib.Path(__file__).resolve().parents[3]
sh_lines = (root / "scripts/measure/replay-under-load.sh").read_text(encoding="utf-8").splitlines()
bench = (root / "webviews/bench/replay-under-load.bench.ts").read_text(encoding="utf-8")

def code_line_index(lines, needle):
    for i, line in enumerate(lines):
        s = line.lstrip()
        if s.startswith("#"):
            continue
        if needle in line:
            return i
    return -1

if __name__ == "__main__":
    prebuild_idx = code_line_index(sh_lines, "bench/support/prebuild.ts pane")
    stress_idx = code_line_index(sh_lines, "stress-ng --cpu")
    assert prebuild_idx != -1, "replay-under-load.sh must prebuild shared pane"
    assert stress_idx != -1 and prebuild_idx < stress_idx, "pane prebuild must run BEFORE stress-ng starts"
    assert code_line_index(sh_lines, "export CMUX_BENCH_PANE_DIR=") != -1
    assert code_line_index(sh_lines, "--painter)") != -1
    assert "sharedPaneDir({ variant: Boolean(PROFILE || TRACE) })" in bench
    print("ok")
