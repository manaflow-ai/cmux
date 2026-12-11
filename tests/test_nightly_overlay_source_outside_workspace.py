#!/usr/bin/env python3
"""Detector: NIGHTLY's &ci-infra-scripts overlay takes scripts/ci from cmux-infra (ci-infra/stable), never the workspace.

#79754 (2026-12-10) made the overlay copy $GITHUB_WORKSPACE/scripts/ci and .github/ci-infra.pin onto the checkouts.
That copy is the pinned scripts/ci tree (pin 12b552dc, hundreds of cmux-infra commits behind ci-infra/stable) and it
has no nightly-steps/ at all, so the overlay was a no-op: decide's sparse checkout has no .github/ci-infra.pin, the
step exited early, and `bash scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh` died on exit 127
(nightly-next runs 48681289163, 48681446450). RFD 0284: CI reads cmux-infra at ci-infra/stable.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"


PUBLIC = "https://github.com/manaflow-ai/cmux.git"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def overlay_script() -> str:
    doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
    for job in doc["jobs"].values():
        for step in job.get("steps", []) or []:
            if isinstance(step, dict) and str(step.get("name", "")).startswith("Run cmux-infra's CI scripts"):
                return step["run"]
    raise AssertionError("the &ci-infra-scripts step is gone from nightly.yml")


class OverlaySourceOutsideWorkspace(unittest.TestCase):
    def test_source_is_ci_infra_stable_not_the_workspace(self) -> None:
        run = overlay_script()
        self.assertIn("ci-infra/stable", run, "the overlay must read cmux-infra's ci-infra/stable")
        self.assertNotRegex(
            run,
            r'src="\$GITHUB_WORKSPACE/scripts/ci"',
            "copying the workspace's own scripts/ci onto itself overlays nothing",
        )
        self.assertNotIn(".github/ci-infra.pin", run, "a sparse checkout (decide) has no pin file; RFD 0284 drops it")

    def test_nightly_steps_called_in_tree_are_covered(self) -> None:
        text = WF.read_text(encoding="utf-8")
        called = sorted(set(re.findall(r"bash (?:\./)?scripts/ci/nightly-steps/([\w.-]+\.sh)", text)))
        missing = [c for c in called if not (ROOT / "scripts/ci/nightly-steps" / c).exists()]
        if missing:
            # Those scripts exist only in cmux-infra: the overlay must fetch them.
            self.assertIn("fetch", overlay_script(), f"nightly.yml calls {missing[:3]} that only cmux-infra carries")

    def test_one_download_per_stable_commit(self) -> None:
        """Leo: "it downloads EVEYR SINGLE TIME": a second job on the runner at the same ci-infra/stable commit
        reads the runner's cache (no fetch), and a moved ci-infra/stable is fetched again."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            pub = tmp / "pub"
            (pub / "scripts/ci").mkdir(parents=True)
            (pub / "scripts/ci/tool.py").write_text("v1\n")
            (pub / ".cmux-infra-sha").write_text("ab" * 20 + "\n")
            ident = ("-c", "user.name=t", "-c", "user.email=t@example.com")
            git(tmp, "init", "-q", "-b", "ci-infra/stable", str(pub))
            git(pub, *ident, "add", "-A")
            git(pub, *ident, "commit", "-qm", "v1")
            log = tmp / "calls"
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            real_git = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True).stdout.strip()
            (bin_dir / "git").write_text(
                "#!/bin/bash\n"
                f'[ -n "$OVERLAY_TEST_SEEN" ] || for a; do [ "$a" = --depth=1 ] && echo "fetch $*" >> "{log}"; done; export OVERLAY_TEST_SEEN=1\n'
                f'exec {real_git} "$@"\n')
            (bin_dir / "git").chmod(0o755)
            script = overlay_script().replace(PUBLIC, f"file://{pub}")

            def job(n: int) -> str:
                ws = tmp / f"ws{n}"
                (ws / "scripts/ci").mkdir(parents=True)
                (ws / "scripts/ci/tool.py").write_text("stale in-tree copy\n")
                (tmp / f"rt{n}").mkdir()
                env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "GITHUB_WORKSPACE": str(ws),
                       "RUNNER_TEMP": str(tmp / f"rt{n}"), "RUNNER_TOOL_CACHE": str(tmp / "tool-cache"),
                       "GITHUB_ENV": str(tmp / f"env{n}"), "GITHUB_STEP_SUMMARY": str(tmp / f"sum{n}"),
                       "CI_INFRA_PIN": "", "GIT_ALLOW_PROTOCOL": "file",
                       "GLAEDA_GIT_MIRROR_DIR": str(tmp / "no-mirror"),
                       "CMUX_GIT_MIRROR_LINUX": str(tmp / "no-mirror")}
                out = subprocess.run(["bash", "-c", script], cwd=ws, env=env, capture_output=True, text=True)
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                self.assertNotIn("in-tree scripts/ci", out.stdout + out.stderr)
                return (ws / "scripts/ci/tool.py").read_text()

            fetches = lambda: len(log.read_text().splitlines()) if log.exists() else 0  # noqa: E731
            self.assertEqual(job(1), "v1\n")
            self.assertEqual(fetches(), 1, log.read_text() + str(list((tmp / "rt1").glob("**/fetch.err"))))
            self.assertEqual(job(2), "v1\n")
            self.assertEqual(fetches(), 1, "the second job at the same commit downloaded again")
            self.assertIn("via cache", (tmp / "sum2").read_text())
            (pub / "scripts/ci/tool.py").write_text("v2\n")
            git(pub, *ident, "commit", "-qam", "v2")
            self.assertEqual(job(3), "v2\n")
            self.assertEqual(fetches(), 2, "a moved ci-infra/stable must be fetched")


if __name__ == "__main__":
    unittest.main()
