#!/usr/bin/env python3
"""scripts/signed-app-manifest.py: Mach-O detection, the codesign parsers, the encoded log line and the compare."""
from __future__ import annotations

import importlib.util
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("signed_app_manifest", ROOT / "scripts" / "signed-app-manifest.py")
sam = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sam)

ENTS = {"com.apple.security.cs.allow-jit": True}
REQ = 'identifier "com.cmuxterm.app.nightly" and anchor apple generic and certificate leaf[subject.OU] = "TEAM"'


def entry(identifier="com.cmuxterm.app.nightly", ents=ENTS, req=REQ, team="TEAM"):
    return {"signed": True, "identifier": identifier, "team": team, "entitlements": ents, "requirement": req}


def manifest(**machos):
    return {"app": "cmux NIGHTLY.app", "main": "Contents/MacOS/cmux", "machos": {
        "Contents/MacOS/cmux": entry(), **{k.replace("__", "/"): v for k, v in machos.items()}}}


class MachoDetection(unittest.TestCase):
    def test_magic_bytes(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d) / "x.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "MacOS" / "x").write_bytes(b"\xcf\xfa\xed\xfe" + b"\0" * 12)
            (app / "Contents" / "fat").write_bytes(b"\xca\xfe\xba\xbe\0\0\0\2" + b"\0" * 8)
            (app / "Contents" / "Java.class").write_bytes(b"\xca\xfe\xba\xbe\0\0\0\x41" + b"\0" * 8)
            (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "x"}))
            (app / "Contents" / "link").symlink_to("MacOS/x")
            self.assertEqual(sam.macho_files(app), ["Contents/MacOS/x", "Contents/fat"])
            self.assertEqual(sam.main_executable(app), "Contents/MacOS/x")


class Parsers(unittest.TestCase):
    def test_details(self):
        text = "Executable=/a\nIdentifier=com.x\nFormat=app bundle\nTeamIdentifier=ABCDE12345\n"
        self.assertEqual(sam.parse_details(text), {"identifier": "com.x", "team": "ABCDE12345"})
        self.assertIsNone(sam.parse_details("Identifier=a\nTeamIdentifier=not set\n")["team"])

    def test_entitlements(self):
        raw = b"Executable=/a\n" + plistlib.dumps({"b": True, "a": [b"\x01"]})
        self.assertEqual(sam.parse_entitlements(raw), {"a": [{"data": "AQ=="}], "b": True})
        self.assertEqual(sam.parse_entitlements(b""), {})

    def test_requirement(self):
        self.assertEqual(sam.parse_requirement("Executable=/a\ndesignated => " + REQ + "\n"), REQ)
        self.assertEqual(sam.parse_requirement("# designated => cdhash H\"ab\"\n"), 'cdhash H"ab"')


class EncodedLine(unittest.TestCase):
    def test_round_trip_takes_last_line(self):
        first, second = manifest(), manifest(**{"Contents__Helpers__h": entry("h")})
        log = "noise\n" + sam.encode(first) + "\n[12:00] " + sam.encode(second) + "\n"
        self.assertEqual(sam.decode_log(log), json.loads(json.dumps(second)))
        self.assertIsNone(sam.decode_log("nothing here"))


class Compare(unittest.TestCase):
    def test_match_counts_one_sided_files(self):
        live = manifest(**{"Contents__Frameworks__cef": entry("cef")})
        shadow = manifest(**{"Contents__Resources__pack": entry("pack")})
        ok, report = sam.compare(live, shadow)
        self.assertTrue(ok, report)
        self.assertIn("compared: 1 (live only: 1, shadow only: 1)", report)

    def test_each_field_mismatches(self):
        for change in ({"identifier": "other"}, {"team": "OTHER"}, {"ents": {}}, {"req": "cdhash H\"00\""}):
            shadow = manifest()
            shadow["machos"]["Contents/MacOS/cmux"] = entry(**change)
            ok, report = sam.compare(manifest(), shadow)
            self.assertFalse(ok, change)
            self.assertIn("MISMATCH", report)

    def test_bundle_id_before_the_identity_step(self):
        live = manifest()
        live["bundle_id"] = "com.cmuxterm.app.nightly"
        shadow = manifest(**{"Contents__Helpers__h": entry("com.cmuxterm.app.helper")})
        shadow["bundle_id"] = "com.cmuxterm.app"
        shadow["machos"]["Contents/MacOS/cmux"] = entry("com.cmuxterm.app", req=REQ.replace(".nightly", ""))
        live["machos"]["Contents/Helpers/h"] = entry("com.cmuxterm.app.helper")
        ok, report = sam.compare(live, shadow)
        self.assertTrue(ok, report)
        self.assertIn("is read as `com.cmuxterm.app.nightly`", report)
        shadow["machos"]["Contents/MacOS/cmux"] = entry("com.cmuxterm.other")
        self.assertFalse(sam.compare(live, shadow)[0])

    def test_unsigned_and_missing_main(self):
        shadow = manifest()
        shadow["machos"]["Contents/MacOS/cmux"] = {"signed": False}
        self.assertFalse(sam.compare(manifest(), shadow)[0])
        shadow = manifest()
        del shadow["machos"]["Contents/MacOS/cmux"]
        self.assertFalse(sam.compare(manifest(), shadow)[0])

    def test_cli_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            live, shadow, log, summary = (Path(d) / n for n in ("l.json", "s.json", "s.log", "sum.md"))
            live.write_text(json.dumps(manifest()))
            log.write_text("x\n" + sam.encode(manifest()) + "\n")
            self.assertEqual(sam.run(["compare", str(live), str(log), "--summary", str(summary)]), 0)
            self.assertIn("match", summary.read_text())
            other = manifest()
            other["machos"]["Contents/MacOS/cmux"] = entry(team="OTHER")
            shadow.write_text(json.dumps(other))
            self.assertEqual(sam.run(["compare", str(live), str(shadow)]), 1)
            self.assertEqual(sam.run(["compare", str(live), str(Path(d) / "missing.log")]), 2)
            (Path(d) / "empty.log").write_text("no line\n")
            self.assertEqual(sam.run(["compare", str(live), str(Path(d) / "empty.log")]), 2)


if __name__ == "__main__":
    unittest.main()
