#!/usr/bin/env python3
"""Parity and safety tests for cmux-next-android/scripts Wave 1 optimizations."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parent
for extra in (SCRIPTS, SCRIPTS / "resources"):
    if str(extra) not in sys.path:
        sys.path.insert(0, str(extra))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


DEV_FFI = _load("_aw1_dev_ffi", "dev_ffi.py")
IMP_STR = _load("_aw1_imp_str", "resources/import_ios_strings.py")
VAL_PM = _load("_aw1_val_pm", "validate-parity-matrix.py")
CAP_SC = _load("_aw1_cap_sc", "capture-scenes.py")
DEV_VER = _load("_aw1_dev_ver", "dev_verify.py")


class AndroidScriptsWave1Tests(unittest.TestCase):
    def test_dev_ffi_walk_excludes_and_rejects_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "src/lib.rs").write_text("pub fn ok() {}", encoding="utf-8")
            (root / "target").mkdir()
            (root / "target/skip.rs").write_text("skip", encoding="utf-8")
            got = sorted(DEV_FFI.walk(root, {root / "target"}))
            self.assertEqual(got, [root / "src/lib.rs"])
            os.symlink(root / "src/lib.rs", root / "src/link.rs")
            with self.assertRaises(ValueError):
                list(DEV_FFI.walk(root, {root / "target"}))

    def test_import_ios_strings_single_pass_call_sites_and_unresolved(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "app/src/main/java"
            src.mkdir(parents=True)
            (src / "Screen.kt").write_text(
                "val a = R.string.ios_chat_send\nval b = R.string.ios_missing_key\n",
                encoding="utf-8",
            )
            (root / "build").mkdir()
            (root / "build/Gen.kt").write_text("val c = R.string.ios_ignored_in_build\n", encoding="utf-8")
            report = root / "out/report.json"
            IMP_STR.write_report(report, [{"name": "ios_chat_send"}], Counter(), root)
            doc = json.loads(report.read_text(encoding="utf-8"))
            self.assertEqual(
                doc["android_call_sites"],
                {"ios_chat_send": [{"file": "app/src/main/java/Screen.kt", "line": 1}]},
            )
            self.assertEqual(doc["unresolved_android_resources"], ["ios_missing_key"])

    def test_validate_parity_matrix_android_tests_and_passed_tests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            kt_dir = root / "app/src/test/java/dev/cmux/android"
            kt_dir.mkdir(parents=True)
            (kt_dir / "SampleTest.kt").write_text(
                "class SampleTest {\n  @Test fun alpha() {}\n}\n",
                encoding="utf-8",
            )
            (kt_dir / "Helper.kt").write_text("object Helper {}\n", encoding="utf-8")
            with mock.patch.object(VAL_PM, "ANDROID", root):
                self.assertEqual(VAL_PM.android_tests(), {"SampleTest#alpha"})

            xml_dir = root / "results"
            xml_dir.mkdir()
            (xml_dir / "TEST-SampleTest.xml").write_text(
                '<testsuite><testcase classname="dev.cmux.android.SampleTest" name="alpha"/>'
                '<testcase classname="dev.cmux.android.SampleTest" name="beta"><failure/></testcase></testsuite>',
                encoding="utf-8",
            )
            self.assertEqual(VAL_PM.passed_tests([xml_dir]), {"SampleTest#alpha"})

    def test_capture_scenes_completed_movie_single_read_parity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            vid = td / "batch.mp4"
            fr = td / "scene1.png"
            vid.write_bytes(b"fake-mp4-bytes")
            fr.write_bytes(b"fake-png-bytes")
            sidecar = {
                "evidence": {"scene1": {"recording": {"key": "batch", "android": [0, 1]}}},
                "sha256": {
                    "batch.mp4": hashlib.sha256(b"fake-mp4-bytes").hexdigest(),
                    "scene1.png": hashlib.sha256(b"fake-png-bytes").hexdigest(),
                },
            }
            vid.with_suffix(".json").write_text(json.dumps(sidecar), encoding="utf-8")
            inspected: list[str] = []
            with mock.patch.dict(CAP_SC.REPORT, {"inspect_media": lambda data, ext: inspected.append(ext)}):
                self.assertTrue(CAP_SC.completed_movie(vid, [fr]))
            self.assertEqual(inspected, [".mp4", ".png"])

    def test_dev_verify_outcomes_and_expected_cached_reads(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            kt = td / "app/src/androidTest/java/dev/cmux/android/DemoTest.kt"
            kt.parent.mkdir(parents=True)
            kt.write_text("class DemoTest {\n  @Test fun one() {}\n  @Test fun two() {}\n}\n", encoding="utf-8")
            with mock.patch.object(DEV_VER, "ANDROID", td):
                exp = DEV_VER._expected("dev.cmux.android.DemoTest#one,dev.cmux.android.DemoTest#two")
            self.assertEqual(exp, {("dev.cmux.android.DemoTest", "one"), ("dev.cmux.android.DemoTest", "two")})
            out = (
                "INSTRUMENTATION_STATUS: class=dev.cmux.android.DemoTest\n"
                "INSTRUMENTATION_STATUS: test=one\n"
                "INSTRUMENTATION_STATUS: numtests=2\n"
                "INSTRUMENTATION_STATUS_CODE: 1\n"
                "INSTRUMENTATION_STATUS: class=dev.cmux.android.DemoTest\n"
                "INSTRUMENTATION_STATUS: test=one\n"
                "INSTRUMENTATION_STATUS: numtests=2\n"
                "INSTRUMENTATION_STATUS_CODE: 0\n"
                "INSTRUMENTATION_STATUS: class=dev.cmux.android.DemoTest\n"
                "INSTRUMENTATION_STATUS: test=two\n"
                "INSTRUMENTATION_STATUS: numtests=2\n"
                "INSTRUMENTATION_STATUS_CODE: 1\n"
                "INSTRUMENTATION_STATUS: class=dev.cmux.android.DemoTest\n"
                "INSTRUMENTATION_STATUS: test=two\n"
                "INSTRUMENTATION_STATUS: numtests=2\n"
                "INSTRUMENTATION_STATUS_CODE: 0\n"
                "OK (2 tests)\n"
                "INSTRUMENTATION_CODE: -1\n"
            )
            self.assertEqual(
                DEV_VER._outcomes(out, exp),
                {("dev.cmux.android.DemoTest", "one"): "passed", ("dev.cmux.android.DemoTest", "two"): "passed"},
            )


if __name__ == "__main__":
    unittest.main()
