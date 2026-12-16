#!/usr/bin/env python3
"""Unit tests for nightly-next pre-build & build speedups in cmux/scripts/ci/nightly-steps."""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts/ci"
SHADOW_SCRIPT = SCRIPTS / "nightly-steps/decide-shadow-app-input-digest.sh"
TIMEOUT_SH = SCRIPTS / "timeout.sh"
WEB_BUNDLES_SCRIPT = SCRIPTS / "nightly-steps/app-build-web-bundles.sh"
WARM_CHECKOUT_SCRIPT = SCRIPTS / "nightly-steps/warm-checkout.sh"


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
        ["git", *args], cwd=cwd, env=git_env(), check=True, capture_output=True, text=True
    ).stdout.strip()


class ShadowDigestFastMissingCheck(unittest.TestCase):
    def test_uses_cat_file_batch_check_not_full_history_rev_list(self) -> None:
        code = "\n".join(
            l for l in SHADOW_SCRIPT.read_text(encoding="utf-8").splitlines() if not l.lstrip().startswith("#")
        )
        self.assertIn("git cat-file --batch-check", code)
        self.assertNotIn("git rev-list --objects", code)

    def test_fetches_only_missing_ci_blobs_and_runs_digests_in_parallel(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            server, clone = Path(tmp) / "server", Path(tmp) / "clone"
            server.mkdir()
            git("init", "-q", "-b", "main", cwd=server)
            git("config", "uploadpack.allowfilter", "true", cwd=server)
            git("config", "uploadpack.allowanysha1inwant", "true", cwd=server)
            for rel, body in (
                (".github/workflows/nightly.yml", "run: scripts/ci/a.sh\n"),
                ("scripts/ci/a.sh", "echo a\n"),
                ("Sources/App.swift", "app\n"),
            ):
                (server / rel).parent.mkdir(parents=True, exist_ok=True)
                (server / rel).write_text(body)
            git("add", "-A", cwd=server)
            git("commit", "-q", "-m", "one", cwd=server)
            published = git("rev-parse", "HEAD", cwd=server)
            (server / "scripts/ci/a.sh").write_text("echo b\n")
            (server / "Sources/App.swift").write_text("app2\n")
            git("commit", "-q", "-am", "two", cwd=server)
            head = git("rev-parse", "HEAD", cwd=server)

            git("clone", "-q", "--no-checkout", "--filter=blob:none", f"file://{server}", str(clone), cwd=Path(tmp))
            for src in (SHADOW_SCRIPT, TIMEOUT_SH):
                dst = clone / src.relative_to(ROOT)
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dst)
            fake_digest = clone / "scripts/ci/app_input_digest.py"
            fake_digest.write_text(
                "import sys\n"
                "ref = sys.argv[sys.argv.index('--ref') + 1]\n"
                "print('digest-' + ref[:8])\n"
            )
            out = Path(tmp) / "out"
            env = {
                **git_env(),
                "HEAD_SHA": head,
                "PUBLISHED_SHA": published,
                "SHADOW_DIGEST_BUDGET_S": "30",
                "GITHUB_OUTPUT": str(out),
            }
            proc = subprocess.run(
                ["bash", str(clone / SHADOW_SCRIPT.relative_to(ROOT))],
                cwd=clone,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("missing CI blobs in one go", proc.stderr)
            outputs = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
            self.assertEqual(outputs["app_input_digest"], f"digest-{head[:8]}")
            self.assertEqual(outputs["would_reuse"], "false")
            # App blobs remain unfetched.
            missing = set(
                re.findall(
                    r"^\?([0-9a-f]{40})$",
                    git("rev-list", "--objects", "--missing=print", head, published, cwd=clone),
                    re.M,
                )
            )
            self.assertIn(git("rev-parse", f"{head}:Sources/App.swift", cwd=clone), missing)


class WebBundlesHostCache(unittest.TestCase):
    BUNDLE_DIRS = (
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
        "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
        "Resources/markdown-viewer/webviews-app",
    )
    INSPECTOR = "Native/OptChat/optchat-chief/inspector/index.html"

    def _make_repo(self, tmp: Path) -> Path:
        repo = tmp / "repo"
        (repo / "scripts/ci/nightly-steps").mkdir(parents=True)
        (repo / "scripts/cmux-next").mkdir(parents=True)
        shutil.copyfile(WEB_BUNDLES_SCRIPT, repo / "scripts/ci/nightly-steps/app-build-web-bundles.sh")
        (repo / "scripts/ci/store-signing-key.sh").write_text("#!/bin/sh\nexit 0\n")
        (repo / "scripts/ci/store-signing-key.sh").chmod(0o755)
        (repo / "scripts/ci/nightly_inputs.py").write_text("import sys; sys.exit(3)\n")
        (repo / self.INSPECTOR).parent.mkdir(parents=True, exist_ok=True)
        (repo / self.INSPECTOR).write_text("<html>inspector</html>\n")
        builder = repo / "scripts/cmux-next/build-web-bundles.sh"
        builder.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            'echo "$*" >> "$PWD/.build-calls"\n'
            'if [ "${1:-}" = "--from" ]; then\n'
            '  [ -f "$2/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/out.js" ] || exit 1\n'
            '  exit 0\n'
            'fi\n'
            "for d in "
            "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane "
            "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages "
            "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity "
            "Resources/markdown-viewer/webviews-app; do\n"
            '  mkdir -p "$d"\n'
            '  echo built > "$d/out.js"\n'
            "done\n"
        )
        builder.chmod(0o755)
        return repo

    def test_host_cache_miss_then_hit_then_corrupt_recovery_and_cold_bypass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_s:
            tmp = Path(tmp_s)
            repo = self._make_repo(tmp)
            cache_root = tmp / "host-cache"
            runner_temp = tmp / "rt"
            runner_temp.mkdir()
            key = "a" * 64
            base_env = {
                **os.environ,
                "RUNNER_TEMP": str(runner_temp),
                "CMUX_NEXT_WEB_BUNDLES_CACHE": str(cache_root),
                "WEB_BUNDLE_KEY": key,
                "RESTORED": "false",
                "COLD_CACHE": "false",
            }
            # 1. Cold miss: runs --force and populates host cache.
            r1 = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-web-bundles.sh"],
                cwd=repo, env=base_env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL,
            )
            self.assertIn("saved web bundles to host cache", r1.stdout)
            self.assertTrue((cache_root / key / ".complete").is_file())

            # 2. Warm hit: installs via --from without running --force.
            r2 = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-web-bundles.sh"],
                cwd=repo, env=base_env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL,
            )
            self.assertIn("installed the web bundles from the host cache", r2.stdout)

            # 3. Corrupt cache entry: discards and rebuilds with --force.
            (cache_root / key / self.BUNDLE_DIRS[0] / "out.js").unlink()
            r3 = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-web-bundles.sh"],
                cwd=repo, env=base_env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL,
            )
            self.assertIn("failed validation; discarding", r3.stdout)
            self.assertTrue((cache_root / key / self.BUNDLE_DIRS[0] / "out.js").is_file())

            # 4. COLD_CACHE=true bypasses host cache completely.
            r4 = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-web-bundles.sh"],
                cwd=repo, env={**base_env, "COLD_CACHE": "true"}, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL,
            )
            self.assertNotIn("from the host cache", r4.stdout)

            calls = (repo / ".build-calls").read_text().splitlines()
            self.assertEqual(calls, ["--force", f"--from {cache_root / key}", f"--from {cache_root / key}", "--force", "--force"])

    def test_warm_checkout_preserves_webviews_node_modules(self) -> None:
        text = WARM_CHECKOUT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("-e /webviews/node_modules/", text)


if __name__ == "__main__":
    unittest.main()
