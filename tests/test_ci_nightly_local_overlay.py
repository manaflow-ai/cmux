#!/usr/bin/env python3
"""Verify nightly.yml's &ci-infra-scripts-local prefers the live local git mirror over stale tool-cache copies.

After cmux#79728 removed network ci-infra-overlay downloads from nightly.yml, pre-existing
$RUNNER_TOOL_CACHE/cmux-ci-infra/* directories on fleet Macs stopped refreshing while
/Users/Shared/cmux-build-fleet/git/cmux.git refs/heads/ci-infra/stable stayed live via
glaeda-git-mirror. Preferring the local git mirror before the stale tool-cache prevents
decide/pick-nightly-build-runner/shadow-release-publisher from overlaying day-old scripts.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"


def extract_local_overlay_script() -> str:
    lines = NIGHTLY.read_text().splitlines()
    start = None
    for idx, line in enumerate(lines):
        if "&ci-infra-scripts-local" in line:
            start = idx
            break
    if start is None:
        raise AssertionError("&ci-infra-scripts-local anchor not found in nightly.yml")
    run_idx = None
    for idx in range(start, min(len(lines), start + 20)):
        if lines[idx].strip() == "run: |":
            run_idx = idx
            break
    if run_idx is None:
        raise AssertionError("run: | block not found under &ci-infra-scripts-local")
    body: list[str] = []
    indent = None
    for line in lines[run_idx + 1 :]:
        if not line.strip():
            body.append("")
            continue
        lead = len(line) - len(line.lstrip(" "))
        if indent is None:
            indent = lead
        if lead < indent:
            break
        body.append(line[indent:])
    return "\n".join(body) + "\n"


def make_bare_mirror(mirror_dir: Path, sha: str, marker: str) -> None:
    src = mirror_dir.parent / "mirror-src"
    src.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", str(src)], check=True)
    subprocess.run(["git", "-C", str(src), "config", "user.email", "ci@example.com"], check=True)
    subprocess.run(["git", "-C", str(src), "config", "user.name", "CI"], check=True)
    (src / "scripts" / "ci").mkdir(parents=True, exist_ok=True)
    (src / "scripts" / "ci" / "probe.sh").write_text(f"echo {marker}\n")
    (src / ".cmux-infra-sha").write_text(f"{sha}\n")
    subprocess.run(["git", "-C", str(src), "add", "."], check=True)
    subprocess.run(["git", "-C", str(src), "commit", "-q", "-m", "ci-infra stable"], check=True)
    subprocess.run(["git", "-C", str(src), "branch", "-M", "ci-infra/stable"], check=True)
    subprocess.run(["git", "clone", "-q", "--bare", str(src), str(mirror_dir)], check=True)


def run_decide(ws: Path, env: dict[str, str], ref: str = "refs/heads/nightly-next") -> subprocess.CompletedProcess:
    # The workflow now calls a checkout-relative script. Run it in the fixture,
    # never from the developer's workspace.
    rel = Path("scripts/ci/nightly-steps/use-local-cmux-infra.sh")
    (ws / rel).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / rel, ws / rel)
    env = dict(env, GITHUB_JOB="decide", GITHUB_REF=ref, GIT_ALLOW_PROTOCOL="file")
    return subprocess.run(["bash", "-eo", "pipefail", "-c", extract_local_overlay_script()], cwd=ws,
                          env=env, capture_output=True, text=True, check=True, timeout=15)


class NightlyLocalOverlayPrecedenceTest(unittest.TestCase):
    def test_decide_prefers_the_mirror_to_a_stale_install_and_pins_what_it_read(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws, host, mirror = root / "ws", root / "host", root / "git"
            for path, text in ((ws, "checked-in"), (host, "old install")):
                (path / "scripts/ci").mkdir(parents=True)
                (path / "scripts/ci/probe.sh").write_text(text)
            (host / ".cmux-infra-sha").write_text("b" * 40)
            mirror.mkdir()
            make_bare_mirror(mirror / "cmux.git", "a" * 40, "fresh")
            commit = subprocess.check_output(["git", "-C", str(mirror / "cmux.git"), "rev-parse",
                                              "refs/heads/ci-infra/stable"], text=True).strip()
            out = root / "github.env"
            env = dict(PATH=os.environ["PATH"], HOME=tmp, GITHUB_WORKSPACE=str(ws), GITHUB_ENV=str(out),
                       RUNNER_TEMP=tmp, RUNNER_TOOL_CACHE=tmp, CMUX_INFRA_LOCAL_DIR=str(host),
                       GLAEDA_GIT_MIRROR_DIR=str(mirror), CI_INFRA_PIN="")
            run_decide(ws, env)
            self.assertEqual((ws / "scripts/ci/probe.sh").read_text(), "echo fresh\n")
            self.assertIn("CI_INFRA_SHA=" + "a" * 40, out.read_text().splitlines())
            self.assertIn("CI_INFRA_REF_SHA=" + commit, out.read_text().splitlines())

            out.write_text("")
            run_decide(ws, env, ref="refs/heads/rc/1.0")
            self.assertEqual((ws / "scripts/ci/probe.sh").read_text(), "old install")
            self.assertNotIn("CI_INFRA_REF_SHA=", out.read_text())

            out.write_text("")
            (ws / "scripts/ci/probe.sh").write_text("checked-in")
            run_decide(ws, dict(env, CI_INFRA_PIN="c" * 40))
            self.assertEqual((ws / "scripts/ci/probe.sh").read_text(), "checked-in")
            self.assertEqual(out.read_text(), "")

            env["GLAEDA_GIT_MIRROR_DIR"] = str(root / "absent")
            run_decide(ws, env)
            self.assertEqual((ws / "scripts/ci/probe.sh").read_text(), "old install")
            self.assertNotIn("CI_INFRA_REF_SHA=", out.read_text())

    def test_local_git_mirror_beats_stale_tool_cache(self) -> None:
        stale_sha = "1" * 40
        fresh_sha = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "workspace"
            (ws / "scripts" / "ci").mkdir(parents=True)
            (ws / "scripts" / "ci" / "probe.sh").write_text("echo in-tree\n")

            tool_cache = root / "tool-cache"
            stale_entry = tool_cache / "cmux-ci-infra" / stale_sha
            (stale_entry / "scripts" / "ci").mkdir(parents=True)
            (stale_entry / "scripts" / "ci" / "probe.sh").write_text("echo stale-tool-cache\n")
            (stale_entry / ".cmux-infra-sha").write_text(f"{stale_sha}\n")
            (stale_entry / ".complete").write_text("ok\n")

            mirror_root = root / "git-mirror"
            mirror_root.mkdir()
            make_bare_mirror(mirror_root / "cmux.git", fresh_sha, "fresh-mirror")

            gh_env = root / "github.env"
            gh_env.write_text("")
            env = dict(
                os.environ,
                GITHUB_WORKSPACE=str(ws),
                GITHUB_ENV=str(gh_env),
                RUNNER_TEMP=str(root / "tmp"),
                RUNNER_TOOL_CACHE=str(tool_cache),
                CMUX_INFRA_LOCAL_DIR=str(root / "absent-host-install"),
                GLAEDA_GIT_MIRROR_DIR=str(mirror_root),
                CI_INFRA_PIN="",
            )
            (root / "tmp").mkdir()
            proc = run_decide(ws, env)
            self.assertIn("local git mirror", proc.stdout)
            self.assertIn("fresh-mirror", (ws / "scripts" / "ci" / "probe.sh").read_text())
            self.assertIn(f"CI_INFRA_SHA={fresh_sha}", gh_env.read_text())

    def test_falls_back_to_tool_cache_when_mirror_absent(self) -> None:
        cache_sha = "2" * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "workspace"
            (ws / "scripts" / "ci").mkdir(parents=True)
            (ws / "scripts" / "ci" / "probe.sh").write_text("echo in-tree\n")

            tool_cache = root / "tool-cache"
            entry = tool_cache / "cmux-ci-infra" / cache_sha
            (entry / "scripts" / "ci").mkdir(parents=True)
            (entry / "scripts" / "ci" / "probe.sh").write_text("echo from-tool-cache\n")
            (entry / ".cmux-infra-sha").write_text(f"{cache_sha}\n")
            (entry / ".complete").write_text("ok\n")

            gh_env = root / "github.env"
            gh_env.write_text("")
            env = dict(
                os.environ,
                GITHUB_WORKSPACE=str(ws),
                GITHUB_ENV=str(gh_env),
                RUNNER_TEMP=str(root / "tmp"),
                RUNNER_TOOL_CACHE=str(tool_cache),
                CMUX_INFRA_LOCAL_DIR=str(root / "absent-host-install"),
                GLAEDA_GIT_MIRROR_DIR=str(root / "absent-mirror"),
                CI_INFRA_PIN="",
            )
            (root / "tmp").mkdir()
            proc = run_decide(ws, env)
            self.assertIn("local tool-cache", proc.stdout)
            self.assertIn("from-tool-cache", (ws / "scripts" / "ci" / "probe.sh").read_text())
            self.assertIn(f"CI_INFRA_SHA={cache_sha}", gh_env.read_text())


if __name__ == "__main__":
    unittest.main()
