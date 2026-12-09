import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import vitest_affected_shadow as v  # noqa: E402


class Fake:
    def __init__(self, files):
        self.files = files
        self.dirs = set()

    def text(self, p):
        return self.files[p]


class VitestAffectedShadow(unittest.TestCase):
    def tree(self):
        return Fake({
            "backend/apps/api/package.json": '{"name":"@cmux/api"}',
            "backend/packages/own/package.json": '{"name":"@cmux/own"}',
            "backend/packages/own/src/a.ts": "export const a = 1",
            "backend/apps/api/src/w.ts": "export const w = 1",
            "backend/apps/api/test/x.test.ts": 'import {a} from "@cmux/own"\nimport {SELF} from "cloudflare:test"',
            "backend/apps/api/test/y.test.ts": 'import {h} from "./h"',
            "backend/apps/api/test/h.ts": "export const h = 1",
        })

    def test_selection(self):
        t = self.tree()
        x, y = "backend/apps/api/test/x.test.ts", "backend/apps/api/test/y.test.ts"
        self.assertEqual(v.select(t, ["backend/packages/own/src/a.ts"])["selected"], [x])
        self.assertEqual(v.select(t, ["backend/apps/api/src/w.ts"])["selected"], [x])
        self.assertEqual(v.select(t, ["backend/apps/api/test/h.ts"])["selected"], [y])
        self.assertEqual(v.select(t, ["README.md"])["selected"], [])
        self.assertEqual(len(v.select(t, ["backend/apps/api/package.json"])["selected"]), 2)

    def test_report_names_misses(self):
        x, y = "backend/apps/api/test/x.test.ts", "backend/apps/api/test/y.test.ts"
        plan = {"changed": ["a"], "total": 2, "all": [x, y], "selected": [x], "why": {x: "r"}}
        failed = v.failed_from_logs(" FAIL  test/y.test.ts > case\n", plan["all"])
        self.assertEqual(failed, [y])
        out = v.report(plan, failed, True)
        self.assertIn("1 of 2", out)
        self.assertIn("| failed and not selected (misses) | 1 |", out)
        self.assertIn(f"`{y}`", out)


if __name__ == "__main__":
    unittest.main()
