"""An incremental live code build keeps the build before's compile commands for modules it did not compile.

Readback on cmux28, 2026-12-02: after a warm `ios-live up`, `ios-live swift` on Welcome.swift failed with
"patch.py: no frontend compile of CmuxMobileOnboarding" because the new xcodebuild log only held what it rebuilt.
"""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KEEP = ROOT / "scripts/live-code/lib/keep_commands.py"
spec = importlib.util.spec_from_file_location("patch", ROOT / "scripts/live-code/patch.py")
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)


def frontend(module, flag):
    return (f"    /X/usr/bin/swift-frontend -frontend -c /src/{module}/A.swift -module-name {module} {flag} "
            f"-filelist /dd/{module}.SwiftFileList -o /dd/{module}.o\n")


def driver(module):
    return f"    builtin-SwiftDriver -- /X/usr/bin/swiftc -module-name {module} @/dd/{module}.SwiftFileList\n"


class KeepCommands(unittest.TestCase):
    def run_keep(self, prev, new):
        d = Path(tempfile.mkdtemp())
        (d / "prev.log").write_text(prev)
        (d / "new.log").write_text(new)
        subprocess.run([sys.executable, "-I", str(KEEP), str(d / "prev.log"), str(d / "new.log")], check=True)
        return d / "new.log"

    def test_module_the_new_build_skipped_keeps_its_command(self):
        log = self.run_keep(driver("Onboarding") + frontend("Onboarding", "-Onone") + driver("App") + frontend("App", "-old"),
                            "Build succeeded\n" + driver("App") + frontend("App", "-new"))
        argv, filelist = patch.scan_commands(str(log), "Onboarding")
        self.assertIsNotNone(argv, log.read_text())
        self.assertEqual(filelist, "/dd/Onboarding.SwiftFileList")
        # The new build's own command still wins for a module it compiled.
        argv, _ = patch.scan_commands(str(log), "App")
        self.assertIn("-new", argv)
        self.assertNotIn("-old", log.read_text())

    def test_first_build_and_full_rebuild_leave_the_log_alone(self):
        new = driver("App") + frontend("App", "-new")
        d = Path(tempfile.mkdtemp())
        (d / "new.log").write_text(new)
        subprocess.run([sys.executable, "-I", str(KEEP), str(d / "missing.log"), str(d / "new.log")], check=True)
        self.assertEqual((d / "new.log").read_text(), new)
        self.assertEqual(self.run_keep(new, new).read_text(), new)


if __name__ == "__main__":
    unittest.main()
