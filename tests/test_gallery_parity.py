#!/usr/bin/env python3
"""scripts/gallery-matrix/parity.py drives the cmux-shotdiff binary (F1) and maps its verdict.

A stand-in binary ($CMUX_SHOTDIFF) records the spec it got and answers pass, fail or a size fail,
so the test needs no Rust build: it checks the pairing, the spec keys, the verdicts and the exit codes.
"""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PARITY = ROOT / "scripts" / "gallery-matrix" / "parity.py"

FAKE = """#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
base, head = args[1], args[2]
spec = json.load(open(args[args.index("--spec") + 1]))
open(sys.argv[0] + ".specs", "a").write(json.dumps(spec) + "\\n")
name = head.rsplit("/", 1)[-1]
if "size" in name:
    verdict = {"pass": False, "reasons": ["size: base 10x10, head 20x20"], "ssim": None, "changed_ratio": 1.0}
elif "differs" in name:
    verdict = {"pass": False, "reasons": ["ssim 0.5 < 0.97"], "ssim": 0.5, "changed_ratio": 0.3, "boxes": []}
else:
    verdict = {"pass": True, "reasons": [], "ssim": 1.0, "changed_ratio": 0.0, "boxes": []}
json.dump(verdict, open(args[args.index("--json") + 1], "w"))
sys.exit(0 if verdict["pass"] else 1)
"""


def load_parity():
    spec = importlib.util.spec_from_file_location("gallery_parity", PARITY)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader
    spec.loader.exec_module(module)
    return module


class ParityTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="parity-test-"))
        self.fake = self.tmp / "cmux-shotdiff"
        self.fake.write_text(FAKE)
        self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR)
        self.linux, self.mac = self.tmp / "linux", self.tmp / "mac"
        rows = []
        for case in ("e1--same", "e1--differs", "e2--size"):
            rows.append({"id": case, "engine": "chromium", "screenshot": f"{case}.png", "params": {"entry": case.split("--")[0]}})
        for folder in (self.linux, self.mac):
            folder.mkdir()
            for row in rows:
                (folder / row["screenshot"]).write_bytes(b"png")
        (self.linux / "results.json").write_text(json.dumps(rows + [{"id": "e3--only", "engine": "webkit", "screenshot": "x.png"}]))
        (self.mac / "results.json").write_text(json.dumps(rows))
        self.tolerances = self.tmp / "tol.json"
        self.tolerances.write_text(json.dumps({"_comment": "x", "default": {"min_ssim": 0.97, "channel_tolerance": 48},
                                               "entries": {"e2": {"mac_only": True, "why": "test"}}}))

    def run_parity(self, *extra: str) -> subprocess.CompletedProcess:
        env = dict(os.environ, CMUX_SHOTDIFF=str(self.fake))
        return subprocess.run([sys.executable, str(PARITY), "--linux", str(self.linux), "--mac", str(self.mac),
                               "--tolerances", str(self.tolerances), "--out", str(self.tmp / "p.json"), *extra],
                              capture_output=True, text=True, env=env, timeout=60)

    def test_verdicts_and_spec(self) -> None:
        done = self.run_parity()
        self.assertEqual(done.returncode, 0, done.stderr)
        report = json.loads((self.tmp / "p.json").read_text())
        self.assertEqual(report["totals"], {"same": 1, "differs": 1, "size": 1, "missing": 1})
        specs = [json.loads(line) for line in (self.fake.parent / "cmux-shotdiff.specs").read_text().splitlines()]
        self.assertTrue(specs)
        for spec in specs:
            self.assertEqual(spec, {"min_ssim": 0.97, "channel_tolerance": 48})

    def test_strict_ignores_mac_only(self) -> None:
        self.assertEqual(self.run_parity("--strict").returncode, 1)
        tol = json.loads(self.tolerances.read_text())
        tol["entries"]["e1"] = {"mac_only": True, "why": "test"}
        tol["entries"]["e3"] = {"mac_only": True, "why": "test"}
        self.tolerances.write_text(json.dumps(tol))
        self.assertEqual(self.run_parity("--strict").returncode, 0)

    def test_unknown_spec_key_is_an_error(self) -> None:
        self.tolerances.write_text(json.dumps({"default": {"ssim_min": 0.97}, "entries": {}}))
        done = self.run_parity()
        self.assertEqual(done.returncode, 2)
        self.assertIn("ssim_min", done.stderr)

    def test_missing_binary_is_an_error(self) -> None:
        module = load_parity()
        env = dict(os.environ)
        os.environ["CMUX_SHOTDIFF"] = str(self.tmp / "absent")
        empty = self.tmp / "empty-path"
        empty.mkdir()
        os.environ["PATH"] = str(empty)
        try:
            if not (module.REPO / "cmux-tui" / "target" / "release" / "cmux-shotdiff").is_file():
                with self.assertRaises(module.ShotdiffError):
                    module.shotdiff_binary()
        finally:
            os.environ.clear()
            os.environ.update(env)

    def test_shipped_tolerances_use_spec_keys(self) -> None:
        module = load_parity()
        shipped = json.loads((ROOT / "scripts" / "gallery-matrix" / "parity-tolerances.json").read_text())
        for name, bounds in [("default", shipped["default"]), *shipped.get("entries", {}).items()]:
            keys = set(bounds) - {"mac_only", "why"}
            self.assertLessEqual(keys, set(module.SPEC_KEYS), name)


if __name__ == "__main__":
    unittest.main()
