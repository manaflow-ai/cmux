#!/usr/bin/env python3
"""The base-side panic ratchet names the merges that took a crate over its baseline row.

The pull request check charges a change only the hits on lines it adds (#60657), so a count that merged over its
row on feat-cmux-next was nobody's red: acpmux indexing_slicing reached 881 against 869 and no run named the merges
that added the hits. With --name-merges SINCE (the base tip a green run last saw) a red names, per crate and lint,
each merge since SINCE that added a hit line, and counts the hits from before it. Without it the output is unchanged.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]


def load():
    spec = importlib.util.spec_from_file_location("rust_panic_ratchet_name_merges",
                                                  ROOT / "scripts/cmux-next/rust_panic_ratchet.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def artifact(crate):
    return {"reason": "compiler-artifact", "package_id": f"path+file:///w/cmux-tui/crates/{crate}#{crate}@0.1.0",
            "target": {"kind": ["lib"]}}


def hit(crate, file_name, line, lint="indexing_slicing"):
    return {"reason": "compiler-message", "package_id": f"path+file:///w/cmux-tui/crates/{crate}#{crate}@0.1.0",
            "target": {"kind": ["lib"]},
            "message": {"code": {"code": f"clippy::{lint}"},
                        "spans": [{"is_primary": True, "file_name": file_name, "line_start": line,
                                   "column_start": 1}]}}


class NameMerges(unittest.TestCase):
    def setUp(self):
        self.ratchet = load()
        self.ratchet.changed_files.cache_clear()
        self.ratchet.changed_lines.cache_clear()
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        row = {lint: 0 for lint in self.ratchet.LINTS}
        row["indexing_slicing"] = 1
        baseline = self.tmp / "baseline.json"
        baseline.write_text(json.dumps({"crates": {"alpha": row}}))
        patch = unittest.mock.patch.object(self.ratchet, "BASELINE", str(baseline))
        patch.start()
        self.addCleanup(patch.stop)
        # A base with one hit line (the row), then two merges that each add one.
        self.repo = self.tmp / "repo"
        src = self.repo / "cmux-tui/crates/alpha/src"
        src.mkdir(parents=True)
        self.git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run([*self.git, "init", "-q"], check=True)
        (src / "lib.rs").write_text("fn a() { v[0]; }\n")
        self.commit("row written")
        self.since = self.head()
        (src / "lib.rs").write_text("fn a() { v[0]; }\nfn b() { v[1]; }\n")
        self.first = self.commit("acpmux: first landing (#101)")
        (src / "lib.rs").write_text("fn a() { v[0]; }\nfn b() { v[1]; }\nfn c() { v[2]; }\n")
        self.second = self.commit("acpmux: second landing (#102)")

    def commit(self, subject):
        subprocess.run([*self.git, "add", "-A"], check=True)
        subprocess.run([*self.git, "commit", "-qm", subject], check=True)
        return self.head()

    def head(self):
        return subprocess.run([*self.git, "rev-parse", "HEAD"], check=True, capture_output=True,
                              text=True).stdout.strip()

    def run_ratchet(self, *extra, env=None, crate="alpha", file_name="crates/alpha/src/lib.rs"):
        path = self.tmp / "head.jsonl"
        items = [artifact(crate), *(hit(crate, file_name, n) for n in (1, 2, 3)),
                 {"reason": "build-finished", "success": True}]
        path.write_text("\n".join(json.dumps(i) for i in items))
        err = io.StringIO()
        summary = self.tmp / "summary.md"
        environ = {k: v for k, v in os.environ.items() if k != "PANIC_RATCHET_NAME_MERGES"}
        environ.update({"GITHUB_STEP_SUMMARY": str(summary), **(env or {})})
        with unittest.mock.patch.dict(os.environ, environ, clear=True), \
                unittest.mock.patch.object(sys, "argv", ["ratchet", "--clippy-json", str(path),
                                                         "--repo", str(self.repo), *extra]), \
                unittest.mock.patch.object(self.ratchet, "allow_without_reason", lambda root: []), \
                contextlib.redirect_stderr(err):
            code = self.ratchet.main()
        return code, err.getvalue(), summary.read_text() if summary.exists() else ""

    def test_a_red_names_each_merge_since_the_green_tip_that_added_a_hit(self):
        code, err, summary = self.run_ratchet("--name-merges", self.since)
        self.assertEqual(code, 1, err)
        self.assertIn("alpha: clippy::indexing_slicing 3 > baseline 1 on the base", err)
        self.assertIn(f"{self.first[:12]} acpmux: first landing (#101) (1 hit(s): crates/alpha/src/lib.rs:2:1)", err)
        self.assertIn(f"{self.second[:12]} acpmux: second landing (#102) (1 hit(s): crates/alpha/src/lib.rs:3:1)", err)
        self.assertIn(f"1 hit(s) from before {self.since[:12]}", err)
        self.assertIn("::error title=rust panic ratchet (base over its row)::", err)
        self.assertIn("the base is over its baseline", summary)
        self.assertIn("#102", summary)

    def test_a_crate_built_from_a_sibling_folder_names_its_merges(self):
        # cmux-tui-lib compiles cmux-tui's sources, so clippy names them crates/cmux-tui-lib/../cmux-tui/src/...
        # and the hits count under the -lib crate's row.
        row = {lint: 0 for lint in self.ratchet.LINTS}
        row["indexing_slicing"] = 1
        (self.tmp / "baseline.json").write_text(json.dumps({"crates": {"alpha-lib": row}}))
        code, err, _ = self.run_ratchet("--name-merges", self.since, crate="alpha-lib",
                                       file_name="crates/alpha-lib/../alpha/src/lib.rs")
        self.assertEqual(code, 1, err)
        self.assertIn(f"{self.first[:12]} acpmux: first landing (#101)", err)
        self.assertIn(f"{self.second[:12]} acpmux: second landing (#102)", err)
        self.assertNotIn("could not place", err)

    def test_the_environment_turns_it_on_for_the_base_step(self):
        code, err, _ = self.run_ratchet(env={"PANIC_RATCHET_NAME_MERGES": self.first})
        self.assertEqual(code, 1, err)
        self.assertIn(f"{self.second[:12]} acpmux: second landing (#102)", err)
        self.assertNotIn("first landing", err)
        self.assertIn(f"2 hit(s) from before {self.first[:12]}", err)

    def test_without_it_the_verdict_and_output_are_unchanged(self):
        code, err, summary = self.run_ratchet()
        self.assertEqual(code, 1, err)
        self.assertIn("alpha: clippy::indexing_slicing 3 > baseline 1", err)
        self.assertNotIn("on the base", err)
        self.assertEqual(summary, "")

    def test_a_green_run_names_nothing(self):
        row = {lint: 0 for lint in self.ratchet.LINTS}
        row["indexing_slicing"] = 3
        Path(self.ratchet.BASELINE).write_text(json.dumps({"crates": {"alpha": row}}))
        code, err, summary = self.run_ratchet("--name-merges", self.since)
        self.assertEqual(code, 0, err)
        self.assertNotIn("::error", err)
        self.assertEqual(summary, "")


if __name__ == "__main__":
    unittest.main()
