#!/usr/bin/env python3
"""scripts/cmux-next/build-web-bundles.sh runs only as many web bundle builders at once as the job's memory holds.

All five builders started at once. In a CI runner whose memory limit was 4 GiB the kernel killed the bundle build
(exit 137 after 232 s; the cgroup reached memory.max 33.9 million times) although each builder fits the limit alone.
scripts/cmux-next/web-builder-slots.py turns the job's cgroup memory.max into a builder count, and the script's
spawn() waits for the oldest builder before it starts one past that count.
"""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/cmux-next/web-builder-slots.py"
SCRIPT = ROOT / "scripts/cmux-next/build-web-bundles.sh"
GIB = 1 << 30

spec = importlib.util.spec_from_file_location("web_builder_slots", HELPER)
slots_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(slots_mod)


def cgroup_tree(root: Path, limits: dict[str, str]) -> None:
    """Writes memory.max files under ROOT: {"cmux.slice/ci.slice/runner.service": "4294967296", ...}."""
    for rel, value in limits.items():
        d = root / rel if rel else root
        d.mkdir(parents=True, exist_ok=True)
        (d / "memory.max").write_text(value + "\n")


class SlotMath(unittest.TestCase):
    def test_a_4_gib_runner_runs_one_builder_at_a_time(self):
        self.assertEqual(slots_mod.slots(5, 4 * GIB, 3.0, None), 1)
        # The old packing ran all five here: five builders need about 15 GiB, more than the limit holds.
        self.assertGreater(5 * 3 * GIB, 4 * GIB)

    def test_the_count_follows_the_limit_and_never_passes_the_builders(self):
        self.assertEqual(slots_mod.slots(5, 8 * GIB, 3.0, None), 2)
        self.assertEqual(slots_mod.slots(5, 64 * GIB, 3.0, None), 5)
        self.assertEqual(slots_mod.slots(5, None, 3.0, None), 5)  # no limit (macOS, a bare host): all at once
        self.assertEqual(slots_mod.slots(5, 1 * GIB, 3.0, None), 1)  # never zero
        self.assertEqual(slots_mod.slots(5, 64 * GIB, 3.0, 2), 2)  # CMUX_WEB_BUILDERS_MAX caps it

    def test_the_smallest_limit_on_the_path_wins(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cgroup_tree(root, {"cmux.slice": "81604378624", "cmux.slice/cmux-ci.slice": "max",
                               "cmux.slice/cmux-ci.slice/runner.service": "4294967296"})
            path = slots_mod.cgroup_path("0::/cmux.slice/cmux-ci.slice/runner.service\n")
            self.assertEqual(slots_mod.memory_limit(root, path), 4 * GIB)
            # The unit unlimited: its slice's limit holds it.
            (root / "cmux.slice/cmux-ci.slice/runner.service/memory.max").write_text("max\n")
            self.assertEqual(slots_mod.memory_limit(root, path), 81604378624)
        self.assertIsNone(slots_mod.cgroup_path(""))  # no cgroup v2 line (macOS)
        self.assertIsNone(slots_mod.memory_limit(Path("/nonexistent"), None))

    def test_the_helper_prints_the_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, CMUX_CGROUP_ROOT=tmp, CMUX_WEB_BUILDERS_MAX="3")
            out = subprocess.run(["python3", str(HELPER), "5"], env=env, capture_output=True, text=True, check=True)
            self.assertIn(out.stdout.strip(), {"1", "2", "3"})
            bad = subprocess.run(["python3", str(HELPER)], env=env, capture_output=True, text=True)
            self.assertEqual(bad.returncode, 2)


def spawn_code() -> str:
    """The script's own scheduling lines, from `RUNNING=""` through the end of spawn()."""
    text = SCRIPT.read_text()
    m = re.search(r'^RUNNING=""\n.*?^}\n', text, re.MULTILINE | re.DOTALL)
    assert m, "build-web-bundles.sh lost its RUNNING list or spawn()"
    return m.group(0)


class SpawnThrottle(unittest.TestCase):
    def run_builders(self, slots: int) -> int:
        """Runs five stub builders through the script's spawn() with SLOTS=slots; returns the most at once."""
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "builder.sh"
            stub.write_text('#!/bin/bash\nd="$1"\nmkdir "$d/run.$$"\n'
                            'n=$(ls -d "$d"/run.* | wc -l); echo "$n" >> "$d/seen"\n'
                            'sleep 0.3\nrmdir "$d/run.$$"\n')
            stub.chmod(0o755)
            program = "\n".join([
                "set -euo pipefail",
                f'LOGS="{tmp}/logs"; mkdir -p "$LOGS"',
                "now() { perl -MTime::HiRes=time -e 'printf \"%.1f\", time'; }",
                'BUILDERS=""',
                f"SLOTS={slots}",
                spawn_code(),
                *[f'spawn b{i} "{stub}" "{tmp}"' for i in range(5)],
                'for entry in $BUILDERS; do wait "${entry#*:}" || true; done',
                f'test "$(ls "$LOGS"/*.done | wc -l)" -eq 5',
                f'grep -h . "$LOGS"/*.done | cut -d" " -f1 | sort -u | tr -d "\\n" | grep -qx 0',
            ])
            subprocess.run(["bash", "-c", program], check=True, timeout=60)
            return max(int(x) for x in (Path(tmp) / "seen").read_text().split())

    def test_spawn_never_runs_more_than_the_slots(self):
        self.assertEqual(self.run_builders(1), 1)
        self.assertLessEqual(self.run_builders(2), 2)

    def test_the_old_packing_ran_all_five_at_once(self):
        # SLOTS=5 is what a host with no memory limit gets: every builder at once, as before this change.
        self.assertEqual(self.run_builders(5), 5)

    def test_the_script_asks_the_helper_for_its_slots(self):
        text = SCRIPT.read_text()
        self.assertIn('scripts/cmux-next/web-builder-slots.py" 5', text)
        self.assertLess(text.index("SLOTS="), text.index("spawn agent-pane"))


if __name__ == "__main__":
    unittest.main()
