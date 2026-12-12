"""scripts/ci/release_product_manifest.py and the golden shadow wiring (measurement only)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "scripts/ci/release_product_manifest.py"
SHADOW = ROOT / "scripts/ci/nightly-steps/shadow-compare-golden.sh"
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
GOLDEN = ROOT / ".github/workflows/nightly-golden-compile.yml"
MACHO = b"\xcf\xfa\xed\xfe" + b"\0" * 60


def make_app(root: Path, binary: bytes = MACHO + b"a", extra: dict | None = None) -> Path:
    app = root / "cmux.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/Resources").mkdir(parents=True)
    (app / "Contents/MacOS/cmux").write_bytes(binary)
    (app / "Contents/Info.plist").write_text("<plist/>")
    (app / "Contents/Resources/a.txt").write_text("a")
    os.symlink("Contents/Resources", app / "Res")
    for rel, data in (extra or {}).items():
        (app / rel).parent.mkdir(parents=True, exist_ok=True)
        (app / rel).write_bytes(data)
    return app


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(TOOL), *args], capture_output=True, text=True, check=True)


class ManifestTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())

    def manifest(self, name: str, **kw) -> Path:
        d = self.tmp / name
        d.mkdir()
        app = make_app(d, **kw)
        out = d / "m.json"
        run("write", str(app), str(out), "--sha", "abc", "--recipe", name)
        return out

    def test_write_records_every_file_link_and_macho(self) -> None:
        doc = json.loads(self.manifest("g").read_text())
        files = doc["files"]
        self.assertEqual(doc["sha"], "abc")
        self.assertEqual(files["Res"], {"link": "Contents/Resources"})
        self.assertTrue(files["Contents/MacOS/cmux"]["macho"])
        self.assertNotIn("macho", files["Contents/Info.plist"])
        self.assertIn("Contents/Resources/a.txt", files)

    def test_identical_products_compare_identical(self) -> None:
        g, f = self.manifest("g"), self.manifest("f")
        out = self.tmp / "r.json"
        summary = self.tmp / "summary.md"
        run("compare", str(g), str(f), "--json", str(out), "--summary", str(summary))
        r = json.loads(out.read_text())
        self.assertTrue(r["identical"])
        self.assertEqual(r["macho_same"], 1)
        self.assertEqual(r["same_byte_fraction"], 1.0)
        self.assertIn("identical: True", summary.read_text())

    def test_differences_are_named(self) -> None:
        g = self.manifest("g")
        f = self.manifest("f", binary=MACHO + b"b", extra={"Contents/Resources/bin/helper": b"h"})
        out = self.tmp / "r.json"
        run("compare", str(g), str(f), "--json", str(out))
        r = json.loads(out.read_text())
        self.assertFalse(r["identical"])
        self.assertEqual(r["differ"], ["Contents/MacOS/cmux"])
        self.assertEqual(r["only_fresh"], ["Contents/Resources/bin/helper"])
        self.assertEqual(r["macho_same"], 0)


class ShadowStepTest(unittest.TestCase):
    def test_missing_app_is_unknown_and_exits_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            env = dict(os.environ, BUILD_SHA="abc", SHADOW_APP=str(Path(tmp) / "none.app"),
                       RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(Path(tmp) / "s"))
            p = subprocess.run(["bash", str(SHADOW)], cwd=ROOT, env=env, capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("golden_match=unknown", out.read_text())

    def test_captured_app_is_compared_after_mutation_against_the_exact_commit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = make_app(root)
            golden = root / "golden.json"
            run("write", str(app), str(golden), "--sha", "abc", "--recipe", "golden")
            gh = root / "gh"
            gh.write_text(
                '#!/usr/bin/env bash\n'
                'printf \'%s\\n\' "$*" >>"$GH_CALLS"\n'
                'if [[ "$1" == api ]]; then printf \'42\\n\'; exit; fi\n'
                'destination="${@: -1}"\n'
                'mkdir -p "$destination"\n'
                'cp "$GOLDEN_FIXTURE" "$destination/golden-release-manifest.json"\n'
            )
            gh.chmod(0o755)
            calls = root / "gh-calls"
            out = root / "out"
            env = dict(os.environ, BUILD_SHA="abc", SHADOW_APP=str(app), RUNNER_TEMP=tmp,
                       GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(root / "summary"),
                       GOLDEN_FIXTURE=str(golden), GH_CALLS=str(calls), PATH=f"{tmp}:{os.environ['PATH']}")
            subprocess.run(["bash", str(SHADOW), "capture"], cwd=ROOT, env=env, check=True)
            self.assertFalse(calls.exists())
            key, fresh = out.read_text().strip().split("=", 1)
            self.assertEqual(key, "manifest")

            (app / "Contents/MacOS/cmux").write_bytes(MACHO + b"signed")
            env["SHADOW_FRESH_MANIFEST"] = fresh
            subprocess.run(["bash", str(SHADOW)], cwd=ROOT, env=env, check=True)
            self.assertIn("golden_match=true", out.read_text())
            self.assertIn("head_sha=abc", calls.read_text())

            run("write", str(app), str(golden), "--sha", "other", "--recipe", "golden")
            out.write_text("")
            subprocess.run(["bash", str(SHADOW)], cwd=ROOT, env=env, check=True, capture_output=True)
            self.assertEqual(out.read_text(), "golden_match=unknown\n")

    def test_nightly_runs_the_shadow_after_the_build_and_before_bundling(self) -> None:
        text = NIGHTLY.read_text()
        build = text.index("      - name: Build nightly app (Release)\n")
        shadow = text.index("name: \"Shadow: compare with the golden Release compile\"", build)
        bundle = text.index("name: Bundle the OptChat Chief and the iPhone host", build)
        self.assertLess(shadow, bundle)
        step = text[shadow:bundle]
        self.assertIn("continue-on-error: true", step)
        self.assertIn("shadow-compare-golden.sh", step)

    def test_live_nightly_captures_before_bundling_and_compares_after_feed(self) -> None:
        text = NIGHTLY.read_text().split("\n  nightly-next-one:\n", 1)[1].split("\n  shadow-release-publisher:\n", 1)[0]
        build = text.index("id: app-release-build")
        capture = text.index("id: golden-shadow-capture", build)
        bundle = text.index("      - *x34", capture)
        feed = text.index("name: Hand the Mac to a newer nightly-next push after the feed", bundle)
        compare = text.index("SHADOW_FRESH_MANIFEST:", feed)
        self.assertIn("steps.app-release-build.outcome == 'success'", text[capture:bundle])
        self.assertIn('shadow-compare-golden.sh" capture', text[capture:bundle])
        self.assertIn("steps.upload_next_appcasts.outputs.feed_written == 'true'", text[feed:compare])
        self.assertIn("steps.golden-shadow-capture.outputs.manifest", text[feed:compare])

    def test_golden_uploads_its_manifest(self) -> None:
        text = GOLDEN.read_text()
        self.assertIn("release_product_manifest.py write", text)
        self.assertIn("name: golden-release-manifest", text)


if __name__ == "__main__":
    unittest.main()
