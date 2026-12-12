#!/usr/bin/env python3
"""scripts/cmux-next/check-ui-shell-scenes.py holds the UI shell's scene tables to its hosts.

The real repo passes; a table naming a scene no host draws, a host scene in no table, and a host product left out of
scripts/ci/ui-shell-shoot.sh's HOST_PRODUCTS each fail; `--product-for` names the host that draws a scene.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import sys
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "check-ui-shell-scenes.py"


def load():
    spec = importlib.util.spec_from_file_location("check_ui_shell_scenes", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


check = load()


def fake_worker(real, **changes):
    worker = types.SimpleNamespace(
        SHELL_PRODUCT=real.SHELL_PRODUCT,
        SHELL_SCENES=tuple(real.SHELL_SCENES),
        HEAVY_SCENES=dict(real.HEAVY_SCENES),
        HEAVY_HOST_SOURCES={k: tuple(v) for k, v in real.HEAVY_HOST_SOURCES.items()},
        SWIFT_SCENES={k: tuple(v) for k, v in real.SWIFT_SCENES.items()},
    )
    for key, value in changes.items():
        setattr(worker, key, value)
    return worker


class CheckUiShellScenesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.found = check.hosts()
        cls.worker = check.load_worker()
        cls.products = check.ci_products()

    def test_the_repo_matches(self):
        self.assertEqual(check.problems(self.found, self.worker, self.products), [])
        shell = self.found["cmux-ui-layer"]["scenes"]
        for scene in ("tabs", "sidebar", "updated-card", "toasts"):
            self.assertIn(scene, shell)

    def test_a_table_scene_no_host_draws_fails(self):
        worker = fake_worker(self.worker, SHELL_SCENES=tuple(self.worker.SHELL_SCENES) + ("ghost",))
        bad = check.problems(self.found, worker, self.products)
        self.assertTrue(any("'ghost'" in line and "no host" in line for line in bad), bad)

    def test_a_host_scene_in_no_table_fails(self):
        worker = fake_worker(self.worker, SHELL_SCENES=tuple(s for s in self.worker.SHELL_SCENES if s != "toasts"))
        bad = check.problems(self.found, worker, self.products)
        self.assertTrue(any("'toasts'" in line and "neither" in line for line in bad), bad)

    def test_a_host_left_out_of_the_ci_job_fails(self):
        products = [p for p in self.products if p != "cmux-ui-home"]
        bad = check.problems(self.found, self.worker, products)
        self.assertTrue(any("cmux-ui-home" in line and "HOST_PRODUCTS" in line for line in bad), bad)
        bad = check.problems(self.found, self.worker, self.products + ["cmux-ui-nope"])
        self.assertTrue(any("cmux-ui-nope" in line for line in bad), bad)

    def test_gallery_links_every_host_scene(self):
        gallery = check.gallery()
        self.assertIsNotNone(gallery, "cmux-ui-gallery is not in Prototypes/UiLayerHost/Package.swift")
        self.assertNotIn(check.GALLERY_PRODUCT, self.found, "the gallery is not a host of its own")
        self.assertEqual(check.problems(self.found, self.worker, check.ci_products(), gallery), [])
        short = dict(gallery, scenes=[s for s in gallery["scenes"] if s != "menu-bar"])
        bad = check.problems(self.found, self.worker, check.ci_products(), short)
        self.assertTrue(any("does not link cmux-ui-actions's scenes ['menu-bar']" in line for line in bad), bad)

    def test_product_for_names_the_host(self):
        for scene, product in (("tabs", "cmux-ui-layer"), ("palette-commands", "cmux-ui-palette")):
            with self.subTest(scene=scene):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.assertEqual(check.main(["--product-for", scene]), 0)
                self.assertEqual(out.getvalue().strip(), product)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(check.main(["--product-for", "no-such-scene"]), 2)
        self.assertIn("no host draws", err.getvalue())


if __name__ == "__main__":
    unittest.main()
