"""scripts/ci/vm-image-qcow2.sh: a tiny raw image and a tiny rootfs tarball become a qcow2 whose sha256 file
verifies and whose contents match (RFD 0100 step 6). Needs qemu-img; skipped on a runner without it."""

from __future__ import annotations
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "vm-image-qcow2.sh"
PRESIGN = ROOT / "scripts" / "ci" / "r2-presign.py"
HAS_QEMU = shutil.which("qemu-img") is not None
HAS_ROOTFS_TOOLS = HAS_QEMU and all(shutil.which(t) for t in ("mkfs.ext4", "fakeroot", "debugfs", "zstd"))


def run(*args: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(args), cwd=cwd, check=True, capture_output=True, text=True)


class Qcow2ExportTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def check_sha256(self, out: Path) -> str:
        line = (out.parent / f"{out.name}.sha256").read_text()
        digest, name = line.rstrip("\n").split("  ")
        self.assertEqual(name, out.name)
        self.assertEqual(digest, hashlib.sha256(out.read_bytes()).hexdigest())
        run("sha256sum", "-c", f"{out.name}.sha256", cwd=out.parent)
        return digest

    @unittest.skipUnless(HAS_QEMU, "qemu-img not installed")
    def test_raw_image_becomes_compressed_qcow2(self) -> None:
        raw = self.tmp / "disk.raw"
        with raw.open("wb") as f:
            f.truncate(4 * 1024 * 1024)
            f.seek(1024 * 1024)
            f.write(b"cmux-vm-image" * 4096)
        out = self.tmp / "out" / "cmux-vm-test.qcow2"
        out.parent.mkdir()
        result = run("bash", str(SCRIPT), "--raw", str(raw), "--out", str(out))
        digest = self.check_sha256(out)
        last = result.stdout.strip().splitlines()[-1].split()
        self.assertEqual(last, ["QCOW2", str(out), digest, str(out.stat().st_size)])
        info = run("qemu-img", "info", "--output=json", str(out)).stdout
        self.assertIn('"format": "qcow2"', info)
        self.assertIn('"virtual-size": 4194304', info)
        self.assertLess(out.stat().st_size, raw.stat().st_size)
        run("qemu-img", "compare", "-f", "raw", "-F", "qcow2", str(raw), str(out))

    @unittest.skipUnless(HAS_ROOTFS_TOOLS, "qemu-img, mkfs.ext4, fakeroot, debugfs or zstd not installed")
    def test_rootfs_tarball_keeps_owners_and_modes(self) -> None:
        tarball = self.tmp / "rootfs.tar"
        with tarfile.open(tarball, "w", format=tarfile.PAX_FORMAT) as tar:
            for name, mode, uid in (("etc", 0o755, 0), ("home", 0o755, 0), ("home/cmux", 0o750, 1000)):
                info = tarfile.TarInfo(name)
                info.type, info.mode, info.uid, info.gid = tarfile.DIRTYPE, mode, uid, uid
                tar.addfile(info)
            data = b"cmux-vm\n"
            info = tarfile.TarInfo("etc/hostname")
            info.size, info.mode = len(data), 0o644
            tar.addfile(info, io.BytesIO(data))
        zst = self.tmp / "rootfs.tar.zst"
        run("zstd", "-q", str(tarball), "-o", str(zst))
        out = self.tmp / "cmux-vm-rootfs.qcow2"
        run("bash", str(SCRIPT), "--rootfs-tar", str(zst), "--out", str(out), "--size-mib", "16")
        self.check_sha256(out)
        raw = self.tmp / "back.raw"
        run("qemu-img", "convert", "-f", "qcow2", "-O", "raw", str(out), str(raw))
        self.assertEqual(run("debugfs", "-R", "cat /etc/hostname", str(raw)).stdout, "cmux-vm\n")
        stat = run("debugfs", "-R", "stat /home/cmux", str(raw)).stdout
        self.assertRegex(stat, r"User:\s+1000\s+Group:\s+1000")
        self.assertRegex(stat, r"Mode:\s+0?750")
        self.assertRegex(run("debugfs", "-R", "stat /etc", str(raw)).stdout, r"User:\s+0\s+Group:\s+0")

    def test_refuses_bad_arguments(self) -> None:
        for args in ([], ["--raw", "x.raw"], ["--raw", "x", "--out", "x.img"], ["--raw", "a", "--rootfs-tar", "b", "--out", "x.qcow2"]):
            r = subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True, env={**os.environ, "PATH": os.environ.get("PATH", "")}, stdin=subprocess.DEVNULL)
            self.assertEqual(r.returncode, 2, (args, r.stderr))


class PresignTest(unittest.TestCase):
    def test_presigned_put_matches_botocore(self) -> None:
        # The signature botocore 1.34 gives for the same request (path style, region auto, fixed clock).
        env = {**os.environ, "AWS_ACCESS_KEY_ID": "AKIDEXAMPLE", "AWS_SECRET_ACCESS_KEY": "SECRET/KEY",
               "AWS_DEFAULT_REGION": "auto", "CMUX_R2_PRESIGN_AMZ_DATE": "20260102T030405Z"}
        url = subprocess.run(
            ["python3", str(PRESIGN), "--endpoint-url", "https://acct.r2.cloudflarestorage.com", "--bucket",
             "cmux-fleet-artifacts", "--key", "cmux-vm-image/ci-1-1/rootfs a+b.tar.zst", "--method", "PUT"],
            check=True, capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL).stdout.strip()
        self.assertEqual(url, (
            "https://acct.r2.cloudflarestorage.com/cmux-fleet-artifacts/cmux-vm-image/ci-1-1/rootfs%20a%2Bb.tar.zst"
            "?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIDEXAMPLE%2F20260102%2Fauto%2Fs3%2Faws4_request"
            "&X-Amz-Date=20260102T030405Z&X-Amz-Expires=3600&X-Amz-SignedHeaders=host"
            "&X-Amz-Signature=bc44ec4caf16fbb1307615072ff96e5272fa4b8753815547b3db23e8008bbfc6"))

    def test_presign_refuses_without_key(self) -> None:
        env = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
        r = subprocess.run(["python3", str(PRESIGN), "--endpoint-url", "https://a.example", "--bucket", "b", "--key", "k"],
                           capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 2)


class RootfsExportTest(unittest.TestCase):
    """vm-image-rootfs-export.yml with rootfs_only exports just rootfs.tar.zst: a host needs no qcow2."""

    def setUp(self) -> None:
        import yaml

        self.job = yaml.safe_load((ROOT / ".github/workflows/vm-image-rootfs-export.yml").read_text())["jobs"]["export"]

    def run_mask_step(self, rootfs_only: bool, names: list[str]) -> tuple[subprocess.CompletedProcess, str]:
        step = next(s for s in self.job["steps"] if s["name"].startswith("Mask the staged URLs"))
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            urls = {n: f"https://example.invalid/{i}" for i, n in enumerate(names)}
            event = {"inputs": {"snapshot": "sh-ab12", "tag": "ci-1-1", "urls": json.dumps(urls),
                                "rootfs_only": "true" if rootfs_only else "false"}}
            (t / "event.json").write_text(json.dumps(event))
            env = dict(os.environ, GITHUB_EVENT_PATH=str(t / "event.json"), RUNNER_TEMP=tmp, GITHUB_ENV=str(t / "env"))
            run = subprocess.run([sys.executable, "-c", step["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            return run, (t / "env").read_text() if (t / "env").exists() else ""

    def test_rootfs_only_takes_three_urls_and_skips_the_qcow2(self) -> None:
        run, env = self.run_mask_step(True, ["probe PUT", "rootfs.tar.zst PUT", "rootfs.tar.zst GET"])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("QCOW2_SKIP=1", env)
        run, _ = self.run_mask_step(True, ["probe PUT", "rootfs.tar.zst PUT"])
        self.assertNotEqual(run.returncode, 0)

    def test_full_export_still_wants_the_qcow2_urls(self) -> None:
        three = ["probe PUT", "rootfs.tar.zst PUT", "rootfs.tar.zst GET"]
        run, env = self.run_mask_step(False, three + ["cmux-vm-ci-1-1.qcow2 PUT", "cmux-vm-ci-1-1.qcow2.sha256 PUT"])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("QCOW2_SKIP=0", env)
        run, _ = self.run_mask_step(False, three)
        self.assertNotEqual(run.returncode, 0)

    def test_publish_script_stops_before_the_qcow2_build_when_skipped(self) -> None:
        text = (ROOT / "scripts/ci/vm-image-qcow2-publish.sh").read_text()
        skip = text.index('if [ "${QCOW2_SKIP:-0}" = 1 ]; then')
        self.assertLess(text.index("qcow2-export.ts"), skip)
        self.assertLess(skip, text.index("vm-image-qcow2.sh\" --rootfs-tar"))
        self.assertGreaterEqual(self.job["timeout-minutes"], 120)


class RollWiringTest(unittest.TestCase):
    """cloud-vm-image-roll.yml publishes every rolled image as a qcow2 without ever turning the roll red."""

    def setUp(self) -> None:
        import yaml

        self.roll = yaml.safe_load((ROOT / ".github/workflows/cloud-vm-image-roll.yml").read_text())["jobs"]
        self.bake = yaml.safe_load((ROOT / ".github/workflows/cloud-vm-image-bake.yml").read_text())["jobs"]

    def test_qcow2_job_runs_beside_promote_and_never_reds_the_roll(self) -> None:
        job = self.roll["qcow2"]
        self.assertEqual(job["needs"], ["plan", "bake", "qcow2-grant"])
        self.assertIs(job["continue-on-error"], True)
        self.assertIs(self.roll["qcow2-grant"]["continue-on-error"], True)
        self.assertIn("needs.bake.outputs.candidate != ''", job["if"])
        for name, other in self.roll.items():
            needs = other.get("needs", [])
            needs = [needs] if isinstance(needs, str) else needs
            if name == "qcow2-revoke":  # only deletes the export's token
                continue
            self.assertNotIn("qcow2", needs, f"{name} must not wait on the qcow2 export")
            self.assertNotIn("qcow2-grant", needs if name != "qcow2" else [], f"{name} must not wait on the grant")

    def test_qcow2_gets_presigned_urls_not_a_key(self) -> None:
        # No key in the bake's environment can write cmux-fleet-artifacts: billing-e2e mints an expiring token,
        # presigns the five objects, and revokes the token after the export.
        grant, revoke = self.roll["qcow2-grant"], self.roll["qcow2-revoke"]
        self.assertEqual(grant["environment"], "billing-e2e")
        self.assertEqual(revoke["environment"], "billing-e2e")
        self.assertIn("always()", revoke["if"])
        grant_runs = "\n".join(step.get("run", "") for step in grant["steps"])
        self.assertIn("r2-ephemeral-token.py mint --bucket cmux-fleet-artifacts", grant_runs)
        self.assertIn("r2-ephemeral-token.py revoke", "\n".join(s.get("run", "") for s in revoke["steps"]))
        export = next(s for s in self.roll["qcow2"]["steps"] if "vm-image-qcow2-publish.sh" in s.get("run", ""))
        self.assertIn("R2_PRESIGNED_URLS", export["env"])
        self.assertNotIn("AWS_SECRET_ACCESS_KEY", export["env"])
        for pair in ("probe PUT", "rootfs.tar.zst PUT", "rootfs.tar.zst GET", "$name PUT", "$name.sha256 PUT"):
            self.assertIn(f'"{pair}"', grant_runs)

    def test_qcow2_job_uses_the_bakes_environment_and_the_shared_script(self) -> None:
        job = self.roll["qcow2"]
        # A secrets-only environment is a mapping that records no deployment (#67951: deployment: false).
        environment = job["environment"]
        name = environment["name"] if isinstance(environment, dict) else environment
        self.assertIn(name, self.bake["bake"]["environment"])
        runs = [step.get("run", "") for step in job["steps"]]
        self.assertTrue(any("scripts/ci/vm-image-qcow2-publish.sh" in r for r in runs))
        bake_runs = [step.get("run", "") for step in self.bake["bake"]["steps"]]
        self.assertTrue(any("scripts/ci/vm-image-qcow2-publish.sh" in r for r in bake_runs))


if __name__ == "__main__":
    unittest.main()
