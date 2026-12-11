"""ios_verify.workers_from fails closed: with no fleet registry it refuses every named worker, since none can be told
from Leo's GUI Macs (cmux#79266, 2026-12-10: CI had no registry, FORBIDDEN_WORKERS was empty, one of his Macs passed).
Each case imports ios_verify in a fresh `python3 -I` with HOME and FLEET_REGISTRY under its own temp directory, as a
CI runner has them. Usage: python3 cmux/tests/test_ios_verify_forbidden.py"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
PROBE = ("import sys; sys.path.insert(0, sys.argv[1]); import ios_verify\n"
         "try:\n    print('ok', ios_verify.workers_from(sys.argv[2]))\n"
         "except SystemExit as e:\n    print('refused', e)\n")


class FailClosed(unittest.TestCase):
    def run_with(self, spec: str, machines: dict | None) -> str:
        with tempfile.TemporaryDirectory() as home:
            env = {k: v for k, v in os.environ.items() if k not in ("FLEET_REGISTRY", "HOME", "XDG_CONFIG_HOME")}
            env["HOME"] = home
            if machines is not None:
                reg = Path(home) / "registry.json"
                reg.write_text(json.dumps({"machines": machines}))
                env["FLEET_REGISTRY"] = str(reg)
            done = subprocess.run([sys.executable, "-I", "-c", PROBE, str(CI), spec], capture_output=True, text=True,
                                  env=env, timeout=60, check=False)
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        return done.stdout.strip()

    def test_no_registry_refuses_any_named_worker(self):
        for spec in ("gui-mac-a", "gui-mac-b.local", "build-mac-c"):
            with self.subTest(spec=spec):
                self.assertTrue(self.run_with(spec, None).startswith("refused"), spec)

    def test_no_registry_and_no_names_places_automatically(self):
        self.assertEqual(self.run_with("", None), "ok []")

    def test_a_registry_refuses_leos_macs_and_takes_fleet_hosts(self):
        machines = {"leo-mac": {"owner": "leo"}, "mini-1": {"owner": "fleet"}}
        self.assertTrue(self.run_with("mini-1,leo-mac.local", machines).startswith("refused"))
        self.assertEqual(self.run_with("mini-1", machines), "ok ['mini-1']")


if __name__ == "__main__":
    unittest.main()
