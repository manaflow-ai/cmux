"""cmux-next-ios-sim.sh drops a kept DerivedData's embedded extensions before each build (hermetic).

2026-12-15: a kept DerivedData last built by #84834 (which adds CmuxMobileWidgetExtension, bundle id
dev.cmux.mobile.widgets) built a `handoff tag=ios-upload-progress` head with no widget target. Xcode
never removes a product of a target the project no longer has, so the stale appex stayed in
CmuxMobileApp.app/PlugIns beside the head's two notification extensions, and `simctl install` of
dev.cmux.mobile.ios-upload-progress failed: "Mismatched bundle IDs. Failed to set app extension
placeholders". scripts/ci/ios-dd-prune-embedded.sh removes the app's PlugIns/Extensions first; the
build's embed phase copies in exactly the current targets' extensions.
"""
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PRUNE = ROOT / "scripts/ci/ios-dd-prune-embedded.sh"
SIM = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


def bundle(path: Path, bundle_id: str) -> None:
    path.mkdir(parents=True)
    with open(path / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": bundle_id}, f)


def run_prune(*dirs: Path) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", str(PRUNE), *map(str, dirs)], capture_output=True, text=True, check=False)


class PruneTests(unittest.TestCase):
    def test_stale_extension_of_another_branch_is_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            dd = Path(tmp) / "dd"
            products = dd / "Build/Products/Demo-iphonesimulator"
            app = products / "CmuxMobileApp.app"
            bundle(app, "dev.cmux.mobile.ios-upload-progress")
            for name, bid in (
                ("CmuxMobileNotificationContent", "dev.cmux.mobile.ios-upload-progress.notification-content"),
                ("CmuxMobileNotificationService", "dev.cmux.mobile.ios-upload-progress.notification-service"),
                ("CmuxMobileWidgetExtension", "dev.cmux.mobile.widgets"),
            ):
                bundle(app / "PlugIns" / f"{name}.appex", bid)
                bundle(products / f"{name}.appex", bid)
            bundle(app / "Extensions" / "Other.appex", "dev.cmux.mobile.other")
            result = run_prune(dd)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((app / "PlugIns").exists())
            self.assertFalse((app / "Extensions").exists())
            # The app and the built extension products stay: only the copies inside the app go.
            self.assertTrue((app / "Info.plist").is_file())
            self.assertTrue((products / "CmuxMobileNotificationService.appex/Info.plist").is_file())
            self.assertIn("CmuxMobileWidgetExtension.appex", result.stdout)
            self.assertIn("Demo-iphonesimulator/CmuxMobileApp.app", result.stdout)

    def test_cold_or_empty_derived_data_is_a_no_op(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "empty"
            (empty / "Build/Products/Demo-iphoneos/CmuxMobileApp.app").mkdir(parents=True)
            result = run_prune(Path(tmp) / "missing", empty)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "")
            self.assertTrue((empty / "Build/Products/Demo-iphoneos/CmuxMobileApp.app").is_dir())


class CallSiteTests(unittest.TestCase):
    def setUp(self):
        self.script = SIM.read_text(encoding="utf-8")

    def body(self, opener: str) -> str:
        start = self.script.index(opener)
        return self.script[start:self.script.index("\n}\n", start)]

    def test_every_kept_app_build_prunes_first(self):
        # dd and dd-ui go through ios_sim_dd_guard; the handoff device app and the base app build directly.
        self.assertIn('bash scripts/ci/ios-dd-prune-embedded.sh "$1"', self.body("ios_sim_dd_prune_embedded() {"))
        self.assertIn('ios_sim_dd_prune_embedded "$1"', self.body("ios_sim_dd_guard() {"))
        device = self.body("device_app_build() {")
        self.assertLess(device.index('ios_sim_dd_prune_embedded "$dd_root/dd-device"'),
                        device.index("device_app_xcodebuild"))
        base = self.body("build_base_app() {")
        self.assertLess(base.index('ios_sim_dd_prune_embedded "$dd_root/dd-base"'),
                        base.index('-derivedDataPath "$dd_root/dd-base"'))
        main_build = self.script.index('ios_sim_dd_guard "$dd"\n')
        self.assertLess(main_build, self.script.index('"${build_command[@]}" >"$work/build.log"', main_build))


if __name__ == "__main__":
    unittest.main()
