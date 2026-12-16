"""app-fetch-chromium-engine.sh keeps the job's CEF in RUNNER_TEMP, where glaeda-disk does not reclaim it.

Run 46142021653 (2026-11-28): glaeda-disk --pressure removed ~/Library/Caches/cmux/cef/cef-157.0.0-cmux.54
between the fetch and the Release embed phase, which has no key to fetch again, and the nightly failed its
third-party notices check. The job's own folder, seeded from the host cache, is what later steps read.
"""
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh"


class CefJobCacheTest(unittest.TestCase):
    def run_script(self, host_entries):
        work = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, work)
        host = work / "host-cache"
        host.mkdir()
        for name in host_entries:
            (host / name).mkdir()
            (host / name / ".verified").write_text("sha")
        (work / "scripts/cmux-next").mkdir(parents=True)
        (work / "scripts/ci").mkdir(parents=True)
        root_sh = work / "scripts/cmux-next/cef-cache-root.sh"
        root_sh.write_text(f'#!/usr/bin/env bash\necho "${{CMUX_CEF_CACHE_DIR:-{host}}}"\n')
        root_sh.chmod(0o755)
        (work / "scripts/ci/background_build.py").write_text(
            "import os, sys\nopen(os.environ['SEEN'], 'w').write(os.environ.get('CMUX_CEF_CACHE_DIR', ''))\n")
        temp = work / "runner-temp"
        temp.mkdir()
        env = dict(os.environ, RUNNER_TEMP=str(temp), GITHUB_ENV=str(work / "github-env"),
                   SEEN=str(work / "seen"), CMUX_CEF_CACHE_DIR="/stale/elsewhere")
        subprocess.run(["bash", "-e", str(SCRIPT)], cwd=work, env=env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
        return work, temp / "cef-cache"

    def test_later_steps_and_the_fetch_read_the_job_folder(self):
        work, job = self.run_script(["cef-157.0.0-cmux.54", "shim"])
        self.assertEqual((work / "github-env").read_text(), f"CMUX_CEF_CACHE_DIR={job}\n")
        self.assertEqual((work / "seen").read_text(), str(job))

    def test_host_cache_seeds_the_job_folder(self):
        work, job = self.run_script(["cef-157.0.0-cmux.54", "shim"])
        self.assertEqual((job / "cef-157.0.0-cmux.54/.verified").read_text(), "sha")
        self.assertTrue((job / "shim").is_dir())
        # The host copy staying or going changes nothing the job reads.
        shutil.rmtree(work / "host-cache")
        self.assertTrue((job / "cef-157.0.0-cmux.54/.verified").exists())

    def test_empty_host_cache_still_sets_the_root(self):
        work, job = self.run_script([])
        self.assertTrue(job.is_dir())
        self.assertIn(str(job), (work / "github-env").read_text())


class ChromiumFetchRoute(unittest.TestCase):
    """Replay the workflow start and join, with the network helpers replaced."""

    def replay(self, *, warm=False, **changes):
        with tempfile.TemporaryDirectory() as tmp:
            work = pathlib.Path(tmp)
            helpers = work / "scripts/cmux-next"
            helpers.mkdir(parents=True)
            (work / "scripts/ci").symlink_to(ROOT / "scripts/ci")
            (helpers / "cmux-remote-dev.pin.json").touch()
            if warm:
                (work / "host").mkdir()
                (work / "host/verified").touch()
            for name, body in {
                "cef-cache-root.sh": 'echo "$RUNNER_TEMP/host"',
                "ensure-cef.sh": """
                    echo "slice ${3:-arm64}" >> calls
                    if [[ ! -f "$CMUX_CEF_CACHE_DIR/verified" ]]; then
                        echo "==> downloading fixture from the controller artifact store" >&2
                        echo "curl: (56) Recv failure: Connection reset by peer" >&2
                        echo "==> downloading fixture from R2 fixture" >&2
                    fi
                    echo "$CMUX_CEF_CACHE_DIR/engine"
                """,
                "ensure-remote-browser-host.sh": 'echo "host $CMUX_RB_HOST_NO_STORE $*" >> calls',
                "ensure-signed-pinned-asset.sh": 'echo "remote $CMUX_CUA_ASSET_NO_STORE $*" >> calls',
            }.items():
                path = helpers / name
                path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
                path.chmod(0o755)
            env = dict(PATH=os.environ["PATH"], RUNNER_TEMP=tmp, GITHUB_ENV=str(work / "env"),
                       GITHUB_JOB="nightly-next-one", GITHUB_REF="refs/heads/nightly-next",
                       TRACK="nightly-next", NIGHTLY_TRACK="nightly-next",
                       NIGHTLY_VARIANT="arm64", NIGHTLY_COMPILE_ARCHS="arm64",
                       CMUX_CEF_R2_ACCESS_KEY_ID="fixture", CMUX_CEF_RETRY_UNIT="0")
            env.update(changes)
            subprocess.run(["bash", "-e", str(SCRIPT)], cwd=work, env=env, check=True,
                           capture_output=True, timeout=10)
            result = subprocess.run(["python3", "scripts/ci/background_build.py", "join", "--state",
                                     str(work / "nightly-helper-builds"), "chromium-engine"],
                                    cwd=work, env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = (work / "calls").read_text().splitlines()
            self.assertEqual(calls[-2:], ["host 1 --optional",
                                          "remote 1 scripts/cmux-next/cmux-remote-dev.pin.json --optional"])
            return calls[:-2], result.stdout

    def test_arm_only_one_job_keeps_remote_helpers_and_times_the_fallback(self):
        calls, log = self.replay()
        self.assertEqual(calls, ["slice arm64"])
        self.assertIn("Connection reset by peer", log)
        for provider in ("controller", "r2"):
            self.assertIn(f"slice=arm64 attempt=1 provider={provider} seconds=", log)
        self.assertIn("slice=arm64 total_seconds=", log)
        calls, log = self.replay(warm=True)
        self.assertEqual(calls, ["slice arm64"])
        self.assertNotIn("provider=", log)
        self.assertIn("slice=arm64 total_seconds=", log)

    def test_other_routes_keep_both_slices(self):
        for changes in (dict(NIGHTLY_COMPILE_ARCHS=""), dict(NIGHTLY_COMPILE_ARCHS="arm64 x86_64"),
                        dict(NIGHTLY_COMPILE_ARCHS="x86_64", NIGHTLY_VARIANT="x86_64"),
                        dict(NIGHTLY_VARIANT="universal"), dict(NIGHTLY_VARIANT=""),
                        dict(GITHUB_JOB="build-nightly-app"), dict(GITHUB_JOB="nightly-next-build"),
                        dict(GITHUB_REF="refs/heads/rc-dry/intel"), dict(TRACK="rc"), dict(NIGHTLY_TRACK="rc")):
            with self.subTest(changes=changes):
                self.assertEqual(self.replay(**changes)[0], ["slice arm64", "slice x86_64"])


if __name__ == "__main__":
    unittest.main()
