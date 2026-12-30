#!/usr/bin/env python3
"""Vitest 4 multi-project logs prefix FAIL and console headers with project names."""
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import test_reds


class VitestProjectBadgeTests(unittest.TestCase):
    def test_failed_reads_piped_and_bare_project_badges(self):
        log = "\n".join([
            " FAIL  test/plain.test.ts > suite > plain",
            " FAIL  |workerd| test/a.test.ts > suite > piped workerd",
            " FAIL  |node| test/b.test.ts > suite > piped node",
            " FAIL   workerd  test/c.test.ts > suite > bare workerd",
            " FAIL   node  test/d.test.ts > suite > bare node",
            " Tests  5 failed (5)",
        ])
        found = test_reds.read(log)
        self.assertEqual(
            set(found.failed),
            {
                "test/plain.test.ts > suite > plain",
                "test/a.test.ts > suite > piped workerd",
                "test/b.test.ts > suite > piped node",
                "test/c.test.ts > suite > bare workerd",
                "test/d.test.ts > suite > bare node",
            },
        )
        self.assertEqual(found.crashes, [])

    def test_vitest_console_ignores_child_signal_under_project_badge(self):
        log = "\n".join([
            "stderr | |workerd| test/a.test.ts > suite > piped console",
            "{\"error\":\"claude exited on signal 9: \"}",
            "",
            "stdout | node test/b.test.ts > suite > bare console",
            "{\"error\":\"claude exited on signal 9: \"}",
            "",
            " FAIL   node  test/b.test.ts > suite > bare console",
            " Tests  1 failed (1)",
        ])
        found = test_reds.read(log)
        self.assertEqual(set(found.failed), {"test/b.test.ts > suite > bare console"})
        self.assertEqual(found.crashes, [])


if __name__ == "__main__":
    unittest.main()
