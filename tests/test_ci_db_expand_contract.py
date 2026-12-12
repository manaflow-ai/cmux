#!/usr/bin/env python3
"""db_expand_contract.py over a scratch repository: each contract-with-code change it must fail, and what it lets
through.

python3 -m unittest tests/test_ci_db_expand_contract.py
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/db_expand_contract.py"
sys.path.insert(0, str(SCRIPT.parent))
import db_expand_contract as ec  # noqa: E402

WEB = "web/db/migrations/{}/migration.sql"
VM = "workers/cmux-vm/migrations/{}.sql"
API = {
    "paths": {"/vms": {"get": {"operationId": "list"}, "post": {"operationId": "create"}},
              "/old": {"get": {"operationId": "old", "deprecated": True}}},
    "components": {"schemas": {"Vm": {"properties": {"id": {}, "name": {}, "legacy": {"deprecated": True}}}}},
}


class ExpandContract(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.old_repo = ec.REPO
        ec.REPO = self.root
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        self.git("config", "core.hooksPath", "/dev/null")  # a developer's global hooks would run on every commit
        self.git("config", "commit.gpgsign", "false")
        self.write(WEB.format("0001_init"), 'CREATE TABLE "vms" ("id" text PRIMARY KEY, "name" text);\n')
        self.write(VM.format("0001_init"), "CREATE TABLE cmux_vm.r (id text);\nALTER TABLE cmux_vm.x DROP COLUMN y;\n")
        self.write("workers/cmux-vm/openapi.json", json.dumps(API))
        self.write("web/app/page.ts", "export const a = 1\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        ec.write_baseline("HEAD")
        self.git("add", "-A")
        self.git("commit", "-qm", "baseline")
        self.base = self.git("rev-parse", "HEAD").strip()

    def tearDown(self) -> None:
        ec.REPO = self.old_repo
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout

    def write(self, path: str, text: str) -> None:
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def judge(self) -> list[str]:
        self.git("add", "-A")
        self.git("commit", "-qm", "change", "--allow-empty")
        return ec.check(self.base, "HEAD")

    def test_baseline_records_existing_contract(self) -> None:
        self.assertIn(VM.format("0001_init") + "\t1", (self.root / ec.BASELINE).read_text())

    def test_new_migration_needs_phase(self) -> None:
        self.write(WEB.format("0002_add"), 'ALTER TABLE "vms" ADD COLUMN "x" text;\n')
        errs = self.judge()
        self.assertEqual(len(errs), 1)
        self.assertIn("declare", errs[0])

    def test_expand_additions_pass(self) -> None:
        self.write(WEB.format("0002_add"), "-- phase: expand\n"
                   'ALTER TABLE "vms" ADD COLUMN "x" text DEFAULT \'a\' NOT NULL;\n'
                   'CREATE TABLE "t" ("id" text);\nALTER TABLE "t" ALTER COLUMN "id" SET NOT NULL;\n'
                   'CREATE UNIQUE INDEX "t_id" ON "t" ("id");\nCREATE INDEX "vms_x" ON "vms" ("x");\n'
                   'ALTER TABLE "vms" ADD CONSTRAINT "c" CHECK (x <> \'\') NOT VALID;\n'
                   "CREATE FUNCTION f() RETURNS void AS $$ BEGIN DROP TABLE q; END $$ LANGUAGE plpgsql;\n")
        self.write("web/app/page.ts", "export const a = 2\n")
        self.assertEqual(self.judge(), [])

    def test_expand_with_drop_or_rename_fails(self) -> None:
        self.write(VM.format("0002_drop"), "-- phase: expand\nALTER TABLE cmux_vm.r DROP COLUMN id;\n"
                   "ALTER TABLE cmux_vm.r RENAME COLUMN a TO b;\nALTER TABLE cmux_vm.r ALTER COLUMN c TYPE int;\n"
                   "ALTER TABLE cmux_vm.r ADD COLUMN d text NOT NULL;\nCREATE UNIQUE INDEX u ON cmux_vm.r (e);\n")
        errs = self.judge()
        self.assertEqual(len(errs), 5, errs)
        self.assertTrue(all("expand migration holds a contract change" in e for e in errs))

    def test_contract_with_code_fails(self) -> None:
        self.write(WEB.format("0002_drop"), "-- phase: contract\n-- contract-after: #123\n"
                   'ALTER TABLE "vms" DROP COLUMN "name";\n')
        self.write("web/app/page.ts", "export const a = 2\n")
        errs = self.judge()
        self.assertEqual(len(errs), 1)
        self.assertIn("ships alone", errs[0])
        self.assertIn("web/app/page.ts", errs[0])

    def test_contract_alone_with_schema_and_tests_passes(self) -> None:
        self.write(WEB.format("0002_drop"), "-- phase: contract\n-- contract-after: #123\n"
                   'ALTER TABLE "vms" DROP COLUMN "name";\n')
        self.write("web/db/schema.ts", "export {}\n")
        self.write("web/app/page.test.ts", "test\n")
        self.assertEqual(self.judge(), [])

    def test_contract_needs_after(self) -> None:
        self.write(WEB.format("0002_drop"), '-- phase: contract\nALTER TABLE "vms" DROP COLUMN "name";\n')
        errs = self.judge()
        self.assertEqual(len(errs), 1)
        self.assertIn("contract-after", errs[0])

    def test_edit_shipped_migration_ratchet(self) -> None:
        self.write(VM.format("0001_init"), "CREATE TABLE cmux_vm.r (id text);\nALTER TABLE cmux_vm.x DROP COLUMN y;\n"
                   "ALTER TABLE cmux_vm.x DROP COLUMN z;\n")
        errs = self.judge()
        self.assertEqual(len(errs), 1)
        self.assertIn("1 -> 2", errs[0])

    def test_delete_shipped_migration_fails(self) -> None:
        (self.root / WEB.format("0001_init")).unlink()
        self.assertEqual(len(self.judge()), 1)

    def test_openapi_removal_needs_deprecation(self) -> None:
        api = json.loads(json.dumps(API))
        del api["paths"]["/vms"]["post"]
        del api["paths"]["/old"]
        del api["components"]["schemas"]["Vm"]["properties"]["name"]
        del api["components"]["schemas"]["Vm"]["properties"]["legacy"]
        self.write("workers/cmux-vm/openapi.json", json.dumps(api))
        errs = self.judge()
        self.assertEqual(sorted(e.split(": ")[1].split(" is removed")[0] for e in errs),
                         ["operation POST /vms", "property Vm.name"])

    def test_repo_baseline_is_current(self) -> None:
        ec.REPO = self.old_repo
        text = (self.old_repo / ec.BASELINE).read_text()
        rows = ec.load_baseline(text)
        for path, count in rows.items():
            self.assertLessEqual(len(ec.contract_statements((self.old_repo / path).read_text())), count, path)


if __name__ == "__main__":
    unittest.main()
