#!/usr/bin/env python3
"""A warm slot seals its side copy with one stable identity, so a Screen Recording grant survives a rebuild.

2026-12-16: slot rebuilds re-sealed the side copy ad hoc; its designated requirement was only its cdhash, so every
rebuild was a new app to macOS and the grant stopped applying.
Run: python3 scripts/cmux-next/test_loop_slot_sign.py
"""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

SIGN = {"CMUX_SIDE_SIGN_IDENTITY": "A" * 40, "CMUX_SIDE_SIGN_KEYCHAIN": "/tmp/kc"}


class SideEnv(unittest.TestCase):
    def call(self, *args):
        with mock.patch.object(loop, "run") as run, mock.patch.object(loop, "slot_sign_env", return_value=SIGN), \
                mock.patch.object(loop, "side_root", return_value=None):
            loop.side({"checkout": Path("/x")}, *args)
        return run.call_args.kwargs.get("env") or {}

    def test_sealing_verbs_get_the_identity(self):
        for verb in loop.SEALING_SIDE_VERBS:
            self.assertEqual(self.call(verb, "warm-a").get("CMUX_SIDE_SIGN_IDENTITY"), "A" * 40, verb)

    def test_other_verbs_do_not(self):
        self.assertNotIn("CMUX_SIDE_SIGN_IDENTITY", self.call("status", "warm-a"))

    def test_no_identity_seals_ad_hoc(self):
        with mock.patch.object(loop, "slot_sign_identity", return_value={"error": "nope"}):
            self.assertEqual(loop.slot_sign_env(), {})


@unittest.skipUnless(sys.platform == "darwin", "macOS keychain and codesign")
class RealIdentity(unittest.TestCase):
    def test_two_seals_keep_one_designated_requirement(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            with mock.patch.object(loop, "SIGN_KEYCHAIN", t / "kc.keychain-db"), \
                    mock.patch.object(loop, "SIGN_SECRET", t / "cfg/pw"):
                got = loop.slot_sign_identity()
                self.assertIn("identity", got, got)
                self.assertEqual(loop.slot_sign_identity()["identity"], got["identity"])
                self.assertEqual((t / "cfg/pw").stat().st_mode & 0o777, 0o600)
                reqs = []
                for build in range(2):
                    b = t / f"probe{build}"
                    subprocess.run(["cp", "/bin/echo", str(b)], check=True)
                    with open(b, "ab") as fh:
                        fh.write(bytes([build]))  # a different build: a different cdhash
                    subprocess.run(["codesign", "--force", "--sign", got["identity"], "--keychain", got["keychain"],
                                    "--identifier", "probe", "--timestamp=none", str(b)], check=True,
                                   capture_output=True)
                    dr = subprocess.run(["codesign", "-dr", "-", str(b)], capture_output=True, text=True).stdout
                    self.assertIn("certificate leaf", dr)
                    reqs.append(dr.split("=>", 1)[-1].strip())
                self.assertEqual(reqs[0], reqs[1])
                subprocess.run(["security", "delete-keychain", str(t / "kc.keychain-db")], capture_output=True)


if __name__ == "__main__":
    unittest.main()
