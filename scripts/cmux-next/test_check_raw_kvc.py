#!/usr/bin/env python3
"""Tests for check-raw-kvc.py: raw KVC fails (even with a crash-allow), CheckedKVC and the allowlist pass."""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("raw_kvc", Path(__file__).with_name("check-raw-kvc.py"))
raw_kvc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(raw_kvc)


class RawKVC(unittest.TestCase):
    def check(self, files: dict[str, str]) -> list[str]:
        root = Path(tempfile.mkdtemp())
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        return raw_kvc.violations(str(root), list(files))

    def test_the_nightly_crash_shape_fails_despite_its_guard_and_crash_allow(self):
        crashed = (
            "guard webView.responds(to: setter) else { return } // crash-allow: same guard\n"
            "webView.setValue(false, forKey: \"_addsVisitedLinks\")\n"
            "return (webView.value(forKey: \"_addsVisitedLinks\") as? NSNumber)?.boolValue\n"
        )
        failures = self.check({"Sources/CmuxNextBrowser/A.swift": crashed})
        self.assertEqual([f.split(": ")[0] for f in failures],
                         ["Sources/CmuxNextBrowser/A.swift:2", "Sources/CmuxNextBrowser/A.swift:3"])

    def test_a_call_across_lines_and_forKeyPath_count(self):
        text = "x.setValue(\n    make(1),\n    forKey: \"a\"\n)\nlet y = x.value(forKeyPath: \"a.b\")\n"
        self.assertEqual(len(self.check({"Sources/M/B.swift": text})), 2)

    def test_checked_kvc_comments_and_strings_pass(self):
        text = (
            "webView.setCheckedValue(false, forKey: \"drawsBackground\")\n"
            "let pid = webView.checkedValue(forKey: \"_webProcessIdentifier\")\n"
            "// webView.setValue(false, forKey: \"drawsBackground\")\n"
            "let js = \"el.value(forKey: x)\"\n"
            "dict.object(forKey: \"k\"); defaults.set(1, forKey: \"k\")\n"
        )
        self.assertEqual(self.check({"Sources/M/C.swift": text}), [])

    def test_the_helper_and_reviewed_allowlist_pass_but_an_extra_hit_does_not(self):
        helper = "object.setValue(value, forKey: key)\nreturn object.value(forKey: key)\n"
        self.assertEqual(self.check({raw_kvc.HELPER: helper}), [])
        rel = "Sources/CmuxNextDesign/BackdropTextureRenderer.swift"
        count = raw_kvc.ALLOWED[rel][0]
        self.assertEqual(self.check({rel: "f.setValue(i, forKey: kCIInputImageKey)\n" * count}), [])
        self.assertEqual(len(self.check({rel: "f.setValue(i, forKey: kCIInputImageKey)\n" * (count + 1)})), count + 1)


if __name__ == "__main__":
    unittest.main()
