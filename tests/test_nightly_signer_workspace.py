"""The signer's input step runs in a runner workspace reached through a symlink (cmux run 49727695842)."""
import hashlib
import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]


def step_script():
    jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
    for job in jobs.values():
        for step in job.get("steps", []):
            if str(step.get("name", "")).startswith("Admit this run's signing scripts by their digest"):
                return step["run"]
    raise AssertionError("signing input step not found")


class SignerWorkspace(unittest.TestCase):
    def run_step(self, link):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp).resolve()
            volume = tmp / "volume" / "cmux" / "cmux"
            volume.mkdir(parents=True)
            (volume / "stale-keychain.sh").write_text("old")
            work = tmp / "_work"
            if link:
                work.symlink_to(tmp / "volume")
            else:
                (tmp / "volume").rename(work)
            ws = work / "cmux" / "cmux"
            inputs = tmp / "runner-temp" / "signing-inputs"
            inputs.mkdir(parents=True)
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as tar:
                data = b"echo claim\n"
                info = tarfile.TarInfo("signing-runner-claim.sh")
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
            (inputs / "inputs.tar").write_bytes(buf.getvalue())
            env = dict(os.environ, GITHUB_WORKSPACE=str(ws), RUNNER_TEMP=str(tmp / "runner-temp"), HOME=str(tmp),
                       DOWNLOADED="success", WANT_SHA256=hashlib.sha256(buf.getvalue()).hexdigest(),
                       GITHUB_ENV=str(tmp / "github-env"))
            env.pop("PWD", None)  # the runner starts bash with a PWD that is not the step's directory
            done = subprocess.run(["/bin/bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", step_script()],
                                  cwd=ws, env=env, capture_output=True, text=True, timeout=60)
            return done, sorted(p.name for p in ws.iterdir())

    def test_symlinked_workspace_is_cleaned_and_filled(self):
        for link in (False, True):
            with self.subTest(link=link):
                done, names = self.run_step(link)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertEqual(names, ["signing-runner-claim.sh"])


if __name__ == "__main__":
    unittest.main()
