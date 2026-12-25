#!/usr/bin/env python3
# test-category: guard why=Shallow clones deepen to the merge base before merging PR head onto base in fresh-merge and gh-merge-green
"""Shallow clones progressively deepen to the merge base before merging PR head onto base.

When a PR branch forks further back than a clone's shallow depth, `git merge` and
`git merge-tree` see no common ancestor and abort with `fatal: refusing to merge unrelated
histories`, falsely blaming a clean PR (`does not merge cleanly into <BASE>`).

Covers the monorepo-owned merge helpers using real local temporary git repos cloned with
`--depth=2` simulating a PR whose merge-base is 10 commits behind base:
- scripts/cmux-next/fresh-merge.py (ensure_merge_base before stale_paths and merge_tip)
- scripts/gh-merge-green (merged_head_checks progressive deepening before git merge-tree)
"""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location(
    "git_fixture_env",
    Path(__file__).resolve().parent / "git_fixture_env.py",
)
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
FRESH_MERGE = ROOT / "scripts" / "cmux-next" / "fresh-merge.py"
GH_MERGE_GREEN = ROOT / "scripts" / "gh-merge-green"

FRESH_MERGE_FAKE_GH = """\
#!/usr/bin/env python3
import json, subprocess, sys
state = json.loads(open(%(state)r).read())
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    head = subprocess.run(
        ["git", "-C", %(origin)r, "rev-parse", "refs/heads/" + state["branch"]],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    checks = [{"__typename": "CheckRun", "name": "cmux-next Swift canary",
               "status": "COMPLETED", "conclusion": "SUCCESS"}]
    print(json.dumps({
        "number": 7,
        "headRefOid": head,
        "headRefName": state["branch"],
        "baseRefName": "feat-cmux-next",
        "isCrossRepository": False,
        "mergeable": "MERGEABLE",
        "files": [{"path": p} for p in state["files"]],
        "statusCheckRollup": checks,
    }))
elif args[:2] == ["pr", "merge"]:
    pass
else:
    sys.exit(f"unexpected gh call: {args!r}")
"""


def git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@t", *args],
        check=check,
        capture_output=True,
        text=True,
        env=git_fixture_env.fixture_env(),
        timeout=60,
    )


def build_swift_origin(
    tmp: Path,
    *,
    base_commits: int = 10,
    pr_commits: int = 3,
    conflict: bool = False,
) -> tuple[Path, str, str, str]:
    """Create a bare origin where `pr` forks from `feat-cmux-next` with `pr_commits` commits
    and `feat-cmux-next` advances `base_commits` commits ahead.
    """
    origin = tmp / "origin.git"
    seed = tmp / "seed"
    git_fixture_env.init_repo(origin, "--bare", "-b", "feat-cmux-next")
    git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
    git_fixture_env.clone_repo(origin.as_uri(), seed)
    git(seed, "checkout", "-q", "-b", "feat-cmux-next")

    scripts = seed / "scripts" / "cmux-next"
    scripts.mkdir(parents=True)
    (scripts / "check-no-godfiles.sh").write_text("#!/bin/sh\nexit 0\n")
    (scripts / "check-no-godfiles.sh").chmod(0o755)
    (scripts / "godfile-baseline.tsv").write_text("baseline\n")
    (seed / "Packages" / "macOS" / "CmuxNext" / "Sources").mkdir(parents=True)
    (seed / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Shared.swift").write_text("let a = 0\n")
    (seed / "webviews").mkdir()
    (seed / "webviews" / "package.json").write_text("{}\n")
    git(seed, "add", "-A")
    git(seed, "commit", "-qm", "root")
    fork = git(seed, "rev-parse", "HEAD").stdout.strip()

    git(seed, "checkout", "-q", "-b", "pr", fork)
    for idx in range(1, pr_commits + 1):
        if idx == pr_commits and conflict:
            (seed / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Shared.swift").write_text("let a = 1 // pr\n")
        else:
            (seed / "Packages" / "macOS" / "CmuxNext" / "Sources" / "PrOnly.swift").write_text(f"let pr = {idx}\n")
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", f"pr {idx}")
    head = git(seed, "rev-parse", "HEAD").stdout.strip()
    git(seed, "push", "-q", "origin", "pr")
    git(seed, "push", "-q", "origin", f"{head}:refs/pull/42/head")

    git(seed, "checkout", "-q", "feat-cmux-next")
    for idx in range(1, base_commits + 1):
        if idx == base_commits and conflict:
            (seed / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Shared.swift").write_text("let a = 2 // base\n")
        else:
            (seed / "Packages" / "macOS" / "CmuxNext" / "Sources" / "BaseOnly.swift").write_text(f"let base = {idx}\n")
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", f"base {idx}")
    tip = git(seed, "rev-parse", "HEAD").stdout.strip()
    git(seed, "push", "-q", "origin", "feat-cmux-next")
    return origin, fork, head, tip


class FreshMergeShallowMergeBaseTests(unittest.TestCase):
    def _run_fresh_merge(self, tmp: Path, origin: Path, work: Path, files: list[str]) -> subprocess.CompletedProcess:
        bin_dir = tmp / "bin"
        bin_dir.mkdir(exist_ok=True)
        state = tmp / "state.json"
        state.write_text(json.dumps({"branch": "pr", "files": files}))
        gh = bin_dir / "gh"
        gh.write_text(FRESH_MERGE_FAKE_GH % {"state": str(state), "origin": str(origin)})
        gh.chmod(0o755)
        env = dict(
            git_fixture_env.fixture_env(),
            PATH=f"{bin_dir}:{os.environ["PATH"]}",
            FRESH_MERGE_POLL_SECONDS="0.01",
            FRESH_MERGE_GRACE_SECONDS="0.01",
            FRESH_MERGE_HEAD_POLL_SECONDS="0.01",
        )
        return subprocess.run(
            [sys.executable, str(FRESH_MERGE), "7"],
            cwd=work,
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def test_shallow_depth2_clean_pr_deepens_and_merges_tip(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-fresh-") as d:
            tmp = Path(d)
            origin, _fork, head, tip = build_swift_origin(tmp, base_commits=10, pr_commits=3, conflict=False)
            work = tmp / "work"
            git_fixture_env.clone_repo(origin.as_uri(), work, "--no-local", "--depth=2", "--branch", "pr")
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=2", "origin", "feat-cmux-next")
            git(work, "config", "user.email", "t@t")
            git(work, "config", "user.name", "t")
            git(work, "config", "core.hooksPath", "/dev/null")

            self.assertEqual(git(work, "rev-parse", "--is-shallow-repository").stdout.strip(), "true")
            self.assertNotEqual(git(work, "merge-base", tip, head, check=False).returncode, 0)

            res = self._run_fresh_merge(tmp, origin, work, ["Packages/macOS/CmuxNext/Sources/PrOnly.swift"])
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("merged #7", res.stdout)
            self.assertNotIn("unrelated histories", res.stderr)

    def test_shallow_depth2_conflicting_pr_still_refused(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-fresh-conflict-") as d:
            tmp = Path(d)
            origin, _fork, head, tip = build_swift_origin(tmp, base_commits=10, pr_commits=3, conflict=True)
            work = tmp / "work"
            git_fixture_env.clone_repo(origin.as_uri(), work, "--no-local", "--depth=2", "--branch", "pr")
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=2", "origin", "feat-cmux-next")
            git(work, "config", "user.email", "t@t")
            git(work, "config", "user.name", "t")
            git(work, "config", "core.hooksPath", "/dev/null")

            self.assertNotEqual(git(work, "merge-base", tip, head, check=False).returncode, 0)

            res = self._run_fresh_merge(tmp, origin, work, ["Packages/macOS/CmuxNext/Sources/Shared.swift"])
            self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
            self.assertIn("the tip does not merge cleanly into #7", res.stderr)
            self.assertNotIn("unrelated histories", res.stderr)


class GhMergeGreenShallowMergeTreeTests(unittest.TestCase):
    """Exercise scripts/gh-merge-green's merged_head_checks against a --depth=2 shallow repo."""

    def _run_merged_head_checks(self, *, conflict: bool) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory(prefix="shallow-gmg-") as d:
            tmp = Path(d)
            origin, _fork, head, tip = build_swift_origin(tmp, base_commits=10, pr_commits=3, conflict=conflict)
            pr_path = (
                "Packages/macOS/CmuxNext/Sources/Shared.swift"
                if conflict
                else "Packages/macOS/CmuxNext/Sources/PrOnly.swift"
            )
            work = tmp / "work"
            git_fixture_env.clone_repo(origin.as_uri(), work, "--no-local", "--depth=2", "--branch", "feat-cmux-next")
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=2", "origin", f"{head}:refs/pull/42/head")
            self.assertEqual(git(work, "rev-parse", "--is-shallow-repository").stdout.strip(), "true")
            self.assertNotEqual(git(work, "merge-base", tip, head, check=False).returncode, 0)

            harness = f"""
set -euo pipefail
refuse() {{ printf "REFUSED: %s\\n" "$1" >&2; exit 2; }}
script_dir="{ROOT / "scripts"}"
base="feat-cmux-next"
num="42"
ref="manaflow-ai/cmux#42"
sha="{head}"
fork_trusted=1
trust_fork_head=""
pr_json='{{"isCrossRepository":false}}'
changed="{pr_path}"
swift_file_args=(--file "{pr_path}")
web_shared_paths() {{ :; }}
GH_MERGE_GREEN_REPO_DIR="{work}"
eval "$(awk '/^merged_head_checks\\(\\) \\{{/,/^\\}}/ ' "{GH_MERGE_GREEN}")"
merged_head_checks
"""
            return subprocess.run(
                ["bash", "-c", harness],
                env=git_fixture_env.fixture_env(),
                capture_output=True,
                text=True,
                timeout=120,
            )

    def test_shallow_depth2_clean_pr_deepens_and_passes(self) -> None:
        res = self._run_merged_head_checks(conflict=False)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertNotIn("does not merge cleanly", res.stderr)

    def test_shallow_depth2_conflicting_pr_still_refused(self) -> None:
        res = self._run_merged_head_checks(conflict=True)
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("does not merge cleanly into feat-cmux-next", res.stderr)


if __name__ == "__main__":
    unittest.main()
