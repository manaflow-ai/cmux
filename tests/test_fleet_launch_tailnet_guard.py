#!/usr/bin/env python3
"""A fleet step never launches a cmux bundle that carries a Network Extension (scripts/cmux-next/lib/tailnet-guard.sh).

A cmux build with a Network Extension launched in a fleet Mac's console session was followed within a second by
Tailscale's `Missing a signature` and `stopTunnel: "configurationRemoved"`: the host's VPN configuration was deleted
and it left the tailnet for good (two hosts, 2026-11-24 and 2026-12-11). side-instance.sh launch, the launcher of
every fleet look, bench and readback copy, calls cmux_fleet_launch_guard first. This test fails if a bundle with a
VPN extension (entitlement, PlugIns appex or system extension) would launch in a fleet step, and checks that the
guard never refuses a plain bundle or a person's own shell. codesign, scutil, pgrep and PlistBuddy are stand-ins, so
it runs anywhere with bash and python3.
"""

import os
import plistlib
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "scripts" / "cmux-next" / "lib" / "tailnet-guard.sh"
SIDE = ROOT / "scripts" / "cmux-next" / "side-instance.sh"

NE_ENTITLEMENTS = """<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.developer.networking.networkextension</key><array><string>packet-tunnel-provider</string></array>
</dict></plist>"""
PLAIN_ENTITLEMENTS = """<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.cs.allow-jit</key><true/></dict></plist>"""


def stub(path: Path, body: str) -> str:
    path.write_text("#!/usr/bin/env bash\n" + textwrap.dedent(body))
    path.chmod(0o755)
    return str(path)


class FleetLaunchTailnetGuardTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.app = self.tmp / "cmux cloud mvp.app"
        (self.app / "Contents").mkdir(parents=True)
        self.ents = self.tmp / "ents.plist"
        self.ents.write_text(PLAIN_ENTITLEMENTS)
        self.nc = self.tmp / "nc.txt"
        self.nc.write_text("Available network connection services in the current set (*=enabled):\n")
        self.daemon = self.tmp / "tailscaled-running"
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.env = dict(os.environ)
        self.env.update({
            "CMUX_GUARD_CODESIGN": stub(bin_dir / "codesign", f'cat "{self.ents}"\n'),
            "CMUX_GUARD_SCUTIL": stub(bin_dir / "scutil", f'cat "{self.nc}"\n'),
            "CMUX_GUARD_PGREP": stub(bin_dir / "pgrep", f'[[ -f "{self.daemon}" ]]\n'),
            "CMUX_GUARD_PLISTBUDDY": stub(bin_dir / "PlistBuddy", textwrap.dedent('''\
                python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); print(d["NSExtension"]["NSExtensionPointIdentifier"])' "$3"
                ''')),
            "CMUX_CI_STEP_KEY": "step-1",
        })

    def guard(self, **env):
        run_env = dict(self.env, **env)
        run_env = {k: v for k, v in run_env.items() if v is not None}
        return subprocess.run(["bash", "-c", 'source "$1"; cmux_fleet_launch_guard "$2"', "guard", str(LIB), str(self.app)],
                              env=run_env, capture_output=True, text=True, timeout=30)

    def add_appex(self, point: str):
        appex = self.app / "Contents" / "PlugIns" / "Tunnel.appex" / "Contents"
        appex.mkdir(parents=True)
        with open(appex / "Info.plist", "wb") as handle:
            plistlib.dump({"NSExtension": {"NSExtensionPointIdentifier": point}}, handle)

    def test_a_plain_bundle_launches(self):
        result = self.guard()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")

    def test_a_network_extension_entitlement_is_refused(self):
        self.ents.write_text(NE_ENTITLEMENTS)
        result = self.guard()
        self.assertEqual(result.returncode, 1)
        self.assertIn("refusing to launch cmux cloud mvp.app in a fleet step", result.stderr)
        self.assertIn("com.apple.developer.networking.networkextension", result.stderr)

    def test_a_packet_tunnel_appex_is_refused(self):
        self.add_appex("com.apple.networkextension.packet-tunnel")
        result = self.guard()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Tunnel.appex", result.stderr)

    def test_a_share_extension_is_not_a_vpn(self):
        self.add_appex("com.apple.share-services")
        self.assertEqual(self.guard().returncode, 0)

    def test_a_system_extension_is_refused(self):
        (self.app / "Contents" / "Library" / "SystemExtensions" / "x.systemextension").mkdir(parents=True)
        result = self.guard()
        self.assertEqual(result.returncode, 1)
        self.assertIn("system extension", result.stderr)

    def test_a_persons_shell_is_never_refused(self):
        self.ents.write_text(NE_ENTITLEMENTS)
        self.assertEqual(self.guard(CMUX_CI_STEP_KEY=None).returncode, 0)

    def test_a_host_on_the_apps_extension_is_named(self):
        self.nc.write_text("* (Connected) 2E525AFE VPN (io.tailscale.ipn.macsys) Tailscale [VPN:io.tailscale.ipn.macsys]\n")
        result = self.guard()
        self.assertEqual(result.returncode, 0)
        self.assertIn("TAILNET-AT-RISK", result.stderr)
        self.daemon.write_text("1")
        self.assertNotIn("TAILNET-AT-RISK", self.guard().stderr)

    def test_side_instance_launch_runs_the_guard_before_open(self):
        text = SIDE.read_text()
        self.assertIn('source "$(dirname "${BASH_SOURCE[0]}")/lib/tailnet-guard.sh"', text)
        launch = text[text.index("\n  launch)"):]
        guard_at = launch.index('cmux_fleet_launch_guard "$app"')
        self.assertLess(guard_at, launch.index("step_keychain\n"))
        self.assertLess(guard_at, launch.index('open "${open_args[@]}"') if 'open "${open_args[@]}"' in launch
                        else launch.index("open_args=("))


if __name__ == "__main__":
    unittest.main()
