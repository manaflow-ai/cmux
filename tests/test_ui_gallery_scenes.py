#!/usr/bin/env python3
"""scripts/cmux-next/check-ui-shell-scenes.py holds the UI gallery to every host's scenes.

The gallery (cmux-ui-gallery in Prototypes/UiLayerHost/Package.swift) is no host of its own and links every host's
scene module; a gallery missing one host's scenes fails. Kept apart from tests/test_check_ui_shell_scenes.py, a byte
copy of manaflow-ai/cmux-infra's cmux/tests (ci-copy-of-cmux-infra), so this test lands with the checker it reads.
"""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "check-ui-shell-scenes.py"


def load():
    spec = importlib.util.spec_from_file_location("check_ui_shell_scenes_gallery", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


check = load()


class UiGalleryScenesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.found = check.hosts()
        cls.worker = check.load_worker()

    def test_gallery_links_every_host_scene(self):
        gallery = check.gallery()
        self.assertIsNotNone(gallery, "cmux-ui-gallery is not in Prototypes/UiLayerHost/Package.swift")
        self.assertNotIn(check.GALLERY_PRODUCT, self.found, "the gallery is not a host of its own")
        self.assertEqual(check.problems(self.found, self.worker, check.ci_products(), gallery), [])
        short = dict(gallery, scenes=[s for s in gallery["scenes"] if s != "menu-bar"])
        bad = check.problems(self.found, self.worker, check.ci_products(), short)
        self.assertTrue(any("does not link cmux-ui-actions's scenes ['menu-bar']" in line for line in bad), bad)


if __name__ == "__main__":
    unittest.main()
