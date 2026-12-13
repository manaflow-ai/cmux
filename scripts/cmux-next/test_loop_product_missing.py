#!/usr/bin/env python3
"""A slot whose built app is gone (DerivedData pruned) is not free, and keep-warm rebuilds it.

A disk prune left slots reading `free` with the built app gone; every lease died in
`side-instance make` with "no app at ...".
Run: python3 scripts/cmux-next/test_loop_product_missing.py
"""
import importlib.util
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class ProductMissing(unittest.TestCase):
    def test_missing_app_is_reported_and_present_app_is_not(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d) / "cmux DEV warm-a.app"
            state = {"ready": True, "app": str(app)}
            self.assertEqual(loop.product_missing(state), str(app))
            app.mkdir()
            self.assertIsNone(loop.product_missing(state))
        self.assertIsNone(loop.product_missing({"ready": False, "app": "/nope"}))
        self.assertIsNone(loop.product_missing({"ready": True}))

    def test_a_slot_with_no_product_is_unhealthy_not_free(self):
        s = {"slot": "a", "ready": True, "running": True, "unhealthy": ["built app is gone (/x); keep-warm rebuilds it"]}
        self.assertEqual(loop.slot_phase(s)[0], "unhealthy")




class LeanProfileCap(unittest.TestCase):
    def test_a_lean_profile_cap_holds_one_real_build(self):
        # a lean Mac's try profile is 9-14 GiB after a build; a 6 GiB cap made every next cargo cold (400-915 s)
        lean = loop.SIZES["lean"]
        self.assertGreaterEqual(float(lean["LOOP_PROFILE_CAP_GB"]), 14)
        self.assertGreater(float(lean["LOOP_CARGO_CAP_GB"]), float(lean["LOOP_PROFILE_CAP_GB"]))


if __name__ == "__main__":
    unittest.main()
