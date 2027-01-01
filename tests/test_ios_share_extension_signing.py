#!/usr/bin/env python3
"""testflight-build.sh signs cmux's Share extension with its App Group, and nothing else changes.

Runs the script's own --from-archive signing code and checks on a fixture app, with stand-ins for
codesign (keeps each bundle's entitlements beside it) and plutil, so it runs on Linux too.
"""
from __future__ import annotations

import os
import plistlib
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "cmux-next-ios/scripts/testflight-build.sh"
TEAM, APP = "7WLXT3NR37", "com.cmux.app"
GROUP_KEY = "com.apple.security.application-groups"
CONTENT, SERVICE, SHARE = "CmuxMobileNotificationContent", "CmuxMobileNotificationService", "CmuxMobileShareExtension"
IDS = {CONTENT: f"{APP}.notification-content", SERVICE: f"{APP}.notification-service", SHARE: f"{APP}.share"}

CODESIGN = """#!/usr/bin/env python3
import pathlib, sys
args = sys.argv[1:]
store = pathlib.Path(args[-1] + ".signed")
if "-d" in args:
    sys.stdout.buffer.write(store.read_bytes())
elif "--force" in args:
    store.write_bytes(pathlib.Path(args[args.index("--entitlements") + 1]).read_bytes())
"""
PLUTIL = """#!/usr/bin/env python3
import plistlib, sys
value = plistlib.load(open(sys.argv[-1], "rb"))
for key in sys.argv[2].split("."):
    if key not in value:
        sys.exit(1)
    value = value[key]
print(value)
"""


def script_block(start: str, end: str) -> str:
    text = SCRIPT.read_text()
    at = text.index(start)
    return text[at:text.index(end, at)]


class ShareSigning(unittest.TestCase):
    def sign(self, shipped: bool, embedded: tuple[str, ...], share_group: str = f"group.{APP}"):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        (root / "bin").mkdir()
        for name, text in (("codesign", CODESIGN), ("plutil", PLUTIL)):
            (root / "bin" / name).write_text(text)
            (root / "bin" / name).chmod(0o755)
        app = root / "CmuxMobileApp.app"
        base = {"CFBundleShortVersionString": "1.0", "CFBundleVersion": "2", "CmuxMobileShareAppGroup": share_group}
        for name in embedded:
            (app / "PlugIns" / f"{name}.appex").mkdir(parents=True)
            (app / "PlugIns" / f"{name}.appex/Info.plist").write_bytes(plistlib.dumps(dict(
                base, CFBundleIdentifier=IDS[name], NSExtension={"NSExtensionPointIdentifier": "com.apple.share-services"})))
        (app / "Info.plist").write_bytes(plistlib.dumps(dict(base, CFBundleIdentifier=APP)))
        for name in ("profile", "ext", "svc", "share"):
            (root / f"{name}.mobileprovision").write_text(name)
        optional = {GROUP_KEY: [f"group.{APP}"]} if shipped else {}
        (root / "optional-ent.plist").write_bytes(plistlib.dumps(optional))
        signing = script_block("  appexes=$(find ", '  ipa="$out/CmuxMobileApp.ipa"')
        check = re.search(r"^check_share_extension\(\) \{.*?^\}$", SCRIPT.read_text(), re.S | re.M).group(0)
        program = f"""set -euo pipefail
die() {{ echo "error: $*" >&2; exit 1; }}
private={root} app={app} identity=TEST team={TEAM} bundle_id={APP} marketing=1.0 build_number=2
ext_bundle_id={IDS[CONTENT]} svc_bundle_id={IDS[SERVICE]} share_bundle_id={IDS[SHARE]} share_group=group.{APP}
profile_path={root}/profile.mobileprovision ext_profile_path={root}/ext.mobileprovision
svc_profile_path={root}/svc.mobileprovision share_profile_path={root}/share.mobileprovision
share_extension={"YES" if shipped else "NO"} signed_appexes=({CONTENT} {SERVICE}{" " + SHARE if shipped else ""})
{check}
{signing}
check_share_extension "$app" signed
"""
        run = subprocess.run(["bash", "-c", program], capture_output=True, text=True,
                             env=dict(os.environ, PATH=f"{root}/bin:{os.environ['PATH']}"))
        signed = {p.name.split(".")[0]: plistlib.loads(p.read_bytes()) for p in root.rglob("*.signed")}
        return run, signed, app

    def test_a_shipped_extension_and_the_app_get_the_group(self):
        run, signed, app = self.sign(True, (CONTENT, SERVICE, SHARE))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(signed["CmuxMobileApp"][GROUP_KEY], [f"group.{APP}"])
        self.assertEqual(signed[SHARE], {
            "application-identifier": f"{TEAM}.{APP}.share", "com.apple.developer.team-identifier": TEAM,
            "get-task-allow": False, "beta-reports-active": True, GROUP_KEY: [f"group.{APP}"]})
        self.assertEqual((app / f"PlugIns/{SHARE}.appex/embedded.mobileprovision").read_text(), "share")

    def test_the_notification_extensions_are_signed_as_before(self):
        _, with_share, _ = self.sign(True, (CONTENT, SERVICE, SHARE))
        run, without, _ = self.sign(False, (CONTENT, SERVICE))
        self.assertEqual(run.returncode, 0, run.stderr)
        for name in (CONTENT, SERVICE):
            self.assertEqual(with_share[name], without[name])
            self.assertEqual(without[name]["keychain-access-groups"], [f"{TEAM}.{APP}.push"])
            self.assertNotIn(GROUP_KEY, without[name])
        self.assertNotIn(GROUP_KEY, without["CmuxMobileApp"])

    def test_a_missing_or_unexpected_extension_is_refused_before_signing(self):
        for shipped, embedded in ((True, (CONTENT, SERVICE)), (False, (CONTENT, SERVICE, SHARE))):
            with self.subTest(shipped=shipped):
                run, signed, _ = self.sign(shipped, embedded)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn("unexpected app extensions", run.stderr)
                self.assertEqual(signed, {})

    def test_another_group_in_the_bundle_is_refused(self):
        run, _, _ = self.sign(True, (CONTENT, SERVICE, SHARE), share_group="group.dev.cmux.app.internal")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("App Group is not", run.stderr)


if __name__ == "__main__":
    unittest.main()
