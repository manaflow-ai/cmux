#!/usr/bin/env python3
"""scripts/ci/ios_sim_run.py: a slot takes test/shots/build at a ref, the fleet keeps the rest, and a slot that ran
nothing falls back to `cmux-ci run` with the caller's own flags."""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_sim_run as m  # noqa: E402


class FleetView(unittest.TestCase):
    def test_slot_takes_a_plain_test_step(self):
        v = m.fleet_view(["--class", "simulator", "--script", m.SIM_SCRIPT, "--ref", "abc123", "--arg", "test",
                          "--arg", "only=Kit/Suite", "--arg", "video", "--artifact", "out/e.zip", "--key", "k",
                          "--no-supersede", "--timeout", "3600"])
        self.assertEqual(v["why"], [])
        self.assertEqual(v["words"], ["test", "only=Kit/Suite", "video"])
        self.assertEqual(v["timeout"], 3600)
        self.assertEqual((v["ref"], v["artifact"]), ("abc123", "out/e.zip"))

    def test_shots_and_build_go_to_a_slot(self):
        for mode in ("shots", "build"):
            self.assertEqual(m.fleet_view(["--ref", "a", "--arg", mode])["why"], [])

    def test_fleet_only_steps_stay_on_the_fleet(self):
        cases = [["--ref", "a", "--arg", "pair-e2e"], ["--ref", "a", "--arg", "bench"],
                 ["--ref", "a", "--arg", "shots", "--arg", "try=dev"],
                 ["--ref", "a", "--arg", "shots", "--arg", "handoff=x", "--sign-in", "agent"],
                 ["--ref", "a", "--arg", "test", "--target-worker", "cmux74"], ["--arg", "test"]]
        for argv in cases:
            self.assertTrue(m.fleet_view(argv)["why"], argv)

    def test_equals_form(self):
        v = m.fleet_view(["--ref=abc", "--arg=shots", "--artifact=x.zip", "--timeout=900"])
        self.assertEqual(v["timeout"], 900)
        self.assertEqual((v["ref"], v["words"], v["artifact"], v["why"]), ("abc", ["shots"], "x.zip", []))


class Routes(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.log = self.tmp / "client.log"
        client = self.tmp / "cmux-ci"
        client.write_text(f"#!/bin/sh\necho \"$@\" >> {self.log}\nexit 0\n")
        client.chmod(client.stat().st_mode | stat.S_IEXEC)
        self.client = str(client)

    def fake_ios_live(self, take_rc: int, test_out: str, test_rc: int = 0, *, stall: bool = False,
                      drop_rc: int = 0) -> None:
        live = self.tmp / "ios-live"
        live.write_text(textwrap.dedent(f"""\
            #!/bin/sh
            case "$1 $2" in
              "lease take") echo cloud-mac-1/s2; exit {take_rc} ;;
              "lease drop") touch "{self.tmp / 'drop.log'}"; exit {drop_rc} ;;
            esac
            [ "$1" = test ] || exit 9
            printf '%s\\n' "{test_out}"
            {"exec sleep 30" if stall else f"exit {test_rc}"}
            """))
        live.chmod(live.stat().st_mode | stat.S_IEXEC)
        self.orig = m.IOS_LIVE
        m.IOS_LIVE = live
        self.addCleanup(setattr, m, "IOS_LIVE", self.orig)

    def test_no_free_slot_falls_back_to_the_fleet_with_the_same_flags(self):
        self.fake_ios_live(1, "")
        rc = m.main(["--client", self.client, "--ref", "abc", "--arg", "test", "--key", "k1"])
        self.assertEqual(rc, 0)
        self.assertEqual(self.log.read_text().split(),
                         ["run", "--class", "simulator", "--script", m.SIM_SCRIPT, "--ref", "abc", "--arg", "test",
                          "--key", "k1"])

    def test_slot_result_is_the_verdict_and_the_fleet_is_not_called(self):
        ev = self.tmp / "ev"
        ev.mkdir()
        (ev / "evidence.zip").write_bytes(b"PK")
        out = f"ios-live: test 20261129T1400Z-1 exit 3; waited 0 s for the slot, ran 41 s; end to end 50 s; evidence: {ev}"
        self.fake_ios_live(0, out, 3)
        dest = self.tmp / "a" / "e.zip"
        rc = m.main(["--client", self.client, "run", "--ref", "abc", "--arg", "shots", "--artifact", str(dest)])
        self.assertEqual(rc, 3)
        self.assertFalse(self.log.exists())
        self.assertEqual(dest.read_bytes(), b"PK")

    def test_slot_step_with_no_verdict_goes_to_the_fleet(self):
        # 2026-12-04: a full disk on the slot's host makes cmux-next-ios-sim.sh exit 75 (scripts/ci/ios_sim_enospc.py),
        # a kill 143: the host's, not the change's. The fleet runs it; --via slot ends as if no slot ran it.
        ev = self.tmp / "ev"
        ev.mkdir()
        (ev / "evidence.zip").write_bytes(b"PK")
        for rc in (75, 143, 69, 124, 137):
            self.log.unlink(missing_ok=True)
            out = f"ios-live: test 20261204T1700Z-1 exit {rc}; waited 0 s for the slot, ran 9 s; end to end 12 s; evidence: {ev}"
            self.fake_ios_live(0, out, rc)
            self.assertEqual(m.main(["--client", self.client, "--ref", "abc", "--arg", "test", "--key", "k"]), 0, rc)
            self.assertIn("--arg test", self.log.read_text(), rc)
            self.log.unlink()
            self.assertEqual(m.main(["--via", "slot", "--client", self.client, "--ref", "abc", "--arg", "test"]),
                             m.NO_SLOT_EXIT, rc)
            self.assertFalse(self.log.exists(), rc)
        # A test verdict stays the slot's.
        out = f"ios-live: test 20261204T1700Z-1 exit 1; waited 0 s for the slot, ran 9 s; end to end 12 s; evidence: {ev}"
        self.fake_ios_live(0, out, 1)
        self.assertEqual(m.main(["--client", self.client, "--ref", "abc", "--arg", "test"]), 1)
        self.assertFalse(self.log.exists())
        self.assertEqual(m.SLOT_NO_VERDICT, __import__("ios_verify").SLOT_NO_VERDICT)

    def test_slot_that_gave_no_result_falls_back(self):
        self.fake_ios_live(0, "ios-live: test-start failed", 1)
        self.assertEqual(m.main(["--client", self.client, "--ref", "abc", "--arg", "test"]), 0)
        self.assertIn("--arg test", self.log.read_text())

    def test_slot_timeout_releases_lease_and_falls_back_with_detach(self):
        self.fake_ios_live(0, "ios-live: test started", stall=True, drop_rc=1)
        drop = self.tmp / "drop.log"
        args = ["--client", self.client, "--ref", "abc", "--arg", "test", "--timeout=1", "--detach"]
        self.assertEqual(m.main(args), 0)
        self.assertTrue(drop.exists())
        self.assertEqual(self.log.read_text().split(),
                         ["run", "--class", "simulator", "--script", m.SIM_SCRIPT, "--ref", "abc", "--arg", "test",
                          "--timeout=1", "--detach"])
        drop.unlink()
        self.log.unlink()
        self.assertEqual(m.main(["--via", "slot", *args]), m.NO_SLOT_EXIT)
        self.assertTrue(drop.exists())
        self.assertFalse(self.log.exists())

    def test_via_fleet_and_via_slot(self):
        self.fake_ios_live(1, "")
        self.assertEqual(m.main(["--via", "slot", "--client", self.client, "--ref", "a", "--arg", "test"]),
                         m.NO_SLOT_EXIT)
        self.assertFalse(self.log.exists())
        self.assertEqual(m.main(["--via", "fleet", "--client", self.client, "--ref", "a", "--arg", "test"]), 0)
        self.assertTrue(self.log.exists())

    def test_wrapper_runs(self):
        p = subprocess.run([str(ROOT / "scripts/ci/ios-sim-run"), "--via", "fleet", "--client", self.client,
                            "--ref", "a", "--arg", "pair-e2e"], capture_output=True, text=True,
                           env={**os.environ, "CMUX_IOS_SIM_VIA": ""})
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("route fleet", p.stderr)


if __name__ == "__main__":
    unittest.main()
