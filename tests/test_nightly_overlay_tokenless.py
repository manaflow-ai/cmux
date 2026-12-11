"""Detector: NIGHTLY's cmux-infra overlay step reads cmux's public ci-infra/stable and holds no secret.

The overlay (&ci-infra-scripts, aliased into 29 dispatchable nightly.yml jobs) carried CI_INFRA_READ_TOKEN, so every
one of those jobs received a repo secret with no environment and test_supplychain_security's
"dispatchable jobs with external credentials use environments" stayed red on feat-cmux-next at runner-preflight.
The token was also a one-hour App token a long run kept past its life (nightly run 48409134344, six jobs died on
"could not read Username"). cmux-infra's publish_stable.py already publishes the same scripts/ci to this public
repository's ci-infra/stable branch (RFD 0284), so the step reads that anonymously and needs no token at all.

The behavioural case runs the step's own bash against a local stand-in for the public branch.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
PUBLIC = "https://github.com/manaflow-ai/cmux.git"


def overlay_step() -> dict:
    doc = yaml.load(WF.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    for job in doc["jobs"].values():
        for step in job.get("steps") or []:
            if "cmux-infra's CI scripts" in step.get("name", "") and "run" in step:
                return step
    raise AssertionError("the &ci-infra-scripts step is gone")


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class OverlayTokenless(unittest.TestCase):
    def test_no_nightly_step_reads_the_infra_token(self) -> None:
        self.assertNotIn("CI_INFRA_READ_TOKEN }}", WF.read_text(encoding="utf-8"))

    def test_next_decision_checkout_keeps_the_node_helper(self) -> None:
        doc = yaml.load(WF.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        checkout = next(
            step
            for step in doc["jobs"]["decide"]["steps"]
            if step.get("name") == "Check out the NEXT decision helper"
        )
        patterns = str(checkout["with"]["sparse-checkout"]).split()
        # RFD 0284 step 3 deleted the pin file; the overlay reads ci-stable (vars.CI_INFRA_PIN freezes it).
        self.assertFalse(any(p.endswith(".pin") for p in patterns), patterns)
        self.assertIn("/scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh", patterns)

    def test_overlay_step_holds_no_secret_and_reads_the_public_branch(self) -> None:
        step = overlay_step()
        self.assertNotIn("secrets.", str(step.get("env", {})))
        self.assertIn(PUBLIC, step["run"])
        self.assertIn("refs/heads/ci-infra/stable", step["run"])
        self.assertNotIn("cmux-infra.git", step["run"])
        # Never a git prompt, and every network call is cut by name inside the step's timeout.
        run = step["run"]
        self.assertLess(run.index("GIT_TERMINAL_PROMPT=0"), run.index("git "))
        self.assertIn("alarm", run)

    def test_the_step_lays_the_public_tree_over_each_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            pub = tmp / "pub"
            (pub / "scripts/ci").mkdir(parents=True)
            (pub / "scripts/ci/tool.py").write_text("print('infra')\n")
            (pub / ".cmux-infra-sha").write_text("ab" * 20 + "\n")
            git(tmp, "init", "-q", "-b", "ci-infra/stable", str(pub))
            git(pub, "-c", "user.name=t", "-c", "user.email=t@example.com", "add", "-A")
            git(pub, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "stable")
            ws = tmp / "ws"
            (ws / "scripts/ci").mkdir(parents=True)
            (ws / "scripts/ci/tool.py").write_text("print('stale copy')\n")
            (tmp / "rt").mkdir()
            env_file, summary = tmp / "env", tmp / "summary"
            script = overlay_step()["run"].replace(PUBLIC, f"file://{pub}")
            env = {**os.environ, "GITHUB_WORKSPACE": str(ws), "RUNNER_TEMP": str(tmp / "rt"),
                   "GITHUB_ENV": str(env_file), "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_JOB": "t",
                   "CI_INFRA_PIN": "", "GIT_ALLOW_PROTOCOL": "file",
                   "RUNNER_TOOL_CACHE": str(tmp / "tool-cache"),
                   "GLAEDA_GIT_MIRROR_DIR": str(tmp / "no-mirror"),
                   "CMUX_GIT_MIRROR_LINUX": str(tmp / "no-mirror")}
            out = subprocess.run(["bash", "-c", script], cwd=ws, env=env, capture_output=True, text=True)
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "print('infra')\n")
            self.assertIn("CI_INFRA_SHA=" + "ab" * 20, env_file.read_text())
            self.assertRegex(out.stdout, r"laid over 1 checkout")

    def test_the_step_serves_from_local_git_mirror_without_network(self) -> None:
        # 2026-12-11: resolve-nightly-cmux-tui-client hit a 3-minute GitHub git-fetch timeout (curl 28)
        # in &ci-infra-scripts even when the host already had refs/heads/ci-infra/stable in its local mirror.
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            mirror_dir = tmp / "mirror"
            bare = mirror_dir / "cmux.git"
            seed = tmp / "seed"
            (seed / "scripts/ci").mkdir(parents=True)
            (seed / "scripts/ci/tool.py").write_text("print('from-mirror')\n")
            (seed / ".cmux-infra-sha").write_text("cd" * 20 + "\n")
            git(tmp, "init", "-q", "-b", "ci-infra/stable", str(seed))
            git(seed, "-c", "user.name=t", "-c", "user.email=t@example.com", "add", "-A")
            git(seed, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "stable")
            expected_ref = git(seed, "rev-parse", "HEAD")
            mirror_dir.mkdir(parents=True)
            git(tmp, "clone", "-q", "--bare", str(seed), str(bare))
            (bare / "glaeda-verified").write_text("ok\n")

            ws = tmp / "ws"
            (ws / "scripts/ci").mkdir(parents=True)
            (ws / "scripts/ci/tool.py").write_text("print('stale')\n")
            (tmp / "rt").mkdir()
            env_file, summary = tmp / "env", tmp / "summary"
            # Point PUBLIC at an unreachable URL so any network git call would fail.
            script = overlay_step()["run"].replace(PUBLIC, "http://127.0.0.1:1/unreachable.git")
            env = {**os.environ, "GITHUB_WORKSPACE": str(ws), "RUNNER_TEMP": str(tmp / "rt"),
                   "GITHUB_ENV": str(env_file), "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_JOB": "t",
                   "CI_INFRA_PIN": "", "RUNNER_TOOL_CACHE": str(tmp / "tool-cache"),
                   "GLAEDA_GIT_MIRROR_DIR": str(mirror_dir),
                   "CMUX_GIT_MIRROR_LINUX": str(tmp / "no-linux-mirror")}
            out = subprocess.run(["bash", "-c", script], cwd=ws, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "print('from-mirror')\n")
            self.assertIn("CI_INFRA_SHA=" + "cd" * 20, env_file.read_text())
            self.assertIn("CI_INFRA_REF_SHA=" + expected_ref, env_file.read_text())
            self.assertIn("via mirror", summary.read_text())

    def test_fallback_checkout_is_bounded_by_timeout(self) -> None:
        # Unbounded `g checkout` after `--filter=blob:none` hung on promisor blob fetches until the 3-minute step timeout.
        run = overlay_step()["run"]
        self.assertNotIn("&& g checkout -q --detach FETCH_HEAD", run)


if __name__ == "__main__":
    unittest.main()
