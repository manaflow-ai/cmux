#!/usr/bin/env python3
"""scripts/ci/app_client_contract.py and cmux-tui/spec/app-client-contract.json: every `cmux` subcommand the
Mac app spawns is listed, a new spawn site without an entry fails here, and a client is held to the list."""
from __future__ import annotations

import importlib.util
import json
import os
import stat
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

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/app_client_contract.py"

spec = importlib.util.spec_from_file_location("app_client_contract", SCRIPT)
contract = importlib.util.module_from_spec(spec)
spec.loader.exec_module(contract)


def fixture(root: Path, swift: str, listed: dict) -> None:
    source = root / contract.SOURCES / "Cloud" / "Spawn.swift"
    source.parent.mkdir(parents=True)
    source.write_text(swift)
    path = root / contract.SPEC
    path.parent.mkdir(parents=True)
    path.write_text(json.dumps({"contract_version": 1, "commands": [], "commands_built": [], "not_client": [], **listed}))
    git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t"]
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(git + ["add", "-A"], check=True)
    subprocess.run(git + ["commit", "-q", "-m", "fixture"], check=True)


def client(root: Path, answer: str | None) -> Path:
    """A stand-in client: prints ANSWER for --contract, or exits 64 as a client from before the flag does."""
    path = root / "cmux"
    body = "exit 64" if answer is None else f"[ \"$1\" = --contract ] && printf '%s\\n' '{answer}' || exit 64"
    path.write_text(f"#!/bin/sh\n{body}\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class TheRepo(unittest.TestCase):
    def test_every_spawn_site_of_the_app_is_listed(self):
        _, problems = contract.problems_of(ROOT)
        self.assertEqual(problems, [], "\n".join(problems))

    def test_the_incident_command_is_listed(self):
        listed = contract.load(ROOT)
        self.assertIn("carrier supervise-hub", listed["commands"] + listed["commands_built"])

    def test_the_client_prints_the_list(self):
        modes = (ROOT / "cmux-tui/crates/cmux-tui/src/private_mode.rs").read_text()
        self.assertIn('Some("--contract") =>', modes)
        module = (ROOT / "cmux-tui/crates/cmux-tui/src/client_contract.rs").read_text()
        self.assertIn('include_str!("../../../spec/app-client-contract.json")', module)


class Scan(unittest.TestCase):
    def test_leads(self):
        text = "\n".join([
            'static let arguments = ["carrier", "supervise-hub"]',
            'var arguments = ["--json", "vm", "tailnet", connect ? "connect" : "leave", vm]',
            'return host.arguments(running: tui.path) + ["__files-lister"]',
            'ActionInvocation(arguments: ["item": .string(name)], origin: .user)',
            'let arguments = ["usage"]',
            '// arguments = ["commented", "out"]',
            'let names = ["alpha", "beta"]',
        ])
        self.assertEqual(contract.leads_of(text, {"usage"}),
                         {"carrier supervise-hub", "vm tailnet", "__files-lister", "usage"})
        self.assertNotIn("usage", contract.leads_of('let arguments = ["usage"]', set()))

    def test_a_new_spawn_site_without_an_entry_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root, 'static let arguments = ["carrier", "supervise-hub"]\nlet args = ["carrier", "new-verb", id]\n',
                    {"commands": ["carrier supervise-hub"]})
            _, problems = contract.problems_of(root)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("`carrier new-verb`", problems[0])
            self.assertIn("is in neither list", problems[0])
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), "check", "--repo", str(root)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)

    def test_a_listed_command_no_source_has_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root, 'static let arguments = ["carrier", "supervise-hub"]\n',
                    {"commands": ["carrier gone", "carrier supervise-hub"], "commands_built": ["carrier dial"]})
            _, problems = contract.problems_of(root)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("`carrier gone` is listed and no app source has it", problems[0])


class Serves(unittest.TestCase):
    def run_serves(self, answer: str | None, listed: dict):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root, "", listed)
            return subprocess.run([sys.executable, "-I", str(SCRIPT), "serves", "--repo", str(root), "--binary", str(client(root, answer))],
                                  capture_output=True, text=True, env={**os.environ, "PATH": os.environ.get("PATH", "/usr/bin:/bin")})

    APP = {"commands": ["carrier supervise-hub", "cloud api"], "commands_built": ["carrier dial"]}

    def test_a_client_with_every_command_serves(self):
        answer = json.dumps({"contract_version": 1, "commands": ["carrier dial", "carrier supervise-hub", "cloud api", "extra"]})
        result = self.run_serves(answer, self.APP)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "missing="), result.stderr)

    def test_a_client_from_before_supervise_hub_is_refused(self):
        # NIGHTLY 4633054079301: the older client had the other commands and not this one.
        answer = json.dumps({"contract_version": 1, "commands": ["carrier dial", "cloud api"]})
        result = self.run_serves(answer, self.APP)
        self.assertEqual((result.returncode, result.stdout.strip()), (1, "missing=carrier supervise-hub"), result.stderr)

    def test_a_client_with_no_contract_flag_is_refused(self):
        result = self.run_serves(None, self.APP)
        self.assertEqual((result.returncode, result.stdout.strip()), (1, "missing=--contract"), result.stderr)

    def test_an_older_contract_version_is_refused(self):
        answer = json.dumps({"contract_version": 1, "commands": ["carrier dial", "carrier supervise-hub", "cloud api"]})
        result = self.run_serves(answer, {**self.APP, "contract_version": 2})
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("contract_version 2", result.stdout)


class Covers(unittest.TestCase):
    def test_from_git_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root, "", {"commands": ["cloud api"]})
            old = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
            (root / contract.SPEC).write_text(json.dumps(
                {"contract_version": 1, "commands": ["carrier supervise-hub", "cloud api"], "commands_built": [], "not_client": []}))
            run = lambda *args: subprocess.run([sys.executable, "-I", str(SCRIPT), *args, "--repo", str(root)], capture_output=True, text=True)
            lacking = run("covers", "--client-commit", old)
            self.assertEqual((lacking.returncode, lacking.stdout.strip()), (1, "missing=carrier supervise-hub"), lacking.stderr)
            self.assertEqual(run("covers", "--client-commit", "0" * 40).returncode, 2)
            (root / contract.SPEC).write_text(json.dumps(
                {"contract_version": 1, "commands": ["cloud api"], "commands_built": [], "not_client": []}))
            self.assertEqual(run("covers", "--client-commit", old).returncode, 0)
            self.assertRegex(run("digest", "--rev", old).stdout.strip(), r"^[0-9a-f]{64}$")


if __name__ == "__main__":
    unittest.main()
