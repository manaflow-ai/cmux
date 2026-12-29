#!/usr/bin/env python3
"""The warm checkout keeps cmux-infra's scripts/ci over the workspace (nightly run 48388771012, 12-09).

cmux-infra#3673/#3676 never ran there: warm-checkout.sh's `git clean` + `reset --hard` put cmux's pinned scripts/ci
back after the overlay step, so app-build-release.sh ran the pre-fix preflight and the CCmuxAppFFI checksum error stood.

Run: cmux-ci test -- python3 tests/test_warm_checkout_relays_infra_overlay.py (bash and git only).
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest.mock
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS = ROOT / "scripts/ci/nightly-steps"
SHA = "a" * 40


def git(cwd: Path, *args: str) -> None:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "user.email=t@t", "-c", "user.name=t", *args], cwd=cwd, check=True, capture_output=True, env=env)


class Relay(unittest.TestCase):
    def setUp(self) -> None:
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        self._t = tempfile.TemporaryDirectory()
        self.addCleanup(self._t.cleanup)
        t = Path(self._t.name)
        self.ws, self.tmp = t / "ws", t / "tmp"
        self.tool = self.ws / ".publish-tooling"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.tool / "scripts/ci").mkdir(parents=True)
        self.tmp.mkdir()
        # .publish-tooling: the workflow commit's scripts, committed, then cmux-infra's laid over them.
        for name in ("spm_artifact_preflight.py", "same.sh"):
            (self.tool / "scripts/ci" / name).write_text("pinned\n")
        git(self.tool, "init", "-q")
        git(self.tool, "add", "-A")
        git(self.tool, "commit", "-qm", "workflow commit")
        (self.tool / "scripts/ci/spm_artifact_preflight.py").write_text("fixed\n")
        (self.tool / "scripts/ci/new_in_infra.py").write_text("new\n")
        # The workspace after the warm checkout: the build sha's pinned copies, and a file only cmux has.
        for name in ("spm_artifact_preflight.py", "same.sh"):
            (self.ws / "scripts/ci" / name).write_text("pinned\n")
        (self.ws / "scripts/ci/cmux_only.sh").write_text("cmux\n")

    def run_relay(self, **env: str) -> subprocess.CompletedProcess:
        e = {**os.environ, "GITHUB_WORKSPACE": str(self.ws), "RUNNER_TEMP": str(self.tmp)}
        e.pop("CI_INFRA_SHA", None)
        e.pop("CI_INFRA_RUN_REF", None)
        e.pop("GITHUB_ENV", None)
        e.update(env)
        return subprocess.run(["bash", str(STEPS / "relay-infra-overlay.sh")], env=e, text=True,
                              capture_output=True, check=True, stdin=subprocess.DEVNULL, timeout=300)

    def read(self, rel: str) -> str:
        return (self.ws / rel).read_text()

    def test_infras_files_go_back_over_the_workspace(self) -> None:
        r = self.run_relay(CI_INFRA_SHA=SHA)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "fixed\n")
        self.assertEqual(self.read("scripts/ci/new_in_infra.py"), "new\n")
        self.assertEqual(self.read("scripts/ci/cmux_only.sh"), "cmux\n")
        self.assertEqual(self.read("scripts/ci/same.sh"), "pinned\n")
        self.assertIn("infra overlay re-laid after the warm checkout: 2 file(s)", r.stdout)

    def test_a_job_with_no_overlay_is_left_alone(self) -> None:
        r = self.run_relay()
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")
        self.assertNotIn("::warning", r.stdout)

    def test_a_tooling_dir_that_is_not_git_warns_by_name(self) -> None:
        subprocess.run(["mv", str(self.tool / ".git"), str(self.tmp / "gone")], check=True)
        r = self.run_relay(CI_INFRA_SHA=SHA)
        self.assertIn("::warning title=infra overlay lost::", r.stdout)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")


    def test_a_tooling_dir_with_no_git_relays_against_the_workflow_commit(self) -> None:
        # The host-mirror checkout serves .publish-tooling with no .git (keep-git: false). `git status` there read the
        # workspace's repository and listed nothing, so every warm checkout warned "infra overlay lost ... in no file"
        # (nightly runs 48514857455, 48537218588 and others, 12-10). The workflow commit is read from the workspace.
        git(self.tool, "rev-parse", "HEAD")
        sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.tool, text=True, capture_output=True,
                             check=True).stdout.strip()
        subprocess.run(["mv", str(self.tool / ".git"), str(self.ws / ".git")], check=True)
        r = self.run_relay(CI_INFRA_SHA=SHA, GITHUB_SHA=sha, GLAEDA_GIT_MIRROR_DIR=str(self.tmp / "none"))
        self.assertNotIn("::warning", r.stdout)
        self.assertIn("infra overlay re-laid after the warm checkout: 2 file(s)", r.stdout)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "fixed\n")
        self.assertEqual(self.read("scripts/ci/same.sh"), "pinned\n")

    def test_ci_infra_run_ref_lays_overlay_onto_publish_tooling_and_workspace_when_ci_infra_sha_unset(self) -> None:
        # nightly-next-one sets CI_INFRA_RUN_REF (from decide) without running *ci-infra-scripts-local before
        # warm-checkout.sh, leaving CI_INFRA_SHA unset and .publish-tooling/scripts/ci on stale cmux copies
        # (breaking macos_matrix_gate.py artifact-consumer-skipped on runs 49173658464 and 49197940015).
        mirror_root = self.tmp / "mirror-root"
        src_repo = self.tmp / "stable-src"
        (src_repo / "scripts/ci").mkdir(parents=True)
        (src_repo / "scripts/ci/macos_matrix_gate.py").write_text("has_artifact_consumer_skipped\n")
        (src_repo / "scripts/ci/spm_artifact_preflight.py").write_text("from_run_ref\n")
        infra_sha = "b" * 40
        (src_repo / ".cmux-infra-sha").write_text(f"{infra_sha}\n")
        git(src_repo, "init", "-q")
        git(src_repo, "add", "-A")
        git(src_repo, "commit", "-qm", "ci-infra stable snapshot")
        run_ref = subprocess.run(["git", "rev-parse", "HEAD"], cwd=src_repo, text=True, capture_output=True,
                                 check=True).stdout.strip()
        mirror_root.mkdir()
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "clone", "--bare", "-q", str(src_repo), str(mirror_root / "cmux.git")], check=True)
        gh_env = self.tmp / "github.env"
        gh_env.write_text("")

        r = self.run_relay(CI_INFRA_RUN_REF=run_ref, GLAEDA_GIT_MIRROR_DIR=str(mirror_root), GITHUB_ENV=str(gh_env))
        self.assertNotIn("::warning", r.stdout)
        self.assertIn("overlaid 2 scripts/ci dir(s)", r.stdout)
        self.assertEqual((self.tool / "scripts/ci/macos_matrix_gate.py").read_text(), "has_artifact_consumer_skipped\n")
        self.assertEqual(self.read("scripts/ci/macos_matrix_gate.py"), "has_artifact_consumer_skipped\n")
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "from_run_ref\n")
        self.assertEqual(self.read("scripts/ci/cmux_only.sh"), "cmux\n")
        self.assertIn(f"CI_INFRA_SHA={infra_sha}\n", gh_env.read_text())

    def test_missing_or_invalid_ci_infra_run_ref_warns_without_failing(self) -> None:
        r_bad = self.run_relay(CI_INFRA_RUN_REF="not-a-sha", GLAEDA_GIT_MIRROR_DIR=str(self.tmp / "none"))
        self.assertIn("::warning title=infra overlay lost::", r_bad.stdout)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")

        r_miss = self.run_relay(CI_INFRA_RUN_REF="c" * 40, GLAEDA_GIT_MIRROR_DIR=str(self.tmp / "none"))
        self.assertIn("::warning title=infra overlay lost::", r_miss.stdout)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")

class Wiring(unittest.TestCase):
    def test_the_warm_checkout_calls_it_after_the_reset(self) -> None:
        text = (STEPS / "warm-checkout.sh").read_text()
        self.assertIn("relay-infra-overlay.sh", text)
        self.assertLess(text.index('git reset -q --hard "$BUILD_SHA"'), text.index("relay-infra-overlay.sh"))



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_WARM_CHECKOUT_RELAYS_INFRA_OVERLAY_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
