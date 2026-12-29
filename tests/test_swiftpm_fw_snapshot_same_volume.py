#!/usr/bin/env python3
"""Framework snapshots during multi-target SwiftBuild must live on bin_path's volume.

On macOS build hosts, warm .build directories live on a separate ephemeral NVMe
volume while mktemp -d / $TMPDIR points at /var/folders on the boot volume.
Putting the framework snapshot dir under $TMPDIR forced `cp -c -a` to fail with
EXDEV and fall back to multi-GB cross-volume byte copies on every target build.
"""
import os
import pathlib
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
GUARD = REPO / "scripts" / "ci" / "swiftpm-binary-module-guard.sh"
LANE = REPO / "scripts" / "ci" / "package-test-lane.sh"
SUITES = REPO / "scripts" / "ci" / "run-swift-testing-suites.sh"


class SwiftpmFrameworkSnapshotSameVolumeTest(unittest.TestCase):
    def test_mk_fw_snapshot_dir_uses_bin_path_parent_volume_not_tmpdir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            bin_path = root / "volume" / ".build" / "out" / "Products" / "Debug"
            bin_path.mkdir(parents=True)
            other_tmp = root / "other_tmp"
            other_tmp.mkdir()
            env = {**os.environ, "TMPDIR": str(other_tmp)}
            out = subprocess.check_output(
                [
                    "bash",
                    "-c",
                    f'source "{GUARD}" && swiftpm_mk_fw_snapshot_dir "{bin_path}"',
                ],
                env=env,
                text=True,
            ).strip()
            snap = pathlib.Path(out)
            self.assertTrue(snap.is_dir(), f"snapshot dir missing: {snap}")
            self.assertEqual(snap.parent, bin_path.parent)
            self.assertNotEqual(snap.parent, other_tmp)
            self.assertNotIn(str(bin_path), str(snap))
            snap.rmdir()

    def test_mk_fw_snapshot_dir_walks_up_on_cold_build(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            scratch = root / "pkg" / ".build"
            scratch.mkdir(parents=True)
            bin_path = scratch / "out" / "Products" / "Debug"
            out = subprocess.check_output(
                [
                    "bash",
                    "-c",
                    f'source "{GUARD}" && swiftpm_mk_fw_snapshot_dir "{bin_path}"',
                ],
                text=True,
            ).strip()
            snap = pathlib.Path(out)
            self.assertTrue(snap.is_dir())
            self.assertEqual(snap.parent, scratch)
            snap.rmdir()

    def test_snapshot_and_restore_preserves_deleted_frameworks_and_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            bin_path = root / "out" / "Products" / "Debug"
            fw = bin_path / "Sparkle.framework" / "Versions" / "B"
            fw.mkdir(parents=True)
            (fw / "Sparkle").write_text("sparkle-bin", encoding="utf-8")
            (bin_path / "Sparkle.framework" / "Versions" / "Current").symlink_to("B")
            (bin_path / "Sparkle.framework" / "Sparkle").symlink_to("Versions/Current/Sparkle")
            pkg_fw = bin_path / "PackageFrameworks" / "Foo.framework"
            pkg_fw.mkdir(parents=True)
            (pkg_fw / "Foo").write_text("foo-bin", encoding="utf-8")

            script = f"""set -euo pipefail
source "{GUARD}"
snap="$(swiftpm_mk_fw_snapshot_dir "{bin_path}")"
swiftpm_snapshot_frameworks "{bin_path}" "$snap"
rm -rf "{bin_path}/Sparkle.framework" "{bin_path}/PackageFrameworks/Foo.framework"
swiftpm_restore_frameworks "{bin_path}" "$snap"
rm -rf "$snap"
"""
            subprocess.run(["bash", "-c", script], check=True)
            self.assertEqual(
                (bin_path / "Sparkle.framework" / "Versions" / "B" / "Sparkle").read_text(encoding="utf-8"),
                "sparkle-bin",
            )
            self.assertTrue((bin_path / "Sparkle.framework" / "Sparkle").is_symlink())
            self.assertEqual(
                (bin_path / "PackageFrameworks" / "Foo.framework" / "Foo").read_text(encoding="utf-8"),
                "foo-bin",
            )
            leftovers = [p for p in (root / "out" / "Products").iterdir() if p.name.startswith(".cmux-fw-snap.")]
            self.assertEqual(leftovers, [])

    def test_callers_use_same_volume_helper_not_tmpdir_or_evidence_dir(self) -> None:
        lane_text = LANE.read_text(encoding="utf-8")
        suites_text = SUITES.read_text(encoding="utf-8")
        self.assertIn("swiftpm_mk_fw_snapshot_dir", lane_text)
        self.assertNotIn("mktemp -d -t swift-suite-fw.XXXXXX", lane_text)
        self.assertGreaterEqual(suites_text.count("swiftpm_mk_fw_snapshot_dir"), 2)
        self.assertNotIn("preserved-frameworks", suites_text)
        self.assertNotIn("export_fw_snapshot=\"$(mktemp -d)\"", suites_text)


if __name__ == "__main__":
    unittest.main()
