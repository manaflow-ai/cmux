#!/usr/bin/env python3
"""The nightly's producer and signer lay the same ci-infra/stable commit.

Why: run 48757528629 (2026-12-11): nightly-next-build laid cmux-infra 2dd140dd (no R2 handoff publish) and
nightly-next-one laid f02b26f5 (waits for it), because each job resolved the live ref when it started.
Design: cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md. Note:
docs/ci/nightly-workflow-notes/2026-12-11-one-ci-infra-ref-per-run.md.

decide lays cmux-infra with either the networked overlay step (OVERLAY) or the zero-network local one
(LOCAL_OVERLAY, docs/ci/nightly-workflow-notes/2026-12-11-rc-no-cancel-zero-network-early-gates.md). Either
way its `ci-infra-ref` step hands one commit to every hand-off job, and each hand-off job's overlay fetches it.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
OVERLAY = "Run cmux-infra's CI scripts at ci-stable"
LOCAL_OVERLAY = "Use local cmux-infra scripts/ci"
HANDOFF_JOBS = ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge")
RUN_REF = "${{ needs.decide.outputs.ci_infra_ref }}"
A = "a" * 40
B = "b" * 40


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]


def needs(job: dict) -> list[str]:
    value = job.get("needs", [])
    return [value] if isinstance(value, str) else list(value)


def step_named(job: dict, prefix: str) -> dict | None:
    return next((s for s in job.get("steps", []) if str(s.get("name", "")).startswith(prefix)), None)


def overlay_script() -> str:
    """The networked overlay step every hand-off job runs (one script: the jobs share it)."""
    all_jobs = jobs()
    scripts = set()
    for name in HANDOFF_JOBS:
        step = step_named(all_jobs[name], OVERLAY)
        if step is None:
            raise AssertionError(f"{name} has no overlay step")
        scripts.add(step["run"])
    if len(scripts) != 1:
        raise AssertionError("the hand-off jobs run different overlay steps")
    return scripts.pop()


def chosen_ref(**env: str) -> str:
    """Run the overlay step's ref choice (everything before its first network call) and print ref|how."""
    script = overlay_script()
    head = script[: script.index("  fail() {") if "  fail() {" in script else script.index("fail() {")]
    clean = {k: v for k, v in os.environ.items() if k not in ("CI_INFRA_PIN", "CI_INFRA_RUN_REF")}
    out = subprocess.run(["bash", "-c", head + '\nprintf "%s|%s" "$ref" "$how"\n'], env={**clean, **env},
                         capture_output=True, text=True, check=True, timeout=20)
    return out.stdout


def handed_off(mirror: str | None = None, **env: str) -> str:
    """Run decide's ci-infra-ref step and return the sha it writes to GITHUB_OUTPUT ('' for none)."""
    step = next(s for s in jobs()["decide"]["steps"] if s.get("id") == "ci-infra-ref")
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "out"
        out.write_text("")
        clean = {k: v for k, v in os.environ.items() if k not in ("CI_INFRA_PIN", "CI_INFRA_REF_SHA")}
        base = {"GITHUB_OUTPUT": str(out), "GLAEDA_GIT_MIRROR_DIR": mirror or str(Path(tmp) / "no-mirror"),
                "CMUX_GIT_MIRROR_LINUX": str(Path(tmp) / "no-linux-mirror")}
        subprocess.run(["bash", "-c", step["run"]], env={**clean, **base, **env},
                       capture_output=True, text=True, check=True, timeout=20)
        lines = [l for l in out.read_text().splitlines() if l.startswith("sha=")]
        return lines[-1][len("sha="):] if lines else ""


def fake_mirror(tmp: str) -> tuple[str, str]:
    """A bare cmux.git with refs/heads/ci-infra/stable; returns (mirror dir, the branch's commit)."""
    git = Path(tmp) / "cmux.git"
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    run = lambda *a: subprocess.run(["git", f"--git-dir={git}", *a], env=env, capture_output=True,
                                    text=True, check=True, timeout=20).stdout.strip()
    subprocess.run(["git", "init", "-q", "--bare", str(git)], env=env, check=True, timeout=20)
    tree = run("mktree")
    commit = subprocess.run(["git", f"--git-dir={git}", "commit-tree", tree, "-m", "stable"], env=env,
                            input="", capture_output=True, text=True, check=True, timeout=20).stdout.strip()
    run("update-ref", "refs/heads/ci-infra/stable", commit)
    return str(Path(tmp)), commit


class OneRefPerRun(unittest.TestCase):
    def test_live_ref_without_a_run_ref(self):
        self.assertEqual(chosen_ref().split("|")[0], "refs/heads/ci-infra/stable")

    def test_run_ref_is_fetched(self):
        self.assertEqual(chosen_ref(CI_INFRA_RUN_REF=A).split("|")[0], A)

    def test_pin_wins_over_run_ref(self):
        ref, how = chosen_ref(CI_INFRA_PIN=B, CI_INFRA_RUN_REF=A).split("|")
        self.assertEqual((ref, how), (B, "frozen by vars.CI_INFRA_PIN"))

    def test_a_run_ref_that_is_not_a_sha_is_ignored(self):
        for bad in ("refs/heads/main", "pr-head", A[:39], A.upper()):
            self.assertEqual(chosen_ref(CI_INFRA_RUN_REF=bad).split("|")[0], "refs/heads/ci-infra/stable", bad)

    def test_overlay_exports_the_commit_it_laid(self):
        self.assertIn('echo "CI_INFRA_REF_SHA=$ref_sha" >> "$GITHUB_ENV"', overlay_script())

    def test_decide_outputs_the_commit(self):
        decide = jobs()["decide"]
        self.assertEqual(decide["outputs"].get("ci_infra_ref"), "${{ steps.ci-infra-ref.outputs.sha }}")
        names = [str(s.get("name", "")) for s in decide["steps"]]
        ids = [s.get("id") for s in decide["steps"]]
        lays = [i for i, n in enumerate(names) if n.startswith((OVERLAY, LOCAL_OVERLAY))]
        self.assertTrue(lays, "decide lays no cmux-infra scripts/ci")
        self.assertGreater(ids.index("ci-infra-ref"), lays[0], "the output step must follow the overlay step")

    def test_decide_hands_off_the_commit_its_overlay_laid(self):
        with tempfile.TemporaryDirectory() as tmp:
            mirror, stable = fake_mirror(tmp)
            self.assertEqual(handed_off(mirror, CI_INFRA_REF_SHA=A), A)

    def test_decide_reads_ci_infra_stable_from_the_mirror(self):
        with tempfile.TemporaryDirectory() as tmp:
            mirror, stable = fake_mirror(tmp)
            self.assertRegex(stable, r"^[0-9a-f]{40}$")
            self.assertEqual(handed_off(mirror), stable)
            for bad in ("", "refs/heads/main", A[:39], A.upper()):
                self.assertEqual(handed_off(mirror, CI_INFRA_REF_SHA=bad), stable, bad)

    def test_decide_hands_off_nothing_it_cannot_name(self):
        self.assertEqual(handed_off(), "")
        with tempfile.TemporaryDirectory() as tmp:
            mirror, _ = fake_mirror(tmp)
            self.assertEqual(handed_off(mirror, CI_INFRA_PIN=B), "", "a pin decides in each job, not decide")

    def test_handoff_jobs_take_the_run_ref(self):
        all_jobs = jobs()
        for name in HANDOFF_JOBS:
            job = all_jobs[name]
            self.assertIn("decide", needs(job), name)
            self.assertEqual(job.get("env", {}).get("CI_INFRA_RUN_REF"), RUN_REF, name)

    def test_every_job_with_the_run_ref_needs_decide(self):
        for name, job in jobs().items():
            if job.get("env", {}).get("CI_INFRA_RUN_REF"):
                self.assertIn("decide", needs(job), name)


if __name__ == "__main__":
    unittest.main()
