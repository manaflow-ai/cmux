#!/usr/bin/env python3
"""An agent's `find` or `du` in cmux never walks into other apps' containers.

Every program in a cmux terminal or agent chat has cmux as its macOS responsible process, so a
look inside `~/Library/Containers/<app>` or `~/Library/Group Containers/<group>` makes macOS ask
the person to let cmux "access data from other apps"
(https://github.com/manaflow-ai/cmux/issues/74412: an agent's `du -skx ~/Library/Containers`).
The bundled `find` and `du` shims (scripts/cmux-next/app-data-guard/, installed by
scripts/cmux-next/bundle-cli-resources.sh) keep an agent's walk out; a person's own command runs
unchanged.

The containers here are plain folders in a fake home, so a walk into one is seen in the output,
not as a prompt. Runs on macOS (BSD find/du) and Linux (GNU find/du).
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts/cmux-next/app-data-guard"
# The files this test covers, by repo path (the focused-test map routes on them).
COVERS = (
    "scripts/cmux-next/app-data-guard/find",
    "scripts/cmux-next/app-data-guard/du",
    "scripts/cmux-next/app-data-guard/cmux-app-data-guard.sh",
    "scripts/cmux-next/bundle-cli-resources.sh",
)
BUNDLE = ROOT / "scripts/cmux-next/bundle-cli-resources.sh"
SHIMS = ("find", "du", "cmux-app-data-guard.sh")
AGENT_ENVS = ("ACPMUX_SESSION_ID", "CLAUDECODE", "CODEX_THREAD_ID", "GEMINI_CLI", "OPENCODE")


class AppDataGuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "cmux DEV t.app/Contents/Resources/bin"
        self.bin.mkdir(parents=True)
        for name in SHIMS:
            shutil.copy2(GUARD / name, self.bin / name)
        self.home = self.tmp / "home"
        for folder, name in (
            ("Library/Containers/com.other.app/Data/Documents", "secret.txt"),
            ("Library/Group Containers/TEAM.group.other", "shared.db"),
            ("Library/Caches/tool", "cache.bin"),
            ("Documents/project", "notes.txt"),
        ):
            (self.home / folder).mkdir(parents=True)
            (self.home / folder / name).write_text("x" * 5000)
        self.containers = self.home / "Library/Containers"
        self.groups = self.home / "Library/Group Containers"

    def run_tool(self, *argv: str, agent: str | None = "CLAUDECODE", cwd: Path | None = None,
                 extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {"HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin", "LC_ALL": "C"}
        if agent:
            env[agent] = "1"
        env.update(extra or {})
        return subprocess.run(list(argv), cwd=cwd or self.tmp, env=env, text=True,
                              capture_output=True, timeout=30, check=False)

    def test_the_reported_du_of_containers_reads_no_other_app(self) -> None:
        # The exact command of the report.
        result = self.run_tool("du", "-skx", str(self.containers))
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.returncode, 1)
        self.assertIn("skipped by cmux: other apps' data", result.stderr)
        self.assertNotIn("com.other.app", result.stdout + result.stderr)

    def test_du_sizes_every_folder_beside_the_containers(self) -> None:
        library = sorted(str(p) for p in (self.home / "Library").iterdir())
        result = self.run_tool("du", "-sk", *library)
        sized = [line.split("\t", 1)[1] for line in result.stdout.splitlines()]
        self.assertEqual(sized, [str(self.home / "Library/Caches")])
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr.count("skipped by cmux"), 2)

    def test_du_of_the_home_or_its_cwd_is_left_out(self) -> None:
        self.assertEqual(self.run_tool("du", "-sh", str(self.home)).stdout, "")
        bare = self.run_tool("du", "-s", cwd=self.home / "Library")
        self.assertEqual((bare.stdout, bare.returncode), ("", 1))

    def test_du_inside_one_container_and_beside_them_runs(self) -> None:
        one = self.run_tool("du", "-sk", str(self.containers / "com.other.app"))
        self.assertEqual(one.returncode, 0, one.stderr)
        self.assertIn("com.other.app", one.stdout)
        docs = self.run_tool("du", "-d", "1", str(self.home / "Documents"))
        self.assertEqual((docs.returncode, docs.stderr), (0, ""))

    def test_find_of_the_home_prunes_both_roots(self) -> None:
        for agent in AGENT_ENVS:
            with self.subTest(agent=agent):
                result = self.run_tool("find", str(self.home), "-type", "f", agent=agent)
                found = sorted(Path(p).name for p in result.stdout.split())
                self.assertEqual(found, ["cache.bin", "notes.txt"], result.stderr)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr.count("skipped by cmux"), 2)

    def test_find_prunes_by_relative_paths_and_without_an_expression(self) -> None:
        result = self.run_tool("find", ".", cwd=self.home / "Library")
        lines = result.stdout.splitlines()
        self.assertIn("./Caches/tool/cache.bin", lines)
        self.assertFalse([line for line in lines if "Containers" in line], lines)
        root = self.run_tool("find", f"{self.containers}/", "-name", "*.txt")
        self.assertEqual(root.stdout, "")

    def test_find_keeps_the_callers_actions_and_operators(self) -> None:
        result = self.run_tool("find", str(self.home), "(", "-name", "*.txt", "-o", "-name", "*.db", ")",
                               "-exec", "basename", "{}", ";")
        self.assertEqual(result.stdout.split(), ["notes.txt"], result.stderr)

    def test_find_with_depth_or_delete_refuses_instead_of_walking_in(self) -> None:
        result = self.run_tool("find", str(self.home), "-name", "secret.txt", "-delete")
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.containers / "com.other.app/Data/Documents/secret.txt").exists())

    def test_a_person_and_an_opt_out_read_everything(self) -> None:
        for agent, extra in ((None, None), ("CLAUDECODE", {"CMUX_READ_APP_DATA": "1"})):
            with self.subTest(agent=agent):
                found = self.run_tool("find", str(self.home), "-name", "secret.txt", agent=agent, extra=extra)
                self.assertIn("secret.txt", found.stdout)
                self.assertEqual(found.stderr, "")
                sized = self.run_tool("du", "-sk", str(self.groups), agent=agent, extra=extra)
                self.assertEqual(sized.returncode, 0, sized.stderr)

    def test_the_shims_hand_off_to_the_next_tool_on_path(self) -> None:
        # A user's own find earlier on PATH than /usr/bin stays theirs; a second cmux build's shims
        # are skipped, never looped through.
        mine = self.tmp / "mine"
        mine.mkdir()
        (mine / "find").write_text("#!/bin/sh\necho user-find \"$@\"\n")
        (mine / "find").chmod(0o755)
        other = self.tmp / "cmux NIGHTLY.app/Contents/Resources/bin"
        other.mkdir(parents=True)
        for name in SHIMS:
            shutil.copy2(GUARD / name, other / name)
        env = {"HOME": str(self.home), "PATH": f"{self.bin}:{other}:{mine}:/usr/bin:/bin"}
        result = subprocess.run(["find", "x"], env=env, text=True, capture_output=True, timeout=30, check=False)
        self.assertEqual(result.stdout.strip(), "user-find x")

    def test_the_bundle_installs_every_shim_into_the_apps_bin(self) -> None:
        script = BUNDLE.read_text()
        self.assertIn("scripts/cmux-next/app-data-guard/$shim", script)
        self.assertIn("for shim in find du; do", script)
        self.assertIn("app-data-guard/cmux-app-data-guard.sh", script)
        for path in COVERS:
            self.assertTrue((ROOT / path).exists(), path)
        for name in ("find", "du"):
            self.assertTrue(os.access(GUARD / name, os.X_OK), name)


if __name__ == "__main__":
    sys.exit(unittest.main())
