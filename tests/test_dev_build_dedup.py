#!/usr/bin/env python3
"""Unit and isolated APFS + codesign tests for scripts/dev-build-dedup.py and cleanup-dev-builds.sh."""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("dev_build_dedup", ROOT / "scripts/dev-build-dedup.py")
assert SPEC is not None and SPEC.loader is not None
D = importlib.util.module_from_spec(SPEC)
sys.modules["dev_build_dedup"] = D
SPEC.loader.exec_module(D)


def _write_blob(path: Path, data: bytes, mode: int = 0o644, mtime: float | None = None) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    os.chmod(path, mode)
    if mtime is not None:
        os.utime(path, (mtime, mtime))
    return path


def _make_fake_app(root: Path, name: str, payload: bytes, *, mtime: float | None = None) -> Path:
    app = root / name
    _write_blob(
        app / "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
        payload,
        mode=0o755,
    )
    _write_blob(
        app / "Contents/Info.plist",
        b'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict></dict></plist>\n',
    )
    if mtime is not None:
        os.utime(app, (mtime, mtime))
    return app


class DevBuildDedupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cmux-devbuild-dedup-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        # 2 MiB incompressible + compressible mixed payload (> 1 MiB threshold)
        self.shared_blob = (b"CMUX_CEF_FRAMEWORK_BLOCK_" * 4096) + os.urandom(512 * 1024)

    def test_dedup_apfs_clones_and_is_idempotent(self) -> None:
        anchor = _make_fake_app(self.tmp / "anchors", "cmux NIGHTLY.app", self.shared_blob)
        dev1 = _make_fake_app(self.tmp / "Apps", "cmux DEV one.app", self.shared_blob)
        dev2 = _make_fake_app(self.tmp / "Apps", "cmux DEV two.app", self.shared_blob)

        rel = "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework"
        anchor_file = anchor / rel
        dev1_file = dev1 / rel
        dev2_file = dev2 / rel

        # Preserve explicit mtime/mode on target to verify atomic swap keeps metadata.
        old_mtime = 1_700_000_000
        os.utime(dev1_file, (old_mtime, old_mtime))
        anchor_ino_before = anchor_file.stat().st_ino

        # Dry run finds both uncloned duplicates without mutating files.
        dry = D.dedup_bundles([dev1, dev2], [anchor], apply=False, min_bytes=64 * 1024, processes=[], check_lsof=False)
        self.assertIsNone(dry.aborted_reason)
        self.assertEqual(dry.duplicate_files, 2)
        self.assertEqual(dry.cloned_files, 0)
        self.assertGreater(dry.reclaimable_bytes, 0)

        if sys.platform == "darwin":
            p_anchor = D.physical_extent_offset(anchor_file, len(self.shared_blob))
            p_dev1_before = D.physical_extent_offset(dev1_file, len(self.shared_blob))
            self.assertGreater(p_anchor, 0)
            self.assertNotEqual(p_anchor, p_dev1_before)

            applied = D.dedup_bundles([dev1, dev2], [anchor], apply=True, min_bytes=64 * 1024, processes=[], check_lsof=False)
            self.assertEqual(applied.cloned_files, 2)
            self.assertEqual(applied.failed_clones, 0)
            self.assertGreater(applied.reclaimed_bytes, 0)

            # Anchor was never mutated; both dev files now share anchor's exact physical APFS extent!
            self.assertEqual(anchor_file.stat().st_ino, anchor_ino_before)
            self.assertEqual(D.physical_extent_offset(dev1_file, len(self.shared_blob)), p_anchor)
            self.assertEqual(D.physical_extent_offset(dev2_file, len(self.shared_blob)), p_anchor)
            self.assertEqual(stat.S_IMODE(dev1_file.stat().st_mode), 0o755)
            self.assertEqual(int(dev1_file.stat().st_mtime), old_mtime)

            # Second pass is a clean no-op.
            second = D.dedup_bundles([dev1, dev2], [anchor], apply=True, min_bytes=64 * 1024, processes=[], check_lsof=False)
            self.assertEqual(second.duplicate_files, 0)
            self.assertEqual(second.already_cloned_files, 2)

    def test_dedup_skips_running_bundle_and_fails_closed_on_ps_error(self) -> None:
        anchor = _make_fake_app(self.tmp / "anchors", "cmux NIGHTLY.app", self.shared_blob)
        dev_live = _make_fake_app(self.tmp / "Apps", "cmux DEV live.app", self.shared_blob)
        dev_idle = _make_fake_app(self.tmp / "Apps", "cmux DEV idle.app", self.shared_blob)

        # CLI arguments naming the bundle itself (without `<bundle>/Contents/...`) must NOT false-positive.
        procs = [
            (12345, f"{dev_live}/Contents/MacOS/cmux DEV", f"{dev_live}/Contents/MacOS/cmux DEV"),
            (54321, "python3", f"python3 dev-build-dedup.py dedup --target {dev_idle}"),
            (os.getpid(), "python3", f"python3 test {dev_idle}/Contents/MacOS/cmux"),
        ]
        rep = D.dedup_bundles([dev_live, dev_idle], [anchor], apply=False, min_bytes=64 * 1024, processes=procs, check_lsof=False)
        self.assertEqual(rep.targets_scanned, 1)
        self.assertEqual(rep.targets_skipped_running, [str(dev_live)])
        self.assertEqual(rep.duplicate_files, 1)

        with mock.patch.object(D, "snapshot_running_processes", return_value=None):
            aborted = D.dedup_bundles([dev_idle], [anchor], apply=True, min_bytes=64 * 1024, check_lsof=False)
        self.assertIsNotNone(aborted.aborted_reason)
        self.assertEqual(aborted.cloned_files, 0)

    def test_housekeep_ttl_lru_and_safety_invariants(self) -> None:
        home = self.tmp / "home"
        apps = home / "Applications"
        derived = home / "Library/Developer/Xcode/DerivedData"
        now = 1_800_000_000.0
        old = now - 100 * 3600.0  # 100h old (> 72h TTL)
        fresh = now - 2 * 3600.0  # 2h old (< 72h TTL)

        # Protected shipped apps must NEVER be deleted.
        shipped = _make_fake_app(apps, "cmux NIGHTLY.app", self.shared_blob, mtime=old)
        classic = _make_fake_app(apps, "cmux.app", self.shared_blob, mtime=old)
        # Warm slot must NEVER be deleted.
        warm = _make_fake_app(apps, "cmux DEV warm-a.app", self.shared_blob, mtime=old)
        # Running dev build must NEVER be deleted.
        running_app = _make_fake_app(apps, "cmux DEV running.app", self.shared_blob, mtime=old)
        # Explicitly kept via --keep.
        explicit_keep = _make_fake_app(apps, "cmux DEV pinned.app", self.shared_blob, mtime=old)
        # Newest 2 kept by LRU (keep_newest=2).
        newest_1 = _make_fake_app(apps, "cmux DEV newest1.app", self.shared_blob, mtime=fresh)
        newest_2 = _make_fake_app(apps, "cmux DEV newest2.app", self.shared_blob, mtime=old + 3600)
        # Expired idle build -> MUST be deleted.
        expired_app = _make_fake_app(apps, "cmux DEV stale.app", self.shared_blob, mtime=old - 3600)

        # Orphan backup + orphan staging dir -> MUST be deleted when old, kept when fresh.
        old_backup = _make_fake_app(apps, ".cmux DEV.app.previous.999", self.shared_blob, mtime=old)
        old_stage = _make_fake_app(apps, ".cmux35-dev-deadbeef", self.shared_blob, mtime=now - 5 * 3600)
        fresh_stage = _make_fake_app(apps, ".cmux35-dev-active12", self.shared_blob, mtime=now - 300)

        # DerivedData tags: active pointer, warm slot, expired stale tag.
        dd_active = derived / "cmux-active"
        _write_blob(dd_active / "Build/Products/Debug/cmux DEV active.app/Contents/Resources/bin/cmux", b"x" * 1024, mtime=old)
        os.utime(dd_active, (old, old))
        ptr = home / "Library/Application Support/cmux-next/last-app-cli"
        ptr.parent.mkdir(parents=True, exist_ok=True)
        ptr.write_text(f"{dd_active}/Build/Products/Debug/cmux DEV active.app/Contents/Resources/bin/cmux\n")

        dd_warm = derived / "cmux-warm-b"
        _write_blob(dd_warm / "marker", b"warm", mtime=old)
        os.utime(dd_warm, (old, old))

        dd_keep_recent = derived / "cmux-recent1"
        _write_blob(dd_keep_recent / "marker", b"r1", mtime=fresh)
        os.utime(dd_keep_recent, (fresh, fresh))

        dd_keep_recent2 = derived / "cmux-recent2"
        _write_blob(dd_keep_recent2 / "marker", b"r2", mtime=fresh - 60)
        os.utime(dd_keep_recent2, (fresh - 60, fresh - 60))

        dd_expired = derived / "cmux-expired"
        _write_blob(dd_expired / "marker", b"old" * 1024, mtime=old - 7200)
        os.utime(dd_expired, (old - 7200, old - 7200))

        procs = [(9999, f"{running_app}/Contents/MacOS/cmux DEV", f"{running_app}/Contents/MacOS/cmux DEV")]
        rep = D.housekeep(
            home,
            apply=True,
            ttl_hours=72.0,
            keep_newest=2,
            keep_names=["pinned"],
            run_dedup=True,
            min_bytes=64 * 1024,
            now=now,
            processes=procs,
            check_lsof=False,
            anchors=[shipped],
        )

        self.assertIsNone(rep.aborted_reason)
        # Protected / running / newest / active survive.
        for must_exist in (shipped, classic, warm, running_app, explicit_keep, newest_1, newest_2, fresh_stage, dd_active, dd_warm, dd_keep_recent, dd_keep_recent2):
            self.assertTrue(must_exist.exists(), f"expected {must_exist} to survive")
        # Expired builds, old backup, old staging, and expired DerivedData are pruned.
        for must_be_gone in (expired_app, old_backup, old_stage, dd_expired):
            self.assertFalse(must_be_gone.exists(), f"expected {must_be_gone} to be pruned")

        # Remaining idle dev apps were APFS-cloned against shipped anchor on macOS!
        if sys.platform == "darwin":
            self.assertIsNotNone(rep.dedup)
            self.assertGreaterEqual(rep.dedup.cloned_files, 2)

    @unittest.skipUnless(sys.platform == "darwin", "APFS compression + codesign test requires macOS")
    def test_compress_cold_bundle_preserves_codesign_and_mtime(self) -> None:
        # Build a tiny real Mach-O .app bundle with a large compressible resource & ad-hoc signature.
        apps = self.tmp / "Apps"
        app = apps / "cmux DEV cold.app"
        macos = app / "Contents/MacOS"
        macos.mkdir(parents=True)
        src_c = self.tmp / "main.c"
        src_c.write_text("int main(void) { return 0; }\n")
        exe = macos / "cmux DEV"
        subprocess.run(["cc", str(src_c), "-o", str(exe)], check=True)
        (app / "Contents/Info.plist").write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0"><dict>'
            '<key>CFBundleExecutable</key><string>cmux DEV</string>'
            '<key>CFBundleIdentifier</key><string>com.cmuxterm.app.debug.coldtest</string>'
            '<key>CFBundleName</key><string>cmux DEV</string>'
            '<key>CFBundlePackageType</key><string>APPL</string>'
            '<key>CFBundleVersion</key><string>1</string>'
            '</dict></plist>\n'
        )
        # 8 MiB highly compressible resource payload inside bundle
        _write_blob(app / "Contents/Resources/payload.pak", b"CMUX_COMPRESSIBLE_DATA_0123456789\n" * 250_000)
        subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", str(app)], check=True)
        self.assertTrue(D._codesign_verify(app))

        now = time.time()
        cold_mtime = int(now - 48 * 3600)
        os.utime(app, (cold_mtime, cold_mtime))

        res = D.compress_cold_bundles([app], cold_hours=24.0, apply=True, now=now, processes=[], check_lsof=False)
        self.assertEqual(len(res), 1)
        self.assertEqual(res[0].status, "compressed", res[0])
        self.assertTrue(res[0].codesign_ok)
        self.assertLess(res[0].after_bytes, res[0].before_bytes)
        self.assertTrue(D._codesign_verify(app))
        self.assertEqual(int(app.stat().st_mtime), cold_mtime)
        self.assertTrue(D.is_compressed_stat(os.lstat(app / "Contents/Resources/payload.pak")))

        # Second pass skips as already compressed.
        res2 = D.compress_cold_bundles([app], cold_hours=24.0, apply=True, now=now, processes=[], check_lsof=False)
        self.assertEqual(res2[0].status, "skipped_already_compressed")

    def test_cleanup_dev_builds_sh_auto_cli(self) -> None:
        home = self.tmp / "sh_home"
        old = time.time() - 120 * 3600
        stale = _make_fake_app(home / "Applications", "cmux DEV oldtag.app", self.shared_blob, mtime=old)
        proc = subprocess.run(
            ["bash", str(ROOT / "scripts/cleanup-dev-builds.sh"), "--auto", "--keep-newest", "0", "--ttl-hours", "24"],
            env={**os.environ, "HOME": str(home)},
            capture_output=True, text=True, check=True,
        )
        self.assertIn("DRY-RUN", proc.stdout)
        self.assertIn("cmux DEV oldtag.app", proc.stdout)
        self.assertTrue(stale.exists())


if __name__ == "__main__":
    unittest.main()
