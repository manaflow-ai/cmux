#!/usr/bin/env python3
"""web-bundle-matrix.sh: its jobs share the prelude's node_modules and never install it again.

The jobs run side by side on one webviews/node_modules. webviews_install (scripts/cmux-next/lib/webviews-install.sh)
forces `bun install --force` on a node_modules without its install key, and a forced install unlinks every package
while it relinks them. From cmux #78681 on, the inspector and webviews-app jobs did that beside bundle:agent-pane and
the type check: fast gates went red on every feat-cmux-next pull request with `new _lruCache` is not a constructor
(@babel/helper-compilation-targets' nested lru-cache gone) and TS2307 for happy-dom, @milkdown/kit and monaco-editor
(runs 48438119883, 48447095653). CMUX_WEB_BUNDLES_PREPARED=1 tells a job's script the install, page strings and
protocol code are done, as build-web-bundles.sh does for the builders it starts."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).parents[1]
MATRIX = ROOT / "scripts/ci/web-bundle-matrix.sh"


class JobsShareThePreludesInstall(unittest.TestCase):
    def test_every_job_runs_with_the_prelude_marked_done(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "scripts/ci").mkdir(parents=True)
        (tmp / "scripts/cmux-next").mkdir(parents=True)
        (tmp / "webviews").mkdir()
        (tmp / "scripts/ci/web-bundle-matrix.sh").write_text(MATRIX.read_text(encoding="utf-8"), encoding="utf-8")
        seen = tmp / "seen"
        inspector = tmp / "scripts/cmux-next/build-optchat-inspector-web.sh"
        inspector.write_text(f'#!/bin/sh\necho "${{CMUX_WEB_BUNDLES_PREPARED:-unset}}" > "{seen}"\n')
        inspector.chmod(0o755)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "bun").write_text("#!/bin/sh\nexit 0\n")
        (bin_dir / "bun").chmod(0o755)
        names = subprocess.run(["bash", str(MATRIX), "--list"], capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout
        jobs = [line.split("\t")[0] for line in names.splitlines() if line.strip()]
        self.assertIn("inspector", jobs)
        skips = [arg for job in jobs if job != "inspector" for arg in ("--skip", job)]
        env = {k: v for k, v in os.environ.items() if k != "CMUX_WEB_BUNDLES_PREPARED"}
        env["PATH"] = f"{bin_dir}:{os.environ['PATH']}"
        done = subprocess.run(["bash", str(tmp / "scripts/ci/web-bundle-matrix.sh"), "--no-install", "--out",
                               str(tmp / "out"), *skips], capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(seen.read_text(encoding="utf-8").strip(), "1",
                         "a matrix job ran without CMUX_WEB_BUNDLES_PREPARED=1, so its script reinstalls (--force) "
                         "the node_modules the other jobs are reading")


    def test_summary_keeps_job_order_and_prepared_strings_skips_duplicate_gen_strings(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "scripts/ci").mkdir(parents=True)
        (tmp / "scripts/cmux-next").mkdir(parents=True)
        (tmp / "webviews").mkdir()
        (tmp / "scripts/ci/web-bundle-matrix.sh").write_text(MATRIX.read_text(encoding="utf-8"), encoding="utf-8")
        for script_rel in (
            "scripts/cmux-next/build-optchat-inspector-web.sh",
            "scripts/cmux-next/build-agent-pane-web.sh",
            "scripts/cmux-next/build-pages-web.sh",
        ):
            sc = tmp / script_rel
            sc.write_text("#!/bin/sh\nexit 0\n")
            sc.chmod(0o755)
        bun_log = tmp / "bun.log"
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "bun").write_text(f'#!/bin/sh\necho "$*" >> "{bun_log}"\nexit 0\n')
        (bin_dir / "bun").chmod(0o755)
        names = subprocess.run(["bash", str(MATRIX), "--list"], capture_output=True, text=True, check=True,
                               stdin=subprocess.DEVNULL).stdout
        jobs = [line.split("\t")[0] for line in names.splitlines() if line.strip()]
        keep = {"inspector", "bundle:agent-pane", "bundle:pages"}
        skips = [arg for job in jobs if job not in keep for arg in ("--skip", job)]
        env = {k: v for k, v in os.environ.items() if k not in ("CMUX_WEB_BUNDLES_PREPARED", "CMUX_WEB_STRINGS_PREPARED")}
        env["PATH"] = f"{bin_dir}:{os.environ['PATH']}"
        env["CMUX_WEB_STRINGS_PREPARED"] = "1"
        done = subprocess.run(["bash", str(tmp / "scripts/ci/web-bundle-matrix.sh"), "--no-install", "--out",
                               str(tmp / "out"), *skips], capture_output=True, text=True, env=env,
                              stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        bun_calls = bun_log.read_text(encoding="utf-8").splitlines()
        self.assertIn("run protocol:codegen", bun_calls)
        self.assertNotIn("scripts/pages/gen-strings.mjs", bun_calls)
        summary_jobs = [line.split()[0] for line in done.stdout.splitlines() if line.startswith("  ")]
        self.assertEqual(summary_jobs, ["inspector", "bundle:agent-pane", "bundle:pages"])


if __name__ == "__main__":
    unittest.main()
