#!/usr/bin/env python3
"""Exercise Nightly's real cleanup with no signing keys or publisher."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/one-job.sh"


class NightlyRetention(unittest.TestCase):
    def wipe(self, *, failed_move="", available_kb=40 * 1048576, previous=False, fail_df=False):
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tree = scratch / "source"
        work = scratch / "products"
        temp = scratch / "runner-temp"
        keep = scratch / "kept"
        bins = scratch / "bin"
        for directory in (tree, work, temp, bins):
            directory.mkdir()
        (tree / "nightly-steps").mkdir()
        (tree / "nightly_build_state.py").write_text("import sys\nassert sys.argv[1:] == ['release']\n")
        script = tree / "nightly-steps/one-job.sh"
        shutil.copyfile(SCRIPT, script)
        for name in ("signed", "final-dmg", "tested"):
            (work / name).mkdir()
            (work / name / "product").write_text(name)
        (temp / "fake-keychain").write_text("fixture only")
        (work / "signed-app-handoff").mkdir()
        destination = keep / "100-1-nightly"
        if previous:
            destination.mkdir(parents=True)
            (destination / "kept.txt").write_text("older receipt")
        (bins / "df").write_text(
            "#!/bin/sh\nexit 1\n" if fail_df else
            f"#!/bin/sh\nprintf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\nfixture 0 0 {available_kb} 0%% /\\n'\n"
        )
        (bins / "mv").write_text(
            '#!/bin/sh\n[ "$1" != "$FAIL_MOVE" ] || exit 1\nexec "$REAL_MV" "$@"\n'
        )
        for path in bins.iterdir():
            path.chmod(0o755)
        result = subprocess.run(
            ["bash", str(script), "wipe"], cwd=work, text=True, capture_output=True, timeout=15,
            env={
                "PATH": f"{bins}:{os.defpath}", "REAL_MV": shutil.which("mv") or "/bin/mv",
                "HOME": str(scratch), "RUNNER_TEMP": str(temp), "CMUX_NIGHTLY_KEEP_DIR": str(keep),
                "GITHUB_RUN_ID": "100", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "nightly",
                "BUILD_SHA": "a" * 40, "NIGHTLY_BUILD": "10001", "FAIL_MOVE": failed_move,
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((temp / "fake-keychain").exists())
        self.assertFalse((work / "signed-app-handoff").exists())
        return work, destination, result.stdout

    def test_failed_move_preserves_original_and_withholds_receipt(self):
        work, dest, log = self.wipe(failed_move="final-dmg")
        self.assertTrue((work / "final-dmg/product").is_file(), "cleanup erased the only DMG")
        self.assertEqual((work / "final-dmg/product").read_text(), "final-dmg")
        self.assertEqual((dest / "signed/product").read_text(), "signed")
        self.assertFalse((dest / "kept.txt").exists())
        self.assertIn("could not confirm final-dmg", log)

    def test_success_records_exact_build(self):
        work, dest, _ = self.wipe()
        self.assertEqual((dest / "final-dmg/product").read_text(), "final-dmg")
        self.assertFalse((work / "final-dmg").exists())
        self.assertIn("build_sha=" + "a" * 40 + " build=10001", (dest / "kept.txt").read_text())

    def test_existing_destination_does_not_overwrite_or_destroy(self):
        work, dest, _ = self.wipe(previous=True)
        self.assertTrue((work / "final-dmg/product").is_file())
        self.assertEqual((dest / "kept.txt").read_text(), "older receipt")
        self.assertFalse((dest / "final-dmg").exists())

    def test_confirmed_low_disk_keeps_existing_prune_policy(self):
        work, dest, _ = self.wipe(available_kb=29 * 1048576)
        self.assertFalse((work / "final-dmg").exists())
        self.assertFalse(dest.exists())

    def test_missing_disk_read_does_not_discard_product(self):
        work, dest, _ = self.wipe(fail_df=True)
        self.assertEqual((dest / "final-dmg/product").read_text(), "final-dmg")
        self.assertFalse((work / "final-dmg").exists())


if __name__ == "__main__":
    unittest.main()
