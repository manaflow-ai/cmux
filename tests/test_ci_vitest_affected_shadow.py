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

    def test_transitive_workspace_cycle_and_unrelated_test(self):
        t = self.tree()
        x = "backend/apps/api/test/x.test.ts"
        t.files["backend/packages/own/package.json"] = '{"name":"@cmux/own","dependencies":{"@cmux/mid":"workspace:*"}}'
        t.files["backend/packages/mid/package.json"] = '{"name":"@cmux/mid","optionalDependencies":{"@cmux/leaf":"workspace:*"}}'
        t.files["backend/packages/leaf/package.json"] = '{"name":"@cmux/leaf","peerDependencies":{"@cmux/own":"workspace:*"}}'
        leaf = "backend/packages/leaf/src/schema.ts"
        t.files[leaf] = "export const schema = 1"
        self.assertEqual(v.select(t, [leaf])["selected"], [x])

    def test_worker_loads_project_workspace_dependencies(self):
        t = self.tree()
        x = "backend/apps/api/test/x.test.ts"
        t.files[x] = 'import {SELF} from "cloudflare:test"'
        t.files["backend/apps/api/package.json"] = '{"name":"@cmux/api","dependencies":{"@cmux/own":"workspace:*"}}'
        self.assertEqual(v.select(t, ["backend/packages/own/src/a.ts"])["selected"], [x])

    def test_workspace_alias_and_local_path(self):
        t = self.tree()
        x = "backend/apps/api/test/x.test.ts"
        t.files["backend/packages/own/package.json"] = '{"name":"@cmux/own","dependencies":{"alias":"workspace:@cmux/mid@*"}}'
        t.files["backend/packages/mid/package.json"] = '{"name":"@cmux/mid","dependencies":{"leaf":"file:../leaf"}}'
        t.files["backend/packages/leaf/package.json"] = '{"name":"@cmux/leaf"}'
        leaf = "backend/packages/leaf/src/schema.ts"
        t.files[leaf] = "export const schema = 1"
        self.assertEqual(v.select(t, [leaf])["selected"], [x])

    def test_deleted_import_retains_base_edge(self):
        base, head = self.tree(), self.tree()
        y = "backend/apps/api/test/y.test.ts"
        helper = "backend/apps/api/test/h.ts"
        del head.files[helper]
        self.assertEqual(v.select(head, [helper])["selected"], [])
        plan = v.select_pair(base, head, [helper])
        self.assertEqual(plan["selected"], [y])
        self.assertEqual(plan["base_only"], [y])
        self.assertIn("merge-base:", plan["why"][y])
        del head.files[y]
        self.assertEqual(v.select_pair(base, head, [helper, y])["selected"], [])

    def test_removed_workspace_dependency_retains_base_edge(self):
        base, head = self.tree(), self.tree()
        x = "backend/apps/api/test/x.test.ts"
        manifest = "backend/packages/own/package.json"
        leaf_manifest = "backend/packages/leaf/package.json"
        leaf = "backend/packages/leaf/src/schema.ts"
        base.files[manifest] = '{"name":"@cmux/own","dependencies":{"@cmux/leaf":"workspace:*"}}'
        base.files[leaf_manifest] = head.files[leaf_manifest] = '{"name":"@cmux/leaf"}'
        base.files[leaf] = head.files[leaf] = "export const schema = 1"
        self.assertEqual(v.select(head, [leaf])["selected"], [])
        self.assertEqual(v.select_pair(base, head, [leaf])["selected"], [x])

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
