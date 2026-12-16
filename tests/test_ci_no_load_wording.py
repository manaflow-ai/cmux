#!/usr/bin/env python3
"""Detector for cmuxterm-hq handbook patterns "single load number" and "load average read as busy cores"
(docs/handbook/single-load-number.md, load-average-read-as-busy-cores.md).

Leo, 2026-12-16: ""load " is meaningless we cant keep doing load"

A load average counts runnable threads, I/O waits and VM vCPU threads, not CPU in use, and says nothing of RAM,
swap or disk. A script that decides on a host's resources reads CPU % busy (/proc/stat, `top`), RAM unused, swap
used and disk free. Two ratchets over scripts/ and .github/:
- READERS: a file outside LEGACY that reads a load average (os.getloadavg, /proc/loadavg, vm.loadavg, uptime's
  "load average") fails; a file in LEGACY that no longer reads one must leave LEGACY, so the list cannot go stale.
- WORDING: a Python string a person reads (not a docstring or comment) under scripts/ that states a load figure
  ("load 120", "load1", "per core", "loadavg", "5-min load") fails past its file's WORDING_LEGACY count. A count only
  goes down: a file that says less must lower its entry.
A line marked "load-info: why" is exempt (a procfs field that is not a load average).
The same LOAD_WORDING regex as cmuxterm-hq tools/fleet-reconcilers/test_no_load_wording.py and cmux-infra
tools/test_single_load_number.py.
"""
from __future__ import annotations

import ast
import functools
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCOPE = ("scripts", ".github")
READS = re.compile(r"getloadavg|/proc/loadavg|vm\.loadavg|(^|[^A-Za-z_])loadavg|load averages?:")
LOAD_WORDING = re.compile(r"(?i)\bload(?:avg|_avg)\b|\bload average|\bload1\b|\b(?:1|5|15)[- ]min(?:ute)? load\b"
                          r"|\bload\s*(?:\{|\d|per\b|cap\b|over\b)|\bper core\b")
LEGACY: set = {
    "scripts/bench/tailnet-four-way-e2e.sh",
    "scripts/bench/tailnet-race-netlab.sh",
    "scripts/ci/acpmux_soak.py",
    "scripts/ci/fresh_home_launch_smoke.py",
    "scripts/ci/launch_budget_gate.py",
    "scripts/ci/launch_tti_check.py",
    "scripts/ci/startup_paths.py",
    "scripts/ci/tui-tree-minutes-bench.py",
    "scripts/cloud_start_bench.py",
    "scripts/cmux-next/acpmux-overhead-bench.py",
    "scripts/cmux-next/austins-day/driver.py",
    "scripts/cmux-next/bench-pages.py",
    "scripts/cmux-next/bench-settings-open.py",
    "scripts/cmux-next/bench-settings.py",
    "scripts/cmux-next/bench-stalls.py",
    "scripts/cmux-next/bench-startup.py",
    "scripts/cmux-next/bench_cli_storm.py",
    "scripts/cmux-next/chat-open-bench.py",
    "scripts/cmux-next/cli-storm-session.py",
    "scripts/cmux-next/cloud-journey.test.ts",
    "scripts/cmux-next/cloud-journey.ts",
    "scripts/cmux-next/cloud-scenarios.ts",
    "scripts/cmux-next/cpu-duress.py",
    "scripts/cmux-next/daemon-swap-check.py",
    "scripts/cmux-next/degenerate-lab/lab.py",
    "scripts/cmux-next/devtools-calls-bench.py",
    "scripts/cmux-next/every-action-sweep.py",
    "scripts/cmux-next/hung-renderer-bench.py",
    "scripts/cmux-next/idle-budget.py",
    "scripts/cmux-next/large_session_summary.py",
    "scripts/cmux-next/loop.py",
    "scripts/cmux-next/prepush-gate.py",
    "scripts/cmux-next/resize-frames-live.py",
    "scripts/cmux-next/right-pane-open-bench.py",
    "scripts/cmux-next/rivals-bench.py",
    "scripts/cmux-next/sidebar-churn-typing.py",
    "scripts/cmux-next/sidebar-rows-perf-release.py",
    "scripts/cmux-next/sidebar-stress-bench.py",
    "scripts/cmux-next/stress-bench.py",
    "scripts/cmux-next/trace.py",
    "scripts/cmux-next/typing-frame-bench.py",
    "scripts/measure/acpmux-overhead.sh",
    "scripts/measure/acpmux-reload-profile.sh",
    "scripts/measure/autocloud-repo-ready.sh",
    "scripts/measure/background-ready.swift",
    "scripts/measure/browser-use-perf.sh",
    "scripts/measure/chat-search-linux.sh",
    "scripts/measure/chats-felt-nightly.sh",
    "scripts/measure/checkout-startup.py",
    "scripts/measure/chief-import.sh",
    "scripts/measure/claude-vs-acpmux.py",
    "scripts/measure/codex-pool.py",
    "scripts/measure/drag-lag.py",
    "scripts/measure/files-finder-bench.sh",
    "scripts/measure/fleet-speed.sh",
    "scripts/measure/git-cache-bench.sh",
    "scripts/measure/git-carry-ready.sh",
    "scripts/measure/gui-user-per-job.sh",
    "scripts/measure/hello-appkit-floor.sh",
    "scripts/measure/host-line-shift-duress.sh",
    "scripts/measure/idle-energy-compare.py",
    "scripts/measure/infinite-items.py",
    "scripts/measure/interaction-latency-linux.sh",
    "scripts/measure/ios-network-conditions.sh",
    "scripts/measure/launch-capture-probe.sh",
    "scripts/measure/launch-premain.sh",
    "scripts/measure/launch-ready-preflight.sh",
    "scripts/measure/launch-ready.sh",
    "scripts/measure/launch-tti.sh",
    "scripts/measure/linux-encode-floor.sh",
    "scripts/measure/mac-screen-120fps.sh",
    "scripts/measure/mac-screen-phone-bytes.sh",
    "scripts/measure/mcp-fanout.py",
    "scripts/measure/mcp-fanout.sh",
    "scripts/measure/mobile-bandwidth-steps.sh",
    "scripts/measure/mobile-bench-mac-capture.sh",
    "scripts/measure/nightly-fresh-launch.py",
    "scripts/measure/peer-cost.py",
    "scripts/measure/post-update-hitches.sh",
    "scripts/measure/relaunch-restore.sh",
    "scripts/measure/replay-under-load.sh",
    "scripts/measure/rust-compile-profile.sh",
    "scripts/measure/rust-crate-passes.sh",
    "scripts/measure/rust-test-bench.sh",
    "scripts/measure/tab-switch.sh",
    "scripts/measure/terminal-resize-atomic.py",
    "scripts/measure/transport-pair-matrix.sh",
    "scripts/measure/tui-idle-ram.sh",
    "scripts/measure/ui-edit-rebuild.py",
    "scripts/measure/window-resize-feel.py",
    "scripts/perf-bench/busy_holder.py",
    "scripts/perf-bench/chrome_parity.py",
    "scripts/perf-bench/parity_chrome_cdp.py",
    "scripts/perf-bench/procs.py",
    "scripts/perf-bench/session_real.py",
}
WORDING_LEGACY: dict = {  # {path: load figures its strings still state}; each only goes down
    "scripts/ci/launch_budget_gate.py": 3,
    "scripts/ci/launch_tti_check.py": 3,
    "scripts/ci/nightly_next_signer_pick.py": 2,
    "scripts/ci/startup_paths.py": 2,
    "scripts/ci/transcript_replay_report.py": 5,
    "scripts/cloud_start_bench.py": 3,
    "scripts/cmux-next/acpmux-overhead-bench.py": 5,
    "scripts/cmux-next/austins-day/driver.py": 2,
    "scripts/cmux-next/austins-day/selftest.py": 1,
    "scripts/cmux-next/austins-day/summarize.py": 4,
    "scripts/cmux-next/bench-pages.py": 1,
    "scripts/cmux-next/bench-settings-open.py": 1,
    "scripts/cmux-next/bench-settings.py": 1,
    "scripts/cmux-next/bench-stalls.py": 4,
    "scripts/cmux-next/bench-startup.py": 2,
    "scripts/cmux-next/bench_power.py": 1,
    "scripts/cmux-next/bench_relaunch_reconnect.py": 1,
    "scripts/cmux-next/browser-chrome-shortcuts-e2e.py": 1,
    "scripts/cmux-next/chat-open-bench.py": 4,
    "scripts/cmux-next/check_app_ffi_ops.py": 1,
    "scripts/cmux-next/cpu-duress.py": 1,
    "scripts/cmux-next/daemon-swap-check.py": 1,
    "scripts/cmux-next/devtools-calls-bench.py": 7,
    "scripts/cmux-next/large_session_summary.py": 5,
    "scripts/cmux-next/loop.py": 3,
    "scripts/cmux-next/prepush-gate.py": 2,
    "scripts/cmux-next/right-pane-open-bench.py": 5,
    "scripts/cmux-next/rivals-bench.py": 1,
    "scripts/cmux-next/sidebar-churn-typing.py": 1,
    "scripts/cmux-next/sidebar-stress-bench.py": 1,
    "scripts/cmux-next/tab_switch_frames.py": 3,
    "scripts/cmux-next/tab_switch_gate.py": 1,
    "scripts/cmux-next/trace.py": 1,
    "scripts/cmux-next/typing-frame-bench.py": 2,
    "scripts/cmux_release.py": 1,
    "scripts/measure/drag-lag.py": 1,
    "scripts/measure/ext-rows-chat-widget.py": 1,
    "scripts/measure/idle-energy-compare.py": 3,
    "scripts/measure/infinite-items.py": 1,
    "scripts/measure/linux-binary-zstd.py": 1,
    "scripts/measure/nightly-fresh-launch.py": 1,
    "scripts/measure/peer-cost.py": 1,
    "scripts/measure/rust-dev-loop.py": 3,
    "scripts/measure/terminal-resize-atomic.py": 3,
    "scripts/merge-pbxproj.py": 1,
    "scripts/perf-bench/budget.py": 1,
    "scripts/perf-bench/busy_holder.py": 12,
    "scripts/perf-bench/chrome_parity.py": 11,
    "scripts/perf-bench/parity_appclock.py": 10,
    "scripts/perf-bench/parity_chrome_cdp.py": 12,
    "scripts/perf-bench/session_real.py": 1,
    "scripts/perf-bench/xbench.py": 2,
    "scripts/report-feature-flag-review-lead-time.py": 1,
}


def _is_test(path: str) -> bool:
    return Path(path).name.startswith("test_") or "/tests/" in path


@functools.lru_cache(maxsize=1)
def readers() -> frozenset:
    rows = subprocess.run(["git", "grep", "-nIE", READS.pattern, "--", *SCOPE], cwd=ROOT,
                          capture_output=True, text=True).stdout.splitlines()
    return frozenset(r.split(":", 1)[0] for r in rows if "load-info" not in r and not _is_test(r.split(":", 1)[0]))


def strings(src: str):
    """Every string literal a person reads in SRC: f-strings whole ({x} for each field), never docstrings."""
    tree = ast.parse(src)
    skip = set()
    for n in ast.walk(tree):
        if isinstance(n, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.body \
                and isinstance(n.body[0], ast.Expr) and isinstance(n.body[0].value, ast.Constant):
            skip.add(id(n.body[0].value))
        if isinstance(n, ast.JoinedStr):
            skip.update(id(v) for v in n.values)
    lines = src.splitlines()
    for n in ast.walk(tree):
        if isinstance(n, ast.JoinedStr):
            s = "".join(v.value if isinstance(v, ast.Constant) else "{x}" for v in n.values)
        elif isinstance(n, ast.Constant) and isinstance(n.value, str) and id(n) not in skip:
            s = n.value
        else:
            continue
        if "load-info" not in lines[n.lineno - 1]:
            yield s


@functools.lru_cache(maxsize=1)
def wording() -> tuple:
    """((path, count of load figures its strings state), ...) over scripts/ Python, tests left out."""
    paths = subprocess.run(["git", "ls-files", "--", "scripts/**/*.py", "scripts/*.py"], cwd=ROOT,
                           capture_output=True, text=True).stdout.split()
    out = {}
    for path in paths:
        if _is_test(path):
            continue
        try:
            n = sum(len(LOAD_WORDING.findall(s)) for s in strings((ROOT / path).read_text(encoding="utf-8")))
        except (OSError, SyntaxError, UnicodeDecodeError, ValueError):
            continue
        if n:
            out[path] = n
    return tuple(sorted(out.items()))


class NoLoadReaders(unittest.TestCase):
    def test_no_new_script_decides_on_a_load_average(self):
        new = sorted(readers() - LEGACY)
        self.assertEqual(new, [], "read CPU %% busy (/proc/stat, `top -l 2`), RAM unused, swap used and disk free, "
                                  "never a load average: %s" % new)

    def test_legacy_readers_leave_the_list_once_converted(self):
        gone = sorted(LEGACY - readers())
        self.assertEqual(gone, [], "these no longer read a load average; take them out of LEGACY: %s" % gone)


class NoLoadWording(unittest.TestCase):
    def test_no_file_states_more_load_figures_than_before(self):
        now = dict(wording())
        grew = {p: (n, WORDING_LEGACY.get(p, 0)) for p, n in now.items() if n > WORDING_LEGACY.get(p, 0)}
        self.assertEqual(grew, {}, "state CPU %% idle, RAM GB unused, swap GB used, disk GB free, never a load "
                                   "figure ({path: (now, allowed)}): %s" % grew)

    def test_the_legacy_counts_only_go_down(self):
        now = dict(wording())
        stale = {p: (now.get(p, 0), n) for p, n in WORDING_LEGACY.items() if now.get(p, 0) < n}
        self.assertEqual(stale, {}, "lower these WORDING_LEGACY entries to what the file states now: %s" % stale)

    def test_the_detector_reads_what_a_person_reads(self):
        src = 'def f(x):\n    """load 9 in a docstring is fine"""\n    return f"load {x}/core", "CPU 9% idle"\n'
        self.assertEqual([s for s in strings(src) if LOAD_WORDING.search(s)], ["load {x}/core"])
        self.assertTrue(READS.search("x = os.getloadavg()[0]"))
        self.assertFalse(READS.search("payload_avg = 1"))


if __name__ == "__main__":
    unittest.main()
