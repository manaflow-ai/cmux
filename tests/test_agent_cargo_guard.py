#!/usr/bin/env python3
"""The agent cargo guard: an agent's cargo build on a Mac with the build fleet links through
scripts/agent-cargo/cc (.cargo/config.toml, Apple targets), which refuses it and names the fleet
command; scripts/cargo-fleet runs that command on the fleet. Every other build links with `cc`.

On 2026-12-06 agent worktrees' local cmux-tui targets (22-60 GB each) filled a person's Mac twice,
down to 151 MB, while the fleet sat idle: the rule was prose and an opt-in PATH guard that Mac did
not have, and agents that started outside the checkout never loaded its hooks.
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts" / "agent-cargo" / "cc"
CARGO_FLEET = ROOT / "scripts" / "cargo-fleet"
CONFIG = ROOT / ".cargo" / "config.toml"
AGENT_MARKERS = ("CLAUDECODE", "CODEX_THREAD_ID", "CODEX_SANDBOX", "OPENCODE_SESSION_ID", "CMUX_AGENT_SESSION_ID",
                 "CMUX_AGENT_SESSION", "ACPMUX_SESSION_ID", "AI_AGENT")


def load_cargo_fleet():
    loader = importlib.machinery.SourceFileLoader("cargo_fleet", str(CARGO_FLEET))
    spec = importlib.util.spec_from_loader("cargo_fleet", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def executable(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body + "\n")
    path.chmod(0o755)
    return path


class WrapperTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.bin = self.root / "bin"
        self.route = self.root / "route"
        self.home = self.root / "home"
        self.home.mkdir()
        executable(self.bin / "cc", 'echo "linked $*"')
        executable(self.route / "rbx", "exit 0")
        # What starts a link: cargo runs rustc, rustc runs the linker.
        self.rustc = executable(self.bin / "rustc", f'"{WRAPPER}" "$@"')
        self.cargo = executable(self.root / "tool" / "cargo", f'"{self.rustc}" -o out "$@"')

    def run_link(self, *, darwin=True, agent=True, route=True, **env) -> subprocess.CompletedProcess:
        base = {k: v for k, v in os.environ.items()
                if k not in AGENT_MARKERS and not k.startswith(("CMUX_", "CI", "GITHUB_", "CODEX_"))}
        path = [str(self.bin)] + ([str(self.route)] if route else []) + ["/usr/bin", "/bin"]
        base.update(PATH=os.pathsep.join(path), CMUX_AGENT_CARGO_OS="Darwin" if darwin else "Linux",
                    CMUX_AGENT_CARGO_HOME=str(self.home), CMUX_AGENT_CARGO_FLEET_DIR=str(self.root / "no-fleet"))
        if agent:
            base["CLAUDECODE"] = "1"
        base.update(env)
        return subprocess.run(["bash", str(self.cargo), "test", "-p", "acpmux", "some_test"], env=base, text=True,
                              capture_output=True, timeout=30)

    def assert_linked(self, result: subprocess.CompletedProcess) -> None:
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("linked -o out test -p acpmux some_test", result.stdout)

    def test_an_agents_build_on_a_mac_with_the_fleet_is_refused_with_the_fleet_command(self) -> None:
        result = self.run_link()
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("linked", result.stdout)
        self.assertIn("agent cargo guard", result.stderr)
        self.assertIn("scripts/cargo-fleet test -p acpmux some_test", result.stderr)
        self.assertIn("CMUX_LOCAL_CARGO=1", result.stderr)

    def test_each_agent_marker_counts(self) -> None:
        for marker in AGENT_MARKERS:
            with self.subTest(marker=marker):
                self.assertEqual(self.run_link(agent=False, **{marker: "x"}).returncode, 1)

    def test_cmux_ci_alone_is_a_fleet_route(self) -> None:
        executable(self.root / "ci" / "cmux-ci", "exit 0")
        result = self.run_link(route=False, PATH=os.pathsep.join([str(self.bin), str(self.root / "ci"), "/usr/bin",
                                                                   "/bin"]))
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_every_other_build_links_with_cc(self) -> None:
        cases = {
            "a person's build": dict(agent=False),
            "Linux": dict(darwin=False),
            "no fleet route (an outside contributor)": dict(route=False),
            "CI": dict(CI="true"),
            "GitHub Actions": dict(GITHUB_ACTIONS="true"),
            "asked for here": dict(CMUX_LOCAL_CARGO="1"),
            "already placed by a router": dict(CMUX_EXEC_ROUTED="here"),
        }
        for name, kwargs in cases.items():
            with self.subTest(name):
                self.assert_linked(self.run_link(**kwargs))

    def test_a_fleet_mac_or_build_host_links_with_cc(self) -> None:
        (self.root / "fleet").mkdir()
        self.assert_linked(self.run_link(CMUX_AGENT_CARGO_FLEET_DIR=str(self.root / "fleet")))
        role = self.home / ".local/lib/cmux-local-build-guards/build-role"
        role.parent.mkdir(parents=True)
        for value, linked in (("build-host", True), ("dev-peer", True), ("submitter-only", False)):
            with self.subTest(role=value):
                role.write_text(value + "\n")
                result = self.run_link()
                self.assertEqual(result.returncode == 0, linked, result.stderr)


class ConfigTests(unittest.TestCase):
    def test_apple_targets_link_through_the_guard(self) -> None:
        text = CONFIG.read_text()
        for triple in ("aarch64-apple-darwin", "x86_64-apple-darwin"):
            section = re.search(r"^\[target\." + re.escape(triple) + r"\]\n(.*?)(?=^\[|\Z)", text, re.M | re.S)
            self.assertIsNotNone(section, triple)
            self.assertIn('linker = "scripts/agent-cargo/cc"', section.group(1), triple)
        # Only Apple targets: Windows hosts cannot run a bash linker, and Linux builds keep theirs.
        self.assertEqual(text.count("scripts/agent-cargo/cc\""), 2)
        self.assertNotIn("rustc-wrapper", text)
        self.assertTrue(os.access(WRAPPER, os.X_OK))
        self.assertTrue(os.access(CARGO_FLEET, os.X_OK))

    def test_tools_that_run_their_build_on_this_mac_say_so(self) -> None:
        # The live daemon and hot-verify build binaries that run here; the guard must not refuse them.
        for script, value in (("rust-live.py", '"CMUX_LOCAL_CARGO", "rust-live"'),
                              ("hot-verify.py", '"CMUX_LOCAL_CARGO": "hot-verify"')):
            with self.subTest(script):
                self.assertIn(value, (ROOT / "scripts" / "cmux-next" / script).read_text())


class CargoFleetTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.top = Path(self.temp.name).resolve() / "My Worktree_74"
        (self.top / "cmux-tui" / "crates" / "x").mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(self.top)], check=True)
        self.fleet = load_cargo_fleet()

    def plan(self, args, cwd=None, via=None, tools=("rbx", "cmux-ci")):
        return self.fleet.plan(args, cwd or self.top / "cmux-tui", via, which=lambda name: name if name in tools else None)

    def test_rbx_runs_in_this_worktrees_own_lane_and_folder(self) -> None:
        self.assertEqual(self.plan(["test", "-p", "acpmux", "x"]),
                         ["rbx", "--lane", "my-worktree_74", "--cwd", "cmux-tui", "--", "cargo", "test", "-p", "acpmux", "x"])
        self.assertEqual(self.plan(["test"], cwd=self.top / "cmux-tui" / "crates" / "x")[4], "cmux-tui/crates/x")
        self.assertEqual(self.plan(["test"], cwd=self.top)[4], "cmux-tui", "the top runs in cmux-tui")

    def test_without_rbx_it_is_a_cmux_ci_test(self) -> None:
        self.assertEqual(self.plan(["test", "-p", "a b"], tools=("cmux-ci",)),
                         ["cmux-ci", "test", "--setup", "rust", "--", "cd cmux-tui && cargo test -p 'a b'"])
        self.assertEqual(self.plan(["check"], via="cmux-ci")[0], "cmux-ci")

    def test_absolute_paths_in_the_checkout_become_relative_and_others_are_refused(self) -> None:
        manifest = str(self.top / "cmux-tui" / "crates" / "x" / "Cargo.toml")
        planned = self.plan(["test", "--manifest-path", manifest, f"--target-dir={self.top / 'cmux-tui' / 't'}"])
        self.assertEqual(planned[-3:], ["--manifest-path", "crates/x/Cargo.toml", "--target-dir=t"])
        with self.assertRaises(ValueError):
            self.plan(["test", "--manifest-path", "/etc/Cargo.toml"])

    def test_no_route_says_so(self) -> None:
        with self.assertRaises(LookupError):
            self.plan(["test"], tools=())

    def test_dry_run_prints_the_command_and_runs_nothing(self) -> None:
        env = {**os.environ, "PATH": os.pathsep.join([str(Path(self.temp.name)), "/usr/bin", "/bin"])}
        executable(Path(self.temp.name) / "rbx", "echo RAN; exit 7")
        result = subprocess.run([sys.executable, str(CARGO_FLEET), "--dry-run", "cargo", "test", "-p", "x"],
                                cwd=self.top / "cmux-tui", env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("rbx --lane my-worktree_74 --cwd cmux-tui -- cargo test -p x", result.stderr)
        self.assertNotIn("RAN", result.stdout)
        ran = subprocess.run([sys.executable, str(CARGO_FLEET), "test"], cwd=self.top / "cmux-tui", env=env,
                             capture_output=True, text=True)
        self.assertEqual(ran.returncode, 7, "the exit status is the fleet command's")


if __name__ == "__main__":
    unittest.main()
