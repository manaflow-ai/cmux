#!/usr/bin/env python3
"""Exercise the actual warm nightly checkout with local parent and submodule mirrors."""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

WARM_CHECKOUT_SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/warm-checkout.sh"


def git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
        GIT_AUTHOR_NAME="t",
        GIT_AUTHOR_EMAIL="t@t",
        GIT_COMMITTER_NAME="t",
        GIT_COMMITTER_EMAIL="t@t",
        GIT_TERMINAL_PROMPT="0",
    )
    return env


def git(*args: str, cwd: Path) -> str:
    return subprocess.run(
        ["git", *args], cwd=cwd, env=git_env(), check=True, capture_output=True, text=True, timeout=30
    ).stdout.strip()


class WarmCheckoutLocalObjects(unittest.TestCase):
    def test_fetch_wrappers_run_git_in_the_selected_repository(self):
        script = WARM_CHECKOUT_SCRIPT.read_text()
        start = script.index("retry() {")
        end = script.index('if [ -z "$source" ]', start)
        commands = script[start:end] + """
once git rev-parse --show-toplevel
retry git rev-parse --show-toplevel
"""
        with tempfile.TemporaryDirectory() as temp:
            workspace = Path(temp).resolve()
            stage = workspace / "cold stage"
            stage.mkdir()
            # Both are valid so an invocation in the wrong repo fails the
            # path assertion immediately, without waiting for a retry.
            for repo in (workspace, stage):
                git("init", "-q", cwd=repo)
            helper = WARM_CHECKOUT_SCRIPT.parent.parent / "git_fetch_retry.py"
            for repo in (stage, workspace):
                for fetch_retry in (helper, workspace / "absent"):
                    with self.subTest(repo=repo, helper=fetch_retry):
                        result = subprocess.run(
                            ["bash", "-euc", commands], cwd=workspace, capture_output=True, text=True,
                            env={**git_env(), "git_work": str(repo), "fetch_retry": str(fetch_retry)},
                            timeout=30, check=True,
                        )
                        paths = [line for line in result.stdout.splitlines() if not line.startswith("::warning")]
                        self.assertEqual(paths, [str(repo), str(repo)])

    def test_borrowed_objects_and_resident_submodules_need_no_fetch_or_url_map(self):
        with tempfile.TemporaryDirectory() as tmp_s:
            tmp = Path(tmp_s)
            origin, child, ws = (tmp / name for name in ("origin", "child", "ws"))
            runner, bin_dir, mirrors = (tmp / name for name in ("runner", "bin", "mirrors"))
            for directory in (origin, child, ws, runner, bin_dir, mirrors):
                directory.mkdir()
            url = "https://github.com/example/submodule.git"
            git("init", "-q", "-b", "main", cwd=child)
            (child / "value").write_text("pinned child\n", encoding="utf-8")
            git("add", "-A", cwd=child)
            git("commit", "-qm", "child", cwd=child)
            child_sha = git("rev-parse", "HEAD", cwd=child)
            git("init", "-q", "-b", "main", cwd=origin)
            git("-c", "protocol.file.allow=always", "submodule", "add", str(child), "dep", cwd=origin)
            git("config", "-f", ".gitmodules", "submodule.dep.url", url, cwd=origin)
            (origin / "main").write_text("pinned parent\n", encoding="utf-8")
            git("add", "-A", cwd=origin)
            git("commit", "-qm", "parent", cwd=origin)
            sha = git("rev-parse", "HEAD", cwd=origin)
            mirror = mirrors / "cmux.git"
            submirror = mirrors / "submodules/child.git"
            submirror.parent.mkdir()
            git("clone", "-q", "--mirror", str(origin), str(mirror), cwd=tmp)
            git("clone", "-q", "--mirror", str(child), str(submirror), cwd=tmp)
            git("--git-dir", str(submirror), "config", "glaeda.url", url, cwd=tmp)
            (mirror / "glaeda-verified").touch()
            script = tmp / "step.sh"
            shutil.copyfile(WARM_CHECKOUT_SCRIPT, script)
            real_git = shutil.which("git")
            self.assertIsNotNone(real_git)
            shim = bin_dir / "git"
            shim.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$GIT_CALLS"\nexec "$REAL_GIT" "$@"\n',
                encoding="utf-8",
            )
            shim.chmod(0o755)
            calls = tmp / "git-calls"
            env = {
                **git_env(),
                "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
                "REAL_GIT": real_git,
                "GIT_CALLS": str(calls),
                "GITHUB_WORKSPACE": str(ws),
                "RUNNER_TEMP": str(runner),
                "BUILD_SHA": sha,
                "WORKFLOW_SHA": sha,
                "REPO_URL": (tmp / "missing-origin").as_uri(),
                "GITHUB_SERVER_URL": "https://github.com",
                "GLAEDA_GIT_MIRROR_DIR": str(mirrors),
                "FETCH_TOKEN": "fixture",
                "CHECKOUT_MIRROR_WAIT_SECONDS": "0",
                "CHECKOUT_FETCH_BACKOFF_SECONDS": "0",
                "GLAEDA_GIT_MIRROR_TOOL": str(tmp / "no-mirror-tool"),
            }

            def run():
                calls.write_text("", encoding="utf-8")
                result = subprocess.run(["bash", str(script)], cwd=tmp, env=env,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(git("rev-parse", "HEAD", cwd=ws), sha)
                self.assertEqual(git("rev-parse", "HEAD", cwd=ws / "dep"), child_sha)
                self.assertEqual((ws / "dep/value").read_text(encoding="utf-8"), "pinned child\n")
                self.assertIn("using borrowed mirror objects without a fetch", result.stdout)
                trace = calls.read_text(encoding="utf-8").splitlines()
                self.assertFalse(any(" fetch " in (" " + line + " ") for line in trace), trace)
                return result.stdout, trace

            # Empty slot: the offline submodule clone refuses HTTPS, so resolve the
            # local mirror and run the unchanged authenticated fallback.
            cold, cold_calls = run()
            self.assertIn("from the fleet mirror", cold)
            self.assertTrue(any("--git-dir=" in line and "--work-tree=" + str(ws) in line
                                and " checkout " in line for line in cold_calls), cold_calls)
            self.assertTrue(any("config --blob" in line for line in cold_calls), cold_calls)
            self.assertTrue(any("submodule update --init --force --depth=1" in line for line in cold_calls))

            # Repeat on the same slot. No mirror enumeration and no fallback.
            warm, warm_calls = run()
            self.assertIn("updated submodules from local objects", warm)
            self.assertFalse(any("config --blob" in line for line in warm_calls), warm_calls)
            self.assertFalse(any("submodule update --init --force --depth=1" in line for line in warm_calls))


if __name__ == "__main__":
    unittest.main()
