#!/usr/bin/env python3
"""scripts/ci/build_result.py keeps routing-only inputs out of a leg's key.

cold_darwin_reroute and cold_linux_x64_reroute only decide whether a cold leg on an owned runner stops before its
build so a warm route rebuilds it; they never change the bytes a green leg stores. The feat-cmux-next caller sets
cold_linux_x64_reroute and the nightly-next caller does not, so with the flag in the key the nightly's build-linux
legs never found the result the feat-cmux-next push had just stored for the same commit: commit 2da2955690, both
musl legs built again (about 13 min each) beside a hit on the darwin leg. Every input that changes the bytes (lto,
release_profile, ...) still keys.

Leo, 2026-12-13: "continue improving our ci... make it faster and faster!!!!"
"""
from __future__ import annotations

import importlib.util
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("build_result_routing", ROOT / "scripts" / "ci" / "build_result.py")
build_result = importlib.util.module_from_spec(SPEC)
sys.modules["build_result_routing"] = build_result
SPEC.loader.exec_module(build_result)

COMMIT = "a" * 40


def env(**inputs):
    base = {"version": f"0.0.0-r2.sha-{COMMIT}", "lto": "fat", "release_profile": "nightly",
            "cold_darwin_reroute": False, "cold_linux_x64_reroute": False}
    return {"BUILD_RESULT_COMMIT": COMMIT, "BUILD_RESULT_WORKFLOW_SHA": COMMIT, "BUILD_RESULT_TREE_KEY": "c" * 40,
            "BUILD_RESULT_INPUTS": json.dumps(base | inputs), "BUILD_RESULT_MATRIX": "{}"}


class RoutingInputs(unittest.TestCase):
    def test_a_reroute_flag_does_not_change_the_key(self):
        for name in ("cold_darwin_reroute", "cold_linux_x64_reroute"):
            with self.subTest(name=name):
                self.assertEqual(build_result.key(env()), build_result.key(env(**{name: True})))

    def test_inputs_that_change_the_bytes_still_key(self):
        for name, value in (("lto", "thin"), ("release_profile", "release")):
            with self.subTest(name=name):
                self.assertNotEqual(build_result.key(env()), build_result.key(env(**{name: value})))


if __name__ == "__main__":
    unittest.main()
