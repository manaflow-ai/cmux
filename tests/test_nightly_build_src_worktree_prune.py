"""An owned Mac's re-used checkout never strands a "build-src" worktree.

Self-hosted runners keep the repository checkout between jobs while they empty
RUNNER_TEMP, so a worktree an earlier job added at "$RUNNER_TEMP/build-src" stays
registered after its folder is gone, and a plain `git worktree add` there fails
("is a missing but already registered worktree", exit 128). That failed the
cmux NIGHTLY-identity sign job of run 41250681368 on a fleet mini's runner, so the
legacy NIGHTLY feed (the one com.cmuxterm.app.nightly installs read) missed
build 4125068136801. Every such add must prune stale registrations first.
"""

from __future__ import annotations

import re
import subprocess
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
SOURCES = [
    ROOT / "scripts/ci/nightly-steps/legacy-identity-sign-build-source.sh",
    ROOT / "scripts/ci/nightly-steps/legacy-identity-verify-build-source.sh",
    ROOT / ".github/workflows/stable-next.yml",
]
ADD = re.compile(r'git worktree add\b[^\n]*"\$RUNNER_TEMP/build-src"')


def git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", str(cwd), *args], text=True, capture_output=True, check=check)


class BuildSrcWorktreePruneTests(unittest.TestCase):
    def test_every_build_src_add_prunes_first(self) -> None:
        for path in SOURCES:
            text = path.read_text()
            adds = list(ADD.finditer(text))
            self.assertTrue(adds, f"{path.relative_to(ROOT)} no longer adds $RUNNER_TEMP/build-src")
            for match in adds:
                # The prune must be in the same step: within the lines just before the add.
                before = text[: match.start()].splitlines()[-8:]
                self.assertTrue(
                    any(line.strip() == "git worktree prune" for line in before),
                    f"{path.relative_to(ROOT)}: `{match.group(0)}` without a `git worktree prune` before it",
                )

    def test_every_workflow_worktree_add_survives_a_stale_registration(self) -> None:
        # The same class in any workflow: cmux-next-ios-verify-auto.yml's add at "$RUNNER_TEMP/ios-verify-head"
        # failed runs 46184455907 and 46184441265 (11-28) before anything was verified. An add either forces past
        # a stale registration (`-f -f`) or prunes in the lines just before it.
        add = re.compile(r"\bworktree add\b[^\n]*")
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            text = path.read_text()
            for match in add.finditer(text):
                line = text[: match.end()].splitlines()[-1]
                if line.lstrip().startswith(("#", "- name:", "run: python")) or "worktree add" not in line.split("#")[0]:
                    continue
                if re.search(r"(^|\s)-f\s+-f(\s|$)", match.group(0)):
                    continue
                before = text[: match.start()].splitlines()[-8:]
                self.assertTrue(
                    any(re.match(r"\s*(git(\s+-C\s+\S+)?\s+)?worktree prune\b", l) for l in before),
                    f"{path.relative_to(ROOT)}: `{match.group(0).strip()}` neither passes -f -f nor prunes first",
                )

    def test_prune_recovers_a_stale_registration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            temp = Path(tmp) / "runner-temp"
            repo.mkdir()
            temp.mkdir()
            git(repo, "init", "-q")
            git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x")
            git(repo, "worktree", "add", "-q", "--detach", str(temp / "build-src"), "HEAD")
            # The runner empties RUNNER_TEMP between jobs; the registration stays.
            subprocess.run(["rm", "-rf", str(temp / "build-src")], check=True)
            stale = git(repo, "worktree", "add", "-q", "--detach", str(temp / "build-src"), "HEAD", check=False)
            self.assertNotEqual(stale.returncode, 0)
            self.assertIn("missing but already registered worktree", stale.stderr)
            git(repo, "worktree", "prune")
            git(repo, "worktree", "add", "-q", "--detach", str(temp / "build-src"), "HEAD")


if __name__ == "__main__":
    unittest.main()
