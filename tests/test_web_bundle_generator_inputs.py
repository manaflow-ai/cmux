#!/usr/bin/env python3
"""The web bundle build's generators declare what they read outside webviews/, and those paths are source key inputs.

cmux#79065's webviews/scripts/gen-github-refs-wasm.mjs (run by webviews' postinstall and build-web-bundles.sh) built
cmux-tui crate cmux-github-refs, which web-bundle-key.py did not list: the publish job's sparse checkout (every
`--inputs` path) left the crate out, postinstall died on ENOENT, and every cmux-next-web-bundle-publish.yml run from
2026-12-10 06:47Z failed. A generator that climbs out of webviews/ now carries a `// web-bundle-inputs:` line, and
the key, the sparse checkout and the routing (tests/test_web_bundle_key_inputs.sh) read it.

    python3 tests/test_web_bundle_generator_inputs.py
"""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("web_bundle_key_gen", ROOT / "scripts/cmux-next/web-bundle-key.py")
key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key)


class GeneratorInputsTest(unittest.TestCase):
    def test_every_generator_that_reads_outside_webviews_declares_it(self) -> None:
        self.assertEqual(key.undeclared_generators(str(ROOT)), [],
                         "add a `// web-bundle-inputs: PATHSPEC ...` line (`none` for none) to each")

    def test_the_build_runs_the_generators_package_json_and_the_build_script_name(self) -> None:
        found = key.build_generators(str(ROOT))
        for rel in ("webviews/scripts/gen-github-refs-wasm.mjs", "webviews/scripts/pages/gen-strings.mjs",
                    "webviews/scripts/pages/gen-design-scale.mjs", "webviews/scripts/acpmux-protocol-codegen.ts"):
            self.assertIn(rel, found)

    def test_declared_paths_are_key_inputs_and_exist(self) -> None:
        inputs = key.source_inputs(str(ROOT))
        for p in key.generator_inputs(str(ROOT)):
            self.assertIn(p, inputs)
            self.assertTrue(key.git_files(str(ROOT), [p]), f"{p} matches no file")
        self.assertIn("cmux-tui/crates/cmux-github-refs", inputs)

    def test_a_climbing_generator_without_a_line_is_found(self) -> None:
        self.assertTrue(key.climbs_out("webviews/scripts/x.mjs", 'join(here, ".."); join(w, "..", "cmux-tui")'))
        self.assertFalse(key.climbs_out("webviews/scripts/x.mjs", 'join(here, "..")'))
        self.assertTrue(key.climbs_out("webviews/scripts/pages/x.mjs", 'resolve(here, "../../..")'))
        self.assertEqual(key.declared_inputs("// web-bundle-inputs: none\n"), [])
        self.assertEqual(key.declared_inputs("// web-bundle-inputs: a b\n"), ["a", "b"])
        self.assertIsNone(key.declared_inputs("// nothing\n"))


if __name__ == "__main__":
    unittest.main()
