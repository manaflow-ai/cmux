#!/usr/bin/env python3
"""nightly-source.sh mirror() fetches only the commit delta when the host mirror has history but lacks the tip."""
from __future__ import annotations

import multiprocessing.util
import os
import sys
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-source.sh"


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True, env=env).stdout.strip()


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_NSMD_TPL: tuple[Path, str, str] | None = None
_NSMD_TPL_PID: int | None = None


def _ensure_nsmd_tpl() -> tuple[Path, str, str]:
    global _NSMD_TPL, _NSMD_TPL_PID
    if _NSMD_TPL is not None and _NSMD_TPL[0].exists():
        return _NSMD_TPL
    tpl = Path(tempfile.mkdtemp(prefix="nsmd-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    base_repo = tpl / "base_repo"
    base_repo.mkdir()
    git(base_repo, "init", "-q", "--template=")
    for rel, body in {
        "README": "base",
        "big.bin": "B" * 200_000,
        "cmux-next-ios/verify/big.png": "media",
        "cmux-next-ios/app/a.swift": "app",
    }.items():
        (base_repo / rel).parent.mkdir(parents=True, exist_ok=True)
        (base_repo / rel).write_text(body, encoding="utf-8")
    git(base_repo, "add", "-A")
    git(base_repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "base")
    base_blob = git(base_repo, "rev-parse", "HEAD:big.bin")
    mirror = tpl / "mirror-behind.git"
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "clone", "-q", "--bare", str(base_repo), str(mirror)], check=True, env=env)
    (base_repo / "README").write_text("rc-tip", encoding="utf-8")
    git(base_repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "rc-tip")
    rc_sha = git(base_repo, "rev-parse", "HEAD")
    origin = tpl / "origin.git"
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "clone", "-q", "--bare", str(base_repo), str(origin)], check=True, env=env)
    git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
    git(origin, "config", "uploadpack.allowReachableSHA1InWant", "true")
    shutil.rmtree(base_repo, ignore_errors=True)
    _NSMD_TPL = (tpl, base_blob, rc_sha)
    _NSMD_TPL_PID = owner_pid
    return _NSMD_TPL


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_nsmd_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


class NightlySourceMirrorDeltaTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def run_script(
        self, *args: str, workspace: Path, out: Path | None = None, extra_env: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        env = {
            **os.environ,
            "GITHUB_WORKSPACE": str(workspace),
            "GIT_NO_LAZY_FETCH": "1",
            "GITHUB_SERVER_URL": "https://example.invalid",
            "GITHUB_REPOSITORY": "o/r",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        if extra_env:
            env.update(extra_env)
        env.pop("GITHUB_OUTPUT", None)
        if out:
            env["GITHUB_OUTPUT"] = str(out)
        return subprocess.run(["bash", *args], env=env, capture_output=True, text=True)

    def files(self, ws: Path) -> set[str]:
        return {str(p.relative_to(ws)) for p in ws.rglob("*") if p.is_file() and ".git" not in p.parts}

    def test_mirror_fetches_only_delta_when_mirror_has_history_but_lacks_commit(self) -> None:
        tpl, base_blob, rc_sha = _ensure_nsmd_tpl()
        mirror = self.tmp / "mirror-behind.git"
        origin = self.tmp / "origin.git"
        shutil.copytree(tpl / "mirror-behind.git", mirror)
        shutil.copytree(tpl / "origin.git", origin)

        ws, out = self.tmp / "ws_delta", self.tmp / "out_delta"
        done = self.run_script(
            str(SCRIPT), "mirror", rc_sha, str(mirror),
            workspace=ws, out=out,
            extra_env={"GITHUB_SERVER_URL": f"file://{self.tmp}", "GITHUB_REPOSITORY": "origin.git"},
        )
        self.assertEqual(done.returncode, 0, f"stdout={done.stdout}\nstderr={done.stderr}")
        self.assertEqual(out.read_text().strip(), "ok=true")
        self.assertIn("github.com git fetches this job: 1 (incremental delta over host git mirror)", done.stdout)
        self.assertEqual(git(ws, "rev-parse", "HEAD"), rc_sha)
        self.assertEqual((ws / "README").read_text(), "rc-tip")
        self.assertEqual(self.files(ws), {"README", "big.bin", "cmux-next-ios/app/a.swift"})
        self.assertEqual((ws / ".git/objects/info/alternates").read_text().split(), [f"{mirror}/objects"])
        local_objs = subprocess.run(
            ["git", "rev-list", "--objects", "--all"], cwd=ws, check=True, capture_output=True, text=True
        )
        self.assertIn(base_blob, local_objs.stdout)
        local_bytes = sum(
            f.stat().st_size for f in (ws / ".git/objects").rglob("*") if f.is_file() and f.name != "alternates"
        )
        self.assertLess(local_bytes, 50_000, f"delta fetch copied base history ({local_bytes} bytes)")

    def test_mirror_delta_fetch_failure_cleans_up(self) -> None:
        tpl, _, missing_sha = _ensure_nsmd_tpl()
        mirror = self.tmp / "mirror-offline.git"
        shutil.copytree(tpl / "mirror-behind.git", mirror)

        ws, out = self.tmp / "ws_offline", self.tmp / "out_offline"
        done = self.run_script(
            str(SCRIPT), "mirror", missing_sha, str(mirror),
            workspace=ws, out=out,
            extra_env={"GITHUB_SERVER_URL": f"file://{self.tmp}/no-such", "GITHUB_REPOSITORY": "missing.git"},
        )
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse(out.exists())
        self.assertFalse((ws / ".git").exists())

    def test_empty_mirror_fails_without_network(self) -> None:
        mirror, ws, out = self.tmp / "empty.git", self.tmp / "ws_empty", self.tmp / "out_empty"
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template=", "--bare", str(mirror)], check=True)
        done = self.run_script(str(SCRIPT), "mirror", "0" * 40, str(mirror), workspace=ws, out=out)
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse(out.exists())
        self.assertFalse((ws / ".git").exists())


_TOOLS = str(ROOT.parent / "tools")
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)
import parallel_unittest  # noqa: E402
parallel_unittest.install_module_pool(__name__, serial_env="CMUX_TEST_NIGHTLY_SOURCE_MIRROR_DELTA_SERIAL", chunksize=1)


if __name__ == "__main__":
    unittest.main(verbosity=1)
