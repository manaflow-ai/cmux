#!/usr/bin/env python3
"""The route pins a cmux tree carries (webviews/route-pins.json): loader-signature pins that an edit outside a pinned
file's loader lines keeps, and the PR-time check (`webviews_affected.py --pins check`) that refuses a stale one, so
feat-cmux-next never holds a stale pin and the route edges never go off there."""
from __future__ import annotations

import io
import json
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402

FRAME = "webviews/test/support/galleryFrame.ts"
STAGE = "webviews/test/card-stage.test.ts"
FILES = {
    "webviews/vite.config.gallery-dev.ts": 'export default { root: "src/gallery" };\n',
    "webviews/src/gallery/frame/main.ts": 'import { render } from "../registry";\nrender();\n',
    "webviews/src/gallery/registry.ts": "export function render(): void {}\n",
    "webviews/src/cards/card.tsx": "export const Card = () => null;\n",
    "webviews/src/cards/card.gallery.tsx": 'import { Card } from "./card";\nexport default [{\n  id: "card-basic",\n  render: Card,\n}];\n',
    FRAME: 'export function galleryFrame(id: string): string {\n  return "/frame?entry=" + id;\n}\n',
    STAGE: ('import { chromium } from "playwright";\nimport { galleryFrame } from "./support/galleryFrame";\n'
            'const browser = await chromium.launch();\nconst page = await browser.newPage();\n'
            'await page.goto(galleryFrame("card-basic"));\n'),
}


class PinsTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for rel, text in FILES.items():
            self.write(rel, text)
        # No built-in pins: only the tree's file can map the stage test.
        for name in ("GALLERY_HARNESS", "SWEEP_HELPERS", "RUNTIME_LOADS"):
            patch = mock.patch.object(wa, name, {})
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(wa, "GALLERY_EDGES", True)
        patch.start()
        self.addCleanup(patch.stop)

    def write(self, rel: str, text: str) -> None:
        (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.root / rel).write_text(text)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        subprocess.run(["git", "-C", str(self.root), "add", "-A"], check=True)

    def pins(self, mode: str) -> tuple[int, str]:
        err = io.StringIO()
        with redirect_stderr(err):
            code = wa.main(["--repo", str(self.root), "--pins", mode])
        return code, err.getvalue()

    def renew(self) -> dict:
        if not (self.root / wa.PINS_FILE).exists():  # the first review: the harness file is named by hand
            self.write(wa.PINS_FILE, json.dumps({"harness": {FRAME: ""}, "sweep": {}, "runtime": {}}))
        code, _ = self.pins("renew")
        self.assertEqual(code, 0)
        self.write(wa.PINS_FILE, (self.root / wa.PINS_FILE).read_text())
        return json.loads((self.root / wa.PINS_FILE).read_text())

    def test_a_missing_pins_file_is_refused_and_renew_writes_one(self) -> None:
        code, err = self.pins("check")
        self.assertEqual(code, 1)
        self.assertIn("missing or unreadable", err)
        doc = self.renew()
        self.assertTrue(doc["harness"][FRAME].startswith("sig:"))
        self.assertEqual(self.pins("check")[0], 0)
        sel = wa.Selector(self.root)
        self.assertEqual(sel.pins_from, wa.PINS_FILE)
        self.assertEqual(set(sel.gallery), {STAGE})

    def test_an_edit_outside_the_loader_lines_keeps_the_pin(self) -> None:
        self.renew()
        self.write(FRAME, FILES[FRAME] + "// a note\nexport const retries = 3;\n")
        self.assertEqual(self.pins("check")[0], 0)
        self.assertEqual(set(wa.Selector(self.root).gallery), {STAGE})

    def test_a_loader_line_edit_is_refused_until_renewed(self) -> None:
        self.renew()
        self.write(FRAME, FILES[FRAME].replace('"/frame?entry="', '"/frame2?entry="'))
        code, err = self.pins("check")
        self.assertEqual(code, 1)
        self.assertIn(f"stale pin (harness): {FRAME}", err)
        self.assertIn("::error title=webviews route pins::", err)
        self.assertEqual(wa.Selector(self.root).gallery, {})
        code, err = self.pins("renew")
        self.assertIn(f"--- {FRAME}: its loader lines", err)
        self.assertIn('return "/frame2?entry=" + id;', err)
        self.write(wa.PINS_FILE, (self.root / wa.PINS_FILE).read_text())
        self.assertEqual(self.pins("check")[0], 0)

    def test_a_new_unfollowed_module_in_the_roots_is_refused(self) -> None:
        self.renew()
        self.write("webviews/src/gallery/loader.ts", 'export const load = (p: string) => import(p);\n')
        self.write("webviews/src/gallery/registry.ts", 'import { load } from "./loader";\n' + FILES[
            "webviews/src/gallery/registry.ts"])
        code, err = self.pins("check")
        self.assertEqual(code, 1)
        self.assertIn("unpinned module the graph cannot follow in the gallery roots' imports: "
                      "webviews/src/gallery/loader.ts", err)
        self.assertIn("webviews/src/gallery/loader.ts", self.renew()["harness"])
        self.assertEqual(self.pins("check")[0], 0)

    def test_a_content_pin_still_reads(self) -> None:
        import hashlib
        doc = {"harness": {FRAME: hashlib.sha256(FILES[FRAME].encode()).hexdigest()}, "sweep": {}, "runtime": {}}
        self.write(wa.PINS_FILE, json.dumps(doc))
        self.assertEqual(set(wa.Selector(self.root).gallery), {STAGE})
        self.write(FRAME, FILES[FRAME] + "\n")
        self.assertEqual(self.pins("check")[0], 1)


if __name__ == "__main__":
    unittest.main()
