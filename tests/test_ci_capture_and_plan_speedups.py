"""Verify CI speedup invariants for gallery capture, hot-verify plan, and Swift test-compile checkout.

1. gallery-advisory.yml selects the bounded <=16 states BEFORE building so head_build and base_build pass
   CMUX_GALLERY_ENTRIES + CMUX_GALLERY_FRAME_ONLY, reuses base node_modules via hardlinks only when
   bun.lock and webviews/package.json match, and preserves the memory guard.
2. cmux-next-hot-verify.yml's Plan step reuses HEAD as origin/$BASE_REF and fetches HEAD_SHA by 40-hex
   SHA on unshallow mirror-backed checkouts (zero network when already in the mirror; small delta when not),
   falling back to --shallow-since/--deepen when shallow or disconnected.
3. cmux-next-hot-verify.yml's post-the-look spare status token only mints on failure paths that use it.
4. cmux-next-fast-gates.yml's compile-swift and compile-swift-tests drop reused elastic workspaces and
   seed the mirror before Checkout the reader so sparse checkout does not fall back to ~85k files.
"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402

_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env",
    _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"),
)
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
GALLERY_WF = ROOT / ".github/workflows/gallery-advisory.yml"
HOT_VERIFY_WF = ROOT / ".github/workflows/cmux-next-hot-verify.yml"
FAST_GATES_WF = ROOT / ".github/workflows/cmux-next-fast-gates.yml"


def git(*args: str, cwd: Path) -> str:
    env = git_fixture_env.fixture_env()
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


class GalleryAdvisoryCaptureSpeedupTest(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = yaml.safe_load(GALLERY_WF.read_text(encoding="utf-8"))
        self.steps = self.doc["jobs"]["capture"]["steps"]
        self.capture_run = next(
            s["run"] for s in self.steps if s.get("name") == "Capture a bounded before/after receipt"
        )

    def test_selection_runs_before_builds_and_builds_pass_subset_env(self) -> None:
        select_idx = self.capture_run.index('python3 "$select" select')
        head_build_idx = self.capture_run.index("head_build()")
        base_build_idx = self.capture_run.index("base_build()")
        self.assertLess(select_idx, head_build_idx)
        self.assertLess(select_idx, base_build_idx)
        self.assertIn('CMUX_GALLERY_ENTRIES="$head_entries"', self.capture_run)
        self.assertIn('CMUX_GALLERY_FRAME_ONLY="$head_frame_only"', self.capture_run)
        self.assertIn('CMUX_GALLERY_ENTRIES="$base_entries"', self.capture_run)
        self.assertIn('CMUX_GALLERY_FRAME_ONLY="$base_frame_only"', self.capture_run)

    def test_base_node_modules_reuse_is_guarded_by_lockfile_diff_with_fallback(self) -> None:
        self.assertIn('base_prep() {\n  cd "$GITHUB_WORKSPACE"', self.capture_run)
        self.assertIn('diff --quiet "$base_sha" HEAD -- bun.lock webviews/package.json', self.capture_run)
        self.assertIn('cp -al "$GITHUB_WORKSPACE/webviews/node_modules"', self.capture_run)
        self.assertIn('rm -rf "$RUNNER_TEMP/base/webviews/node_modules/.cache"', self.capture_run)
        self.assertIn("bun run postinstall", self.capture_run)
        self.assertIn("bun install --frozen-lockfile", self.capture_run)

    def test_empty_stage_skips_unused_build_and_memory_guard_stays(self) -> None:
        self.assertIn('if [ "$head_count" = 0 ]; then', self.capture_run)
        self.assertIn('if [ "$base_count" = 0 ]', self.capture_run)
        self.assertIn("GALLERY_PARALLEL_MIN_GIB=14", self.capture_run)
        self.assertIn('--concurrency "$render_concurrency"', self.capture_run)

    def test_sparse_checkout_has_no_duplicate_entries(self) -> None:
        checkout = next(s for s in self.steps if s.get("name") == "Checkout the PR head")
        lines = [line.strip() for line in checkout["with"]["sparse-checkout"].splitlines() if line.strip()]
        self.assertEqual(len(lines), len(set(lines)), f"duplicate sparse-checkout entries: {lines}")


class HotVerifyPlanAndPostSpeedupTest(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = yaml.safe_load(HOT_VERIFY_WF.read_text(encoding="utf-8"))

    def _plan_fetch_snippet(self) -> str:
        run = next(s["run"] for s in self.doc["jobs"]["plan"]["steps"] if s.get("name") == "Plan")
        start = run.index("base_tip_sha=")
        end = run.index('if [[ "$MERGED" != true ]]')
        return run[start:end]

    def test_plan_fast_path_resolves_from_mirror_with_zero_network_fetch(self) -> None:
        snippet = self._plan_fetch_snippet()
        self.assertIn('git update-ref "refs/remotes/origin/$BASE_REF" "$base_tip_sha"', snippet)
        self.assertIn('git cat-file -e "$HEAD_SHA^{commit}^{tree}"', snippet)
        self.assertIn('"+$HEAD_SHA:refs/remotes/pr/head"', snippet)

        # Execute the exact fetch block in a temporary unshallow repo whose alternate already holds HEAD_SHA,
        # pointing origin at an unreachable URL so any network fetch would fail.
        with tempfile.TemporaryDirectory() as tmp:
            mirror = Path(tmp, "mirror.git")
            work = Path(tmp, "work")
            src = Path(tmp, "src")
            git_fixture_env.init_repo(src, "-b", "feat-cmux-next")
            git("config", "user.name", "test", cwd=src)
            git("config", "user.email", "test@example.com", cwd=src)
            (src / "a.txt").write_text("base\n")
            git("add", "a.txt", cwd=src)
            git("commit", "-q", "-m", "base", cwd=src)
            base_sha = git("rev-parse", "HEAD", cwd=src)
            git("checkout", "-q", "-b", "pr-branch", cwd=src)
            (src / "b.txt").write_text("head\n")
            git("add", "b.txt", cwd=src)
            git("commit", "-q", "-m", "head", cwd=src)
            head_sha = git("rev-parse", "HEAD", cwd=src)
            git_fixture_env.clone_repo(src, mirror, "--bare")

            git_fixture_env.init_repo(work)
            (work / ".git/objects/info/alternates").write_text(f"{mirror / 'objects'}\n")
            git("remote", "add", "origin", "https://127.0.0.1:1/unreachable.git", cwd=work)
            git("update-ref", "HEAD", base_sha, cwd=work)

            script = (
                "set -euo pipefail\n"
                "fetch_retry() { echo 'UNEXPECTED_FETCH' >&2; return 1; }\n"
                + snippet
                + "\n"
                + 'echo "mb=$(git merge-base refs/remotes/pr/head refs/remotes/origin/$BASE_REF)"\n'
            )
            env = {
                **git_fixture_env.fixture_env(),
                "BASE_REF": "feat-cmux-next",
                "PR": "99999",
                "HEAD_SHA": head_sha,
                "MERGED": "false",
                "since": "2026-01-01",
            }
            done = subprocess.run(["bash", "-c", script], cwd=work, env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertNotIn("UNEXPECTED_FETCH", done.stderr)
            self.assertIn(f"mb={base_sha}", done.stdout)
            self.assertEqual(git("rev-parse", "refs/remotes/pr/head", cwd=work), head_sha)

    def test_post_the_look_spare_status_token_only_mints_on_failure_paths(self) -> None:
        steps = self.doc["jobs"]["publish"]["steps"]
        mint = next(s for s in steps if s.get("id") == "status-spare-token")
        post = next(s for s in steps if s.get("name") == "Post cmux/ui-proof for a look that could not run")
        for clause in (
            "steps.result.outcome == 'failure'",
            "steps.result.outputs.tar == 'false'",
            "steps.stage.outcome == 'failure'",
            "steps.stage.outputs.again == 'true'",
            "steps.stage.outputs.needs_build == 'true'",
            "inputs.kind != 'merge'",
        ):
            self.assertIn(clause, mint["if"])
            self.assertIn(clause, post["if"])


class FastGatesReaderMirrorSeedTest(unittest.TestCase):
    def test_swift_compile_readers_drop_reused_workspace_before_checkout(self) -> None:
        doc = yaml.safe_load(FAST_GATES_WF.read_text(encoding="utf-8"))
        for job_name in ("compile-swift", "compile-swift-tests"):
            steps = doc["jobs"][job_name]["steps"]
            drop_idx = next(i for i, s in enumerate(steps) if s.get("name") == "Drop a reused workspace's repository")
            checkout_idx = next(i for i, s in enumerate(steps) if s.get("name") == "Checkout the reader")
            self.assertLess(drop_idx, checkout_idx, job_name)
            drop = steps[drop_idx]
            self.assertIn("runner.environment == 'self-hosted'", drop["if"])
            self.assertIn("!startsWith(runner.name, 'cmux-runner-pool-')", drop["if"])
            self.assertIn("objects/info/alternates", drop["run"])


if __name__ == "__main__":
    unittest.main()
