"""A workflow must not ask for a runner label no pool or controller serves.

cmux-owned-build-x64 and cmux-owned-build-x64-64vcpu were named by cmux-tui-artifacts.yml's linux_fat_runner while no
pool carried them: 31 jobs queued 215 min with no runner (2026-12-11). The owned fat leg takes the JIT highmem label,
the one cmux-machine-channel.yml already uses.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEAD = re.compile(r"cmux-owned-build-x64(?:-64vcpu)?\b")


class NoDeadFatLabels(unittest.TestCase):
    def test_no_workflow_asks_for_a_dead_label(self) -> None:
        asking = [p.name for p in sorted((ROOT / ".github").rglob("*.y*ml")) if DEAD.search(p.read_text())]
        self.assertEqual(asking, [], "these workflows name a label no pool serves; use cmux-need-build-highmem")


if __name__ == "__main__":
    unittest.main()
