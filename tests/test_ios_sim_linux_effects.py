"""scripts/ci/ios-sim-linux-test.sh runs the pool phones with full effects (Reduce Motion off, as on a Mac simulator)
and gives each sharded target 1500 s.

RFD 0051 simsdk cutover: run cmuxterm-hq 46210095237 failed WorkspacesPullToRefreshTests "the slot closed in 1 frames"
only on Linux, because the phones are baked with Reduce Motion on, and cut CmuxMobileLiveTests and
CmuxMobileTerminalTests at 900 s while they still passed tests.
"""

from __future__ import annotations

import os
import plistlib
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios-sim-linux-test.sh"

PHONE = """#!/usr/bin/env bash
echo "$*" >> "$CALLS"
"""
SHARD = """#!/usr/bin/env bash
echo "shard $*" >> "$CALLS"
"""


class Effects(unittest.TestCase):
    def run_script(self, *args: str, shard: bool = True, env: dict | None = None) -> list[str]:
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            build = d / "b"
            (build / "Products").mkdir(parents=True)
            targets = [{"BlueprintName": n, "TestBundlePath": f"__TESTROOT__/{n}.xctest"} for n in ("A", "B", "C")]
            with open(build / "Products" / "Kit.xctestrun", "wb") as f:
                plistlib.dump({"TestConfigurations": [{"TestTargets": targets}], "__xctestrun_metadata__": {"FormatVersion": 2}}, f)
            products = d / "p"
            products.mkdir()
            with tarfile.open(products / "ios-sim-build.tar.gz", "w:gz") as t:
                t.add(build / "Products", arcname="Products")
            (d / "plat").mkdir()
            with tarfile.open(products / "ios-sim-xctest-platform.tar.gz", "w:gz") as t:
                t.add(d / "plat", arcname="plat")
            phone, sh = d / "phone", d / "shard.sh"
            phone.write_text(PHONE)
            sh.write_text(SHARD)
            phone.chmod(0o755)
            calls = d / "calls"
            e = {**os.environ, "CALLS": str(calls), "FLEET_PHONE_CLI": str(phone), "SIMSDK_PHONES": "2",
                 "CMUX_CI_ARTIFACT_DIR": str(d / "out"), "RUNNER_TEMP": str(d), "XDG_RUNTIME_DIR": str(d)}
            e.pop("SIMSDK_EFFECTS", None)
            if shard:
                e["FLEET_PHONE_SHARD"] = str(sh)
            e.update(env or {})
            subprocess.run(["bash", str(SCRIPT), str(products), *args], env=e, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            return calls.read_text().splitlines() if calls.exists() else []

    def test_every_sharded_phone_gets_full_effects_before_the_tests(self) -> None:
        calls = self.run_script()
        self.assertIn("--device pool1 effects full", calls)
        self.assertIn("--device pool2 effects full", calls)
        shard = next(i for i, c in enumerate(calls) if c.startswith("shard "))
        self.assertLess(calls.index("--device pool2 effects full"), shard)
        self.assertIn("--timeout 1500", calls[shard])

    def test_one_phone_gets_full_effects(self) -> None:
        calls = self.run_script(shard=False)
        self.assertIn("--device pool1 effects full", calls)
        test = next(i for i, c in enumerate(calls) if " test " in f" {c} ")
        self.assertLess(calls.index("--device pool1 effects full"), test)

    def test_reduced_keeps_the_bake(self) -> None:
        self.assertFalse([c for c in self.run_script("effects=reduced") if "effects" in c])
        self.assertFalse([c for c in self.run_script(env={"SIMSDK_EFFECTS": "reduced"}) if "effects" in c])


if __name__ == "__main__":
    unittest.main()
