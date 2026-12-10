#!/usr/bin/env python3
"""Regression tests for the agent brand checks in scripts/agent-icons/generate.py.

Each case is a bug the checks exist to stop: an agent drawing another product's mark with no
reason (Antigravity drew the Gemini spark, cmux#57130), a mark cropped loose so it draws smaller
than the others (oh-my-pi at 83% of its view box), a harness profile whose `icon` names no mark
(OpenClaw's `icon = "openclaw"` before its mark existed) or that the catalog does not list.
Run: python3 tests/test_agent_icons_generate.py
"""
import copy
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GENERATE = ROOT / "scripts/agent-icons/generate.py"
spec = importlib.util.spec_from_file_location("agent_icons_generate", GENERATE)
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)


class AgentMarkChecks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.brands, cls.agents, cls.lookup, _, _ = gen.load()
        cls.by_id = {b["id"]: b for b in cls.brands}

    def test_the_repository_passes(self):
        self.assertIn("antigravity", self.by_id)
        self.assertEqual(self.lookup["agy"], "antigravity")
        self.assertEqual(self.lookup["openclaw"], "openclaw")

    def test_an_agent_drawing_another_products_mark_needs_a_reason(self):
        agent = {"id": "antigravity", "name": "Antigravity", "brand": "gemini", "aliases": ["agy"]}
        with self.assertRaisesRegex(gen.SourceError, "another product's"):
            gen.check_agent_mark(agent, self.by_id)
        gen.check_agent_mark({**agent, "sharedMark": "a stated reason"}, self.by_id)

    def test_an_agent_without_a_mark_says_why(self):
        with self.assertRaisesRegex(gen.SourceError, "has no mark"):
            gen.check_agent_mark({"id": "x", "name": "X", "brand": None, "aliases": []}, self.by_id)

    def test_every_mark_has_a_margin_and_one_optical_size(self):
        # Lawrence 2026-12-05: "problem for a lot of them is not enough padding". The view box a surface draws is the
        # mark's slot, padded by the manifest's `optics` rule: the edge-to-edge source crop fails.
        for bid in ("omp", "aider", "browser-use", "claude", "antigravity"):
            gen.check_fit(self.by_id[bid], f"agent {bid}")
            tight = copy.deepcopy(self.by_id[bid])
            tight["viewBox"] = tight["sourceViewBox"]
            with self.assertRaisesRegex(gen.SourceError, "live area|of its slot"):
                gen.check_fit(tight, f"agent {bid}")

    def test_a_tile_is_padded_like_a_solid_mark(self):
        # The child gallery (2026-12-06): Kiro, Rovo Dev and Groq filled the slot edge to edge in the brand style,
        # because the brand style draws the tile's own box. The tile is the mark's ink there, so it is padded too.
        tiled = [b for b in self.brands if b.get("tile")]
        self.assertGreaterEqual(len(tiled), 3)
        cap = gen.OPTICS["cap"]
        for b in tiled:
            x, y, w, h = b["tile"]["rect"]
            vx, vy, side, _ = b["tile"]["viewBox"]
            self.assertLessEqual(max(w, h), side * cap + 1e-6, b["id"])
            self.assertGreaterEqual(x, vx, b["id"])
            self.assertLessEqual(x + w, vx + side, b["id"])
            self.assertGreaterEqual(y, vy, b["id"])
            self.assertLessEqual(y + h, vy + side, b["id"])

    def test_art_past_the_owners_crop_is_clipped(self):
        # Hermes Agent's portrait runs past its owner's frame; the padded slot would show it, so it carries a crop.
        self.assertEqual(self.by_id["hermes"]["crop"], self.by_id["hermes"]["sourceViewBox"])
        self.assertNotIn("crop", self.by_id["claude"])

    def test_small_art_switches_at_the_same_ink_size(self):
        # Review on #75311: padding shrank the ink inside the slot, so a slot threshold of 16 drew Hermes Agent's
        # traced portrait at 11 pt of ink. The threshold is a slot size now, set so the ink is 16 pt at the switch.
        slot = gen.small_slot(self.brands)
        hermes = self.by_id["hermes"]
        x0, y0, x1, y1 = gen.optics.measure(hermes["paths"], hermes["crop"], gen.parse_path, n=gen.OPTICS_GRID)["bbox"]
        ink = slot * max(x1 - x0, y1 - y0) / hermes["viewBox"][2]
        self.assertGreaterEqual(ink, gen.SMALL_POINT_SIZE)
        self.assertLess(ink, gen.SMALL_POINT_SIZE + 0.2)
        # The iPhone's 32 pt avatar (mark share 0.5, divided by opticalFill) draws the wing.
        self.assertLessEqual(32 * 0.5 / gen.optical_fill(self.brands), slot)

    def test_renderers_refuse_combinations_they_draw_apart(self):
        # Review on #75311: the web clips only the paths to a crop and the small-art surfaces skip it; small art has
        # no tile frame. The generator refuses those combinations instead of drawing them apart.
        import json, shutil
        cases = (
            ("hermes", lambda b: b["color"].__setitem__("tile", {"viewBox": "0 0 10 10", "radius": 1, "tone": "#000000"}),
             "past the owner's crop"),
            ("hermes", lambda b: b.pop("small"), "past the owner's crop|traced picture"),
            ("kiro", lambda b: b.__setitem__("small", {"source": {"url": "u", "file": "f", "license": "l"}}),
             "tiled mark cannot have `small` art"),
        )
        for bid, change, message in cases:
            with self.subTest(bid=bid, message=message), tempfile.TemporaryDirectory() as tmp:
                source = Path(tmp) / "agent-icons"
                shutil.copytree(gen.SOURCE, source)
                manifest = json.loads((source / "manifest.json").read_text())
                change(next(b for b in manifest["brands"] if b["id"] == bid))
                (source / "manifest.json").write_text(json.dumps(manifest))
                if bid == "kiro":
                    shutil.copy(source / "svg/kiro.svg", source / "svg/kiro.small.svg")
                saved = gen.SOURCE, gen.REPO
                gen.SOURCE, gen.REPO = source, Path(tmp)
                try:
                    with self.assertRaisesRegex(gen.SourceError, message):
                        gen.load()
                finally:
                    gen.SOURCE, gen.REPO = saved

    def test_dense_and_thin_marks_weigh_the_same(self):
        # A dense square (Aider) is drawn smaller than a thin ring (Browser Use) until they weigh the same.
        def span(bid):
            b = self.by_id[bid]
            x0, y0, x1, y1 = gen.optics.measure(b["paths"], b["viewBox"], gen.parse_path)["bbox"]
            return max(x1 - x0, y1 - y0) / b["viewBox"][2]
        self.assertLess(span("aider"), span("browser-use"))
        self.assertLessEqual(max(span(b["id"]) for b in self.brands if b["kind"] != "wordmark"), gen.OPTICS["cap"] + 0.02)

    def harness(self, body):
        directory = Path(tempfile.mkdtemp())
        (directory / "h.toml").write_text(body)
        return directory

    def test_a_harness_icon_must_be_its_agents_mark(self):
        agents = [{"id": "openclaw", "name": "OpenClaw", "brand": "openclaw", "aliases": []},
                  {"id": "antigravity", "name": "Antigravity", "brand": "antigravity", "aliases": ["agy"]}]
        gen.check_harness_profiles(agents, self.lookup, self.harness('id = "openclaw"\nicon = "openclaw"\n'))
        with self.assertRaisesRegex(gen.SourceError, "is not agent antigravity's mark"):
            gen.check_harness_profiles(agents, self.lookup, self.harness('id = "antigravity"\nicon = "gemini"\n'))
        with self.assertRaisesRegex(gen.SourceError, "is not a manifest agent"):
            gen.check_harness_profiles(agents, self.lookup, self.harness('id = "brand-new"\nicon = "claude"\n'))
        # Keys of a later table are not the harness's own.
        gen.check_harness_profiles(agents, self.lookup, self.harness('id = "openclaw"\n[sessions]\nid = "zzz"\n'))

    def test_a_harness_without_a_mark_uses_a_glyph(self):
        agents = [{"id": "unii", "name": "UniiChat", "brand": None, "aliases": [], "note": "none"}]
        gen.check_harness_profiles(agents, self.lookup, self.harness('id = "unii"\nicon = "generic"\n'))
        with self.assertRaisesRegex(gen.SourceError, "has no mark"):
            gen.check_harness_profiles(agents, self.lookup, self.harness('id = "unii"\nicon = "unii.sparkle"\n'))

    def test_glows_are_the_owners_full_color_shapes(self):
        glows = self.by_id["antigravity"]["glows"]
        self.assertEqual(len(glows), 11)  # filter0 to filter10 of the full-color file
        self.assertEqual({g["color"] for g in glows}, {"#FFE432", "#FC413D", "#00B95C", "#3186FF", "#FBBC04", "#749BFF", "#FFEE48"})

    def test_cmux_tools_draw_their_own_vector_marks(self):
        # Computer Use and Browser Use drew 192 px raster tiles in the agent menu (Lawrence 2026-12-05: "come up
        # with better icons for these"); they draw cmux's own marks from this catalog now.
        for bid in ("computer-use", "browser-use"):
            self.assertIn(bid, self.by_id)
            self.assertTrue(self.by_id[bid]["overlays"])
            # No agent resolves to a tool mark: the Browser Use CLI is another product.
            self.assertNotIn(bid, self.lookup)
        self.assertEqual(gen.swift_member("computer-use"), "computerUse")
        self.assertEqual(gen.swift_member("claude"), "claude")

    def test_only_cmux_art_skips_the_owner_import(self):
        import json, shutil
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "agent-icons"
            shutil.copytree(gen.SOURCE, source)
            manifest = json.loads((source / "manifest.json").read_text())
            next(b for b in manifest["brands"] if b["id"] == "computer-use")["owner"] = "Someone Else"
            (source / "manifest.json").write_text(json.dumps(manifest))
            saved = gen.SOURCE, gen.REPO
            gen.SOURCE, gen.REPO = source, Path(tmp)
            try:
                with self.assertRaisesRegex(gen.SourceError, "import.fetch is required"):
                    gen.load()
            finally:
                gen.SOURCE, gen.REPO = saved


if __name__ == "__main__":
    unittest.main()
