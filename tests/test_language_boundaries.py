#!/usr/bin/env python3
"""The shared language-boundaries check never lets a teammate's own PR be held by labels."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "language_boundaries.py"
MANIFEST_TEXT = '''
[[area]]
name = "imessage-home"
language = "swift"
policy = "keep"
paths = ["Packages/macOS/CmuxNext/Sources/CmuxNextHome/**"]

[[area]]
name = "chat-ui"
language = "web"
policy = "keep"
paths = ["webviews/src/agent-session/**"]

[[react_port]]
label = "react-port-ok"
approvers = ["lawrencecchen", "teamleaderleo"]
web = ["webviews/src/**"]
'''

spec = importlib.util.spec_from_file_location("language_boundaries", SCRIPT)
assert spec and spec.loader
lb = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = lb
spec.loader.exec_module(lb)

AREAS = lb.parse(MANIFEST_TEXT)
PORT = lb.parse_react_port(MANIFEST_TEXT)
BOUNDARY_LOSS = (
    "D\tPackages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift\n"
    "A\tcmux-tui/crates/acpmux/src/new.rs\n"
)
SWIFT_TO_WEB = (
    "D\tPackages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift\n"
    "A\twebviews/src/agent-session/New.tsx\n"
)


def cli(args: list[str]) -> int:
    with contextlib.redirect_stdout(io.StringIO()):
        return lb.main(args)


def records(text: str) -> list:
    return lb.parse_records(text)


class TeammateTests(unittest.TestCase):
    def test_teammate_passes_boundary_loss_and_react_port_without_labels(self) -> None:
        for text in (BOUNDARY_LOSS, SWIFT_TO_WEB):
            code, lines = lb.check(AREAS, records(text), [], [], [], port=PORT,
                                   author="lawrencecchen", author_type="User")
            self.assertEqual(code, 0, lines)
            self.assertIn("lawrencecchen's own pull request", lines[0])
            self.assertFalse(any(line.startswith("::error::") for line in lines), lines)
            self.assertFalse(any(line.startswith("next:") for line in lines), lines)

    def test_agents_and_unknown_authors_stay_held(self) -> None:
        for author, author_type in (("teamleaderleo", "User"), ("TeamLeaderLeo", "User"),
                                    ("cmux-agent[bot]", "Bot"), ("someone", "Bot"),
                                    ("someone[bot]", "User"), ("", "User"), (None, None),
                                    ("lawrencecchen", None)):
            code, _ = lb.check(AREAS, records(BOUNDARY_LOSS), [], [], [], port=PORT,
                               author=author, author_type=author_type)
            self.assertEqual(code, 1, (author, author_type))

    def test_teammate_cannot_bypass_check_self_change(self) -> None:
        code, lines = lb.check(AREAS, records("M\t.github/language-boundaries.toml\n"), [], [], [],
                               author="lawrencecchen", author_type="User")
        self.assertEqual(code, 1)
        self.assertIn("changes the language-boundaries check itself", "\n".join(lines))

    def test_teammate_cannot_bypass_incomplete_file_listing(self) -> None:
        code, lines = lb.check(AREAS, records(BOUNDARY_LOSS), [], [], [], expected_files=99,
                               author="lawrencecchen", author_type="User")
        self.assertEqual(code, 1)
        self.assertIn("changed-file listing", "\n".join(lines))

    def test_cli_takes_the_author(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = root / "files.tsv"
            manifest = root / "manifest.toml"
            files.write_text(SWIFT_TO_WEB)
            manifest.write_text(MANIFEST_TEXT)
            args = ["--files", str(files), "--manifest", str(manifest)]
            self.assertEqual(cli(args), 1)
            self.assertEqual(cli(args + ["--author", "lawrencecchen", "--author-type", "User"]), 0)


if __name__ == "__main__":
    unittest.main()
