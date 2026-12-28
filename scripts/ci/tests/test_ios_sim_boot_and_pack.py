#!/usr/bin/env python3
"""Hermetic tests for sim_boot_and_wait already-booted fast-path and fast ui-products pack/unpack."""

import fcntl
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import threading
import time
import unittest


ROOT = Path(__file__).resolve().parents[3]
SIM = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


def extract_sim_boot_and_wait() -> str:
    src = SIM.read_text(encoding="utf-8")
    start = src.index("sim_boot_and_wait() {")
    end = src.index("\nPYBOOT\n}\n", start) + len("\nPYBOOT\n}\n")
    return src[start:end]


class SimBootAndWaitFastPathTests(unittest.TestCase):
    def _make_fake_xcrun(self, bindir: Path, log: Path, mode: str) -> None:
        xcrun = bindir / "xcrun"
        xcrun.write_text(
            f"""#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
with open({str(log)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps(args) + "\\n")
mode = {mode!r}
sub = args[1:]
if sub[:2] == ["--set", sub[1]] and len(sub) >= 3:
    sub = sub[2:]
if sub[:3] == ["list", "devices", "booted"]:
    if mode in ("booted_ok", "booted_unready"):
        print(json.dumps({{"devices": {{"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{{"udid": "UDID-1", "state": "Booted"}}]}}}}) )
    else:
        print(json.dumps({{"devices": {{}}}}))
    sys.exit(0)
if sub[:2] == ["bootstatus", "UDID-1"] and len(sub) == 2:
    sys.exit(0 if mode == "booted_ok" else 1)
if sub[:2] == ["boot", "UDID-1"] or sub[:3] == ["bootstatus", "UDID-1", "-b"]:
    sys.exit(0)
sys.exit(2)
""",
            encoding="utf-8",
        )
        xcrun.chmod(xcrun.stat().st_mode | stat.S_IXUSR)

    def _run_boot(self, bindir: Path, lock_dir: Path, extra_args: str = "UDID-1") -> subprocess.CompletedProcess:
        script = "#!/usr/bin/env bash\nset -euo pipefail\n" + extract_sim_boot_and_wait() + f"\nsim_boot_and_wait {extra_args}\n"
        env = os.environ.copy()
        env["PATH"] = f"{bindir}{os.pathsep}{env.get("PATH", "")}"
        env["CMUX_IOS_SIM_BOOT_LOCK_DIR"] = str(lock_dir)
        env["CMUX_IOS_SIM_BOOT_SLOTS"] = "1"
        env["CMUX_IOS_SIM_BOOT_WAIT_S"] = "5"
        return subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=False)

    def test_already_booted_bypasses_held_boot_lock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            lock_dir = t / "locks"
            lock_dir.mkdir()
            log = t / "xcrun.jsonl"
            self._make_fake_xcrun(t, log, "booted_ok")
            with open(lock_dir / "boot.1.lock", "w", encoding="utf-8") as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                t0 = time.monotonic()
                res = self._run_boot(t, lock_dir, "--set /tmp/fake-set UDID-1")
                elapsed = time.monotonic() - t0
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertLess(elapsed, 1.5, "already-booted simulator should not wait on boot.1.lock")
            self.assertNotIn("waiting for host simulator boot slot", res.stderr)
            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(
                calls,
                [
                    ["simctl", "--set", "/tmp/fake-set", "list", "devices", "booted", "-j"],
                    ["simctl", "--set", "/tmp/fake-set", "bootstatus", "UDID-1"],
                ],
            )

    def test_cold_simulator_still_serializes_behind_boot_lock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            lock_dir = t / "locks"
            lock_dir.mkdir()
            log = t / "xcrun.jsonl"
            self._make_fake_xcrun(t, log, "shutdown")
            lf = open(lock_dir / "boot.1.lock", "w", encoding="utf-8")
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

            def release_later() -> None:
                time.sleep(0.35)
                lf.close()

            releaser = threading.Thread(target=release_later, daemon=True)
            releaser.start()
            t0 = time.monotonic()
            res = self._run_boot(t, lock_dir, "UDID-1")
            elapsed = time.monotonic() - t0
            releaser.join(timeout=2)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertGreaterEqual(elapsed, 0.3)
            self.assertIn("waiting for host simulator boot slot", res.stderr)
            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertIn(["simctl", "boot", "UDID-1"], calls)
            self.assertIn(["simctl", "bootstatus", "UDID-1", "-b"], calls)

    def test_booted_but_unready_falls_through_to_locked_bootstatus(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            lock_dir = t / "locks"
            lock_dir.mkdir()
            log = t / "xcrun.jsonl"
            self._make_fake_xcrun(t, log, "booted_unready")
            res = self._run_boot(t, lock_dir, "UDID-1")
            self.assertEqual(res.returncode, 0, res.stderr)
            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(
                calls,
                [
                    ["simctl", "list", "devices", "booted", "-j"],
                    ["simctl", "bootstatus", "UDID-1"],
                    ["simctl", "boot", "UDID-1"],
                    ["simctl", "bootstatus", "UDID-1", "-b"],
                ],
            )


class FastPackAndZipTests(unittest.TestCase):
    def test_ui_products_uses_fast_gzip_and_zip_stores_compressed_archives(self) -> None:
        src = SIM.read_text(encoding="utf-8")
        self.assertIn("tar -cf - -C \"$dd_root/dd-ui/Build\" Products | pigz -1 >\"$out/ui-products.tar.gz\"", src)
        self.assertIn("GZIP=-1 tar -czf \"$out/ui-products.tar.gz\" -C \"$dd_root/dd-ui/Build\" Products", src)
        self.assertIn("pigz -dc \"$work/ui-products/ui-products.tar.gz\" | tar -xf - -C \"$work/ui-products\"", src)
        # No unflagged `zip -qr evidence.zip` or `zip -qr whats-new-clips.zip` left re-compressing .gz/.zip/.mp4.
        self.assertNotIn("zip -qr evidence.zip", src)
        self.assertNotIn("zip -qr whats-new-clips.zip", src)


if __name__ == "__main__":
    unittest.main()
