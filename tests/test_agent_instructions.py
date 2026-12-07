#!/usr/bin/env python3
"""Tests for scripts/ci/agent_instructions.py: each rule fails a small fixture repository."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/agent_instructions.py"


def run(files: dict[str, str], baseline: dict[str, int] | None = None) -> subprocess.CompletedProcess:
    tmp = Path(tempfile.mkdtemp())
    for path, text in files.items():
        (tmp / path).parent.mkdir(parents=True, exist_ok=True)
        (tmp / path).write_text(text)
    if baseline is not None:
        (tmp / "scripts/ci").mkdir(parents=True, exist_ok=True)
        (tmp / "scripts/ci/agent-instructions-budget.json").write_text(json.dumps(baseline))
    subprocess.run(["git", "init", "-q", str(tmp)], check=True)
    subprocess.run(["git", "-C", str(tmp), "add", "-A"], check=True)
    return subprocess.run([sys.executable, str(SCRIPT), "--root", str(tmp)], capture_output=True, text=True)


class CheckAgentInstructions(unittest.TestCase):
    def test_clean_repository_passes(self):
        r = run({"CLAUDE.md": "# Repo\n\nRead [the guide](docs/guide.md).\n", "docs/guide.md": "# Guide\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_person_preamble_fails_anywhere(self):
        r = run({"CLAUDE.md": "# Repo\n", "plans/x/pointers.md": "# Pointers\n\nLeo's side, updated 2026-10-03. Read STATUS.md first.\n"})
        self.assertEqual(r.returncode, 1)
        self.assertIn("per-person preamble", r.stderr)

    def test_grow_this_page_directive_fails(self):
        r = run({"CLAUDE.md": "# Repo\n", "docs/a.md": "Start here. If you find something that isn't listed, add a line.\n"})
        self.assertIn("add a line", r.stderr)

    def test_dated_header_in_linked_page_fails(self):
        r = run({"CLAUDE.md": "# Repo\n\nSee [guide](docs/guide.md).\n", "docs/guide.md": "# Guide\n\nUpdated 2026-11-18.\n"})
        self.assertIn("dated 'updated YYYY-MM-DD' header", r.stderr)

    def test_dated_header_in_unlinked_doc_passes(self):
        r = run({"CLAUDE.md": "# Repo\n", "docs/results/x.md": "# Result\n\nUpdated 2026-11-18.\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_root_over_budget_fails(self):
        r = run({"CLAUDE.md": "x" * 8193})
        self.assertIn("over the 8192-byte budget", r.stderr)

    def test_nested_file_may_shrink_but_not_grow(self):
        files = {"CLAUDE.md": "# Repo\n", "a/AGENTS.md": "y" * 9000}
        self.assertEqual(run(files, {"a/AGENTS.md": 9000}).returncode, 0)
        grown = run({**files, "a/AGENTS.md": "y" * 9001}, {"a/AGENTS.md": 9000})
        self.assertIn("grew past its recorded 9000 bytes", grown.stderr)

    def test_dead_link_fails_and_tool_schemes_pass(self):
        r = run({"CLAUDE.md": "# Repo\n", ".cursor/rules/main.mdc": "See [CLAUDE.md](mdc:CLAUDE.md) and [gone](docs/gone.md).\n"})
        self.assertIn("docs/gone.md points at no file", r.stderr)
        self.assertNotIn("mdc:CLAUDE.md", r.stderr)

    def test_long_skill_description_fails(self):
        r = run({"CLAUDE.md": "# Repo\n", "skills/a/SKILL.md": "---\nname: a\ndescription: " + "w " * 600 + "\n---\n# A\n"})
        self.assertIn("over the 1024 limit", r.stderr)


    def test_this_repository_passes(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--root", str(ROOT)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
