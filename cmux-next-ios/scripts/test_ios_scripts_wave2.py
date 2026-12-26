#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-next-ios/scripts Wave 2 Finale."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


sign_app = _load("isw2_sign_device_app", "sign_device_app.py")
tab_zoom = _load("isw2_tab_zoom", "tab_zoom_stress_report.py")
chief_bench = _load("isw2_chief_bench", "chief-bench.py")
fuj_report = _load("isw2_fuj_report", "first_user_journey_report.py")


class SignDeviceAppTests(unittest.TestCase):
    def _cms_bytes(self, payload: dict) -> bytes:
        xml = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
        return b"\x30\x82\x01\x00\x06\x09pkcs7-hdr" + xml + b"\x31\x00tail"

    def test_fast_cms_decode_and_mock_guards(self) -> None:
        payload = {"Name": "dev-profile", "UUID": "1111-2222", "Entitlements": {"get-task-allow": True}}
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "profiles"
            pdir.mkdir()
            good = pdir / "a.mobileprovision"
            good.write_bytes(self._cms_bytes(payload))
            non_der = pdir / "b.mobileprovision"
            non_der.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML))

            # 1. Fast path decodes DER CMS directly without forking; non-DER falls back to security cms.
            self.assertEqual(sign_app._decode_cms_plist_fast(str(good)), payload)
            self.assertIsNone(sign_app._decode_cms_plist_fast(str(non_der)))

            # 2. Monkeypatching subprocess.run disables fast path (100% mock-safe).
            calls = []
            xml_bytes = plistlib.dumps(payload, fmt=plistlib.FMT_XML)

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, stdout=xml_bytes, stderr=b"")

            with mock.patch.object(sign_app.subprocess, "run", side_effect=fake_run):
                loaded = sign_app.load_profiles([str(pdir)])
            self.assertEqual(len(loaded), 2)
            self.assertEqual(len(calls), 2)

            # 3. Fake `security` on PATH disables fast path (preserves PATH-injected test doubles).
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            fake_sec = fake_bin / "security"
            fake_sec.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            fake_sec.chmod(fake_sec.stat().st_mode | stat.S_IXUSR)
            with mock.patch.dict(os.environ, {"PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}):
                self.assertFalse(sign_app._can_fast_decode_profile())
                loaded_fake = sign_app.load_profiles([str(pdir)])
            self.assertEqual(loaded_fake, [])


class TabZoomReportTests(unittest.TestCase):
    def test_collect_matches_rows_and_matched_and_coverage(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "sub").mkdir()
            log = root / "sub/run.log"
            lines = ["noise line\n"] * 50
            lines.append("TABZOOM_BENCH_CONFIG " + json.dumps({"fixture": "M", "shape": "grid"}) + "\n")
            for rep in range(10):
                lines.append("TABZOOM_BENCH " + json.dumps({
                    "fixture": "M", "shape": "grid", "t": "T1", "variant": "tabs",
                    "rep": rep, "missed": 0, "benchStartMs": 12.5, "maxFPS": 60,
                }) + "\n")
            lines.append("TABZOOM_BENCH_UNDRIVEN " + json.dumps({"fixture": "M", "shape": "grid", "t": "T2", "variant": "done", "rep": 1, "why": "no card"}) + "\n")
            lines.append("TABZOOM_BENCH_CRASHED " + json.dumps({"fixture": "M", "shape": "grid", "afterReps": 10}) + "\n")
            log.write_text("".join(lines), encoding="utf-8")
            (root / "sub/shot.png").write_bytes(b"\x89PNG")

            c_rows, c_undriven, c_configs, c_crashed = tab_zoom.collect(root)
            self.assertEqual(c_rows, tab_zoom.rows(root))
            self.assertEqual(c_undriven, tab_zoom.matched(root, tab_zoom.UNDRIVEN))
            self.assertEqual(c_configs, tab_zoom.matched(root, tab_zoom.CONFIG))
            self.assertEqual(c_crashed, tab_zoom.matched(root, tab_zoom.CRASHED))
            self.assertEqual(len(c_rows), 10)
            self.assertEqual(len(c_undriven), 1)
            self.assertEqual(len(c_configs), 1)
            self.assertEqual(len(c_crashed), 1)
            short = tab_zoom.coverage(c_rows, c_configs, [("M", "grid")])
            self.assertFalse(any("T1 tabs" in s for s in short))
            self.assertTrue(any("T2 done: 0 of 10" in s for s in short))


class ChiefBenchAndFujTests(unittest.TestCase):
    def test_chief_bench_results_in_and_exported_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sub = root / "att"
            sub.mkdir()
            (sub / "manifest.json").write_text(json.dumps([{
                "attachments": [{"exportedFileName": "abc.json", "suggestedHumanReadableName": "chief-bench-history_0_abc.json"}]
            }]), encoding="utf-8")
            res = {"scenario": "history", "phases": {"open-cold": {"openMs": 120.0}}}
            (sub / "abc.json").write_text(json.dumps(res), encoding="utf-8")
            (root / "console.log").write_text("noise\nCMUX_CHIEF_BENCH_JSON " + json.dumps(res) + "\n", encoding="utf-8")
            (root / "ignore.png").write_bytes(b"\x89PNG\r\n")
            names = chief_bench.exported_names(root)
            self.assertEqual(names, {sub / "abc.json": "chief-bench-history_0_abc.json"})
            self.assertEqual(chief_bench.results_in(root), [res])

    def test_fuj_read_events_and_attachment_index(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "xcode.log"
            ev = {"cell": "ios/home", "event": "begin"}
            log.write_text("build line\n2026 FUJ " + json.dumps(ev) + "\nnot fuj\n", encoding="utf-8")
            att = root / "screens/nested"
            att.mkdir(parents=True)
            (att / "manifest.json").write_text(json.dumps([{
                "attachments": [{"exportedFileName": "x.png", "suggestedHumanReadableName": "fuj-home.png"}]
            }]), encoding="utf-8")
            self.assertEqual(fuj_report.read_events([log]), [ev])
            self.assertEqual(fuj_report.attachment_index(root / "screens"), {"fuj-home.png": att / "x.png"})


if __name__ == "__main__":
    unittest.main()
