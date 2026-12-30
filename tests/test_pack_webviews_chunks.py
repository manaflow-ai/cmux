#!/usr/bin/env python3
"""scripts/cmux-next/pack-webviews-chunks.py stores the viewers' assets as raw DEFLATE the page
handlers inflate (CEFShim cmux_page_packed.h, CmuxNextPages PagePackedFile.swift), only when that
saves disk blocks, and an incremental build's second run packs the fresh raw copies again."""

from __future__ import annotations

import importlib.util
import lzma
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "pack-webviews-chunks.py"


def load():
    spec = importlib.util.spec_from_file_location("pack_webviews_chunks", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class PackWebviewsChunksTests(unittest.TestCase):
    def setUp(self) -> None:
        self.pack = load()
        self.tmp = tempfile.TemporaryDirectory()
        self.app = Path(self.tmp.name) / "webviews-app"
        self.chunks = self.app / "chunks"
        (self.chunks / "nested").mkdir(parents=True)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_packs_big_chunks_and_keeps_small_and_other_files_raw(self) -> None:
        big = b"".join(b"export const row%d = { id: %d };\n" % (i, i) for i in range(4000))
        (self.chunks / "view.mjs").write_bytes(big)
        (self.chunks / "nested" / "style.css").write_bytes(b".a{color:red}\n" * 2000)
        (self.chunks / "tiny.mjs").write_bytes(b"export const a = 1;\n")
        (self.chunks / "notes.txt").write_bytes(b"x" * 100_000)
        (self.app / "markdown-page.html").write_bytes(b"<html>" + b" " * 100_000)

        done = self.pack.pack_folder(self.app)

        self.assertEqual(sorted(item[0] for item in done), ["chunks/nested/style.css", "chunks/view.mjs"])
        self.assertFalse((self.chunks / "view.mjs").exists())
        self.assertEqual(zlib.decompress((self.chunks / "view.mjs.deflate").read_bytes(), -15), big)
        self.assertTrue((self.chunks / "nested" / "style.css.deflate").exists())
        # One block either way: kept raw. Not a served type, or outside chunks/: untouched.
        self.assertTrue((self.chunks / "tiny.mjs").exists())
        self.assertFalse((self.chunks / "tiny.mjs.deflate").exists())
        self.assertTrue((self.chunks / "notes.txt").exists())
        self.assertTrue((self.app / "markdown-page.html").exists())

    def test_packs_root_pane_assets_and_keeps_other_root_files_raw(self) -> None:
        pane_js = b"export const row = { id: 1 };\n" * 4000
        pane_css = b".pane{color:red}\n" * 4000
        pane_copy_css = b".copy{color:blue}\n" * 4000
        worker_js = b"self.onmessage = () => {};\n" * 4000
        main_mjs = b"export const boot = 1;\n" * 4000
        (self.app / "pane.js").write_bytes(pane_js)
        (self.app / "pane.css").write_bytes(pane_css)
        (self.app / "pane-copy.css").write_bytes(pane_copy_css)
        (self.app / "highlight-worker.js").write_bytes(worker_js)
        (self.app / "main.mjs").write_bytes(main_mjs)
        (self.app / "index.html").write_bytes(b"<html>" + b" " * 100_000)
        (self.app / "chat-snapshot.js").write_bytes(b"window.snap=1;\n" * 2000)

        done = self.pack.pack_folder(self.app)

        self.assertEqual(
            sorted(item[0] for item in done),
            ["highlight-worker.js", "main.mjs", "pane-copy.css", "pane.css", "pane.js"],
        )
        self.assertEqual(zlib.decompress((self.app / "pane.js.deflate").read_bytes(), -15), pane_js)
        self.assertEqual(zlib.decompress((self.app / "pane.css.deflate").read_bytes(), -15), pane_css)
        self.assertEqual(zlib.decompress((self.app / "pane-copy.css.deflate").read_bytes(), -15), pane_copy_css)
        self.assertEqual(zlib.decompress((self.app / "highlight-worker.js.deflate").read_bytes(), -15), worker_js)
        self.assertEqual(zlib.decompress((self.app / "main.mjs.deflate").read_bytes(), -15), main_mjs)
        for packed_name in ("pane.js", "pane.css", "pane-copy.css", "highlight-worker.js", "main.mjs"):
            self.assertFalse((self.app / packed_name).exists())
        self.assertTrue((self.app / "index.html").exists())
        self.assertTrue((self.app / "chat-snapshot.js").exists())

    def test_packs_assets_ttf_and_locale_dirs_while_leaving_woff2_and_page_docs_raw(self) -> None:
        (self.app / "assets").mkdir()
        (self.app / "locales").mkdir()
        (self.app / "settings" / "locales").mkdir(parents=True)
        (self.app / "home-channels" / "pane-locales").mkdir(parents=True)
        (self.app / "__shared").mkdir()

        view_css = b".view{display:grid}\n" * 4000
        en_js = b"window.__strings={a:1};\n" * 4000
        settings_en = b"window.__settings={a:1};\n" * 4000
        pane_en = b"window.__pane={a:1};\n" * 4000
        codicon_ttf = b"\x00" * 100_000
        agent_session_html = b"<!doctype html><script>" + b"marked();" * 4000 + b"</script>"
        (self.app / "assets" / "view.css").write_bytes(view_css)
        (self.app / "assets" / "codicon.ttf").write_bytes(codicon_ttf)
        (self.app / "assets" / "inter.woff2").write_bytes(b"wOF2" + b"\x00" * 100_000)
        (self.app / "agent-session.html").write_bytes(agent_session_html)
        (self.app / "locales" / "en.js").write_bytes(en_js)
        (self.app / "locales" / "loader.js").write_bytes(b"export {};\n")
        (self.app / "settings" / "locales" / "en.js").write_bytes(settings_en)
        (self.app / "settings" / "index.html").write_bytes(b"<html>" + b" " * 100_000)
        (self.app / "home-channels" / "pane-locales" / "en.js").write_bytes(pane_en)
        (self.app / "__shared" / "page-base.css").write_bytes(b".base{margin:0}\n" * 4000)

        done = self.pack.pack_folder(self.app)

        self.assertEqual(
            sorted(item[0] for item in done),
            [
                "agent-session.html",
                "assets/codicon.ttf",
                "assets/view.css",
                "home-channels/pane-locales/en.js",
                "locales/en.js",
                "settings/locales/en.js",
            ],
        )
        self.assertEqual(zlib.decompress((self.app / "assets" / "view.css.deflate").read_bytes(), -15), view_css)
        self.assertEqual(zlib.decompress((self.app / "assets" / "codicon.ttf.deflate").read_bytes(), -15), codicon_ttf)
        self.assertEqual(zlib.decompress((self.app / "agent-session.html.deflate").read_bytes(), -15), agent_session_html)
        self.assertEqual(zlib.decompress((self.app / "locales" / "en.js.deflate").read_bytes(), -15), en_js)
        self.assertEqual(
            zlib.decompress((self.app / "settings" / "locales" / "en.js.deflate").read_bytes(), -15),
            settings_en,
        )
        self.assertEqual(
            zlib.decompress((self.app / "home-channels" / "pane-locales" / "en.js.deflate").read_bytes(), -15),
            pane_en,
        )
        # Already-compressed woff2 fonts, tiny 1-block loaders, page HTML docs, and __shared/page-base.css stay raw.
        self.assertFalse((self.app / "assets" / "codicon.ttf").exists())
        self.assertFalse((self.app / "agent-session.html").exists())
        self.assertTrue((self.app / "assets" / "inter.woff2").exists())
        self.assertTrue((self.app / "locales" / "loader.js").exists())
        self.assertTrue((self.app / "settings" / "index.html").exists())
        self.assertTrue((self.app / "__shared" / "page-base.css").exists())

    def test_second_run_packs_a_fresh_raw_copy_and_drops_a_stale_one(self) -> None:
        first = b"export const v = 1;\n" * 2000
        (self.chunks / "view.mjs").write_bytes(first)
        self.pack.pack_folder(self.app)
        self.assertEqual(self.pack.pack_folder(self.app), [])

        # An incremental build copies the raw chunk again: it is the newer one and is packed again.
        second = b"export const v = 2;\n" * 2000
        (self.chunks / "view.mjs").write_bytes(second)
        self.pack.pack_folder(self.app)
        self.assertEqual(zlib.decompress((self.chunks / "view.mjs.deflate").read_bytes(), -15), second)
        self.assertFalse((self.chunks / "view.mjs").exists())

        # A chunk that no longer saves a block is kept raw, without its old packed copy.
        (self.chunks / "view.mjs").write_bytes(b"export const v = 3;\n")
        self.pack.pack_folder(self.app)
        self.assertTrue((self.chunks / "view.mjs").exists())
        self.assertFalse((self.chunks / "view.mjs.deflate").exists())

        pane = b"export const pane = 1;\n" * 2000
        (self.app / "pane.js").write_bytes(pane)
        self.pack.pack_folder(self.app)
        self.assertEqual(zlib.decompress((self.app / "pane.js.deflate").read_bytes(), -15), pane)
        self.assertFalse((self.app / "pane.js").exists())

        (self.app / "pane.js").write_bytes(b"export const pane = 2;\n")
        self.pack.pack_folder(self.app)
        self.assertTrue((self.app / "pane.js").exists())
        self.assertFalse((self.app / "pane.js.deflate").exists())

    def test_symlinks_and_a_missing_folder_are_left_alone(self) -> None:
        target = Path(self.tmp.name) / "outside.mjs"
        target.write_bytes(b"export const v = 1;\n" * 2000)
        (self.chunks / "link.mjs").symlink_to(target)
        self.assertEqual(self.pack.pack_folder(self.app), [])
        self.assertTrue(target.exists())
        self.assertEqual(self.pack.main([str(Path(self.tmp.name) / "missing")]), 0)



    def test_pack_app_resources_packs_swift_bundles_and_webviews_in_one_pass(self) -> None:
        res = Path(self.tmp.name) / "Resources"
        # Webviews folder + all 5 cold Swift resource bundles.
        web_chunk = res / "markdown-viewer/webviews-app/chunks/view.mjs"
        web_chunk.parent.mkdir(parents=True)
        web_bytes = b"export const x = 1;\n" * 1000
        web_chunk.write_bytes(web_bytes)

        icons = res / "CmuxNext_CmuxNextIcons.bundle/Contents/Resources"
        icons.mkdir(parents=True)
        icons_bytes = (b'{"id":"cmux","icons":{"a":"' + b"M0 0L1 1 " * 2000 + b'"}}\n')
        (icons / "cmux-icons.json").write_bytes(icons_bytes)
        (icons / "untouched.strings").write_bytes(b'"k" = "v";\n' * 1000)

        activity = res / "CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity"
        activity.mkdir(parents=True)
        activity_bytes = b"<!doctype html><html><body>" + b"<div>activity</div>" * 1000 + b"</body></html>"
        (activity / "index.html").write_bytes(activity_bytes)

        browser = res / "CmuxNext_CmuxNextBrowser.bundle/Contents/Resources"
        browser.mkdir(parents=True)
        design_bytes = b"globalThis.__cmuxDesignMode = {};\n" * 600
        psl_bytes = b"com\nco.uk\n" * 2000
        header_bytes = b"typedef int cmux_shim_t;\n" * 600
        tld_bytes = b"com\norg\nnet\n" * 800
        (browser / "BrowserDesignModeRuntime.js").write_bytes(design_bytes)
        (browser / "PublicSuffixList.dat").write_bytes(psl_bytes)
        (browser / "cmux_cef_shim.h").write_bytes(header_bytes)
        (browser / "TopLevelDomains.txt").write_bytes(tld_bytes)

        # Empty browser-sources.json (CMUX_NO_BROWSER_DATA_IMPORT) stays raw (1 block == 1 block).
        bimport = res / "CmuxNext_CmuxNextBrowserImport.bundle/Contents/Resources"
        bimport.mkdir(parents=True)
        empty_sources = b'{"schemaVersion":1,"engines":{},"browsers":[]}'
        (bimport / "browser-sources.json").write_bytes(empty_sources)

        server = res / "CmuxNext_CmuxNextServer.bundle/Contents/Resources"
        server.mkdir(parents=True)
        words_bytes = b"\n".join(f"word{i:04d}".encode() for i in range(2048)) + b"\n"
        (server / "pairing-words.txt").write_bytes(words_bytes)

        messages_lab = res / "CmuxMessagesLab_MessagesLabHome.bundle/Contents/Resources"
        messages_lab.mkdir(parents=True)
        springs_bytes = b'{"transcript.send":{"components":[' + b'{"duration":0.3,"bounce":0.1},' * 400 + b'{}]}}'
        (messages_lab / "springs.json").write_bytes(springs_bytes)

        updater = res / "CmuxNext_CmuxNextUpdater.bundle/Contents/Resources"
        updater.mkdir(parents=True)
        keys_bytes = b'{"keys":[' + b'{"id":"0123456789abcdef","ed25519":"AAAA"},' * 200 + b'{}]}'
        (updater / "web-update-keys.json").write_bytes(keys_bytes)

        question = res / "CmuxAgentQuestion_CmuxAgentQuestion.bundle/Contents/Resources/Fixtures"
        question.mkdir(parents=True)
        fixture_bytes = b'{"request":{"html":"' + b"<div>preview</div>" * 400 + b'"}}'
        (question / "pending-with-html-preview.request.json").write_bytes(fixture_bytes)

        cache = Path(self.tmp.name) / "cache"
        rc = self.pack.main(["--app-resources", str(res), "--cache", str(cache)])
        self.assertEqual(rc, 0)

        for rel, expected in [
            ("markdown-viewer/webviews-app/chunks/view.mjs", web_bytes),
            ("CmuxNext_CmuxNextIcons.bundle/Contents/Resources/cmux-icons.json", icons_bytes),
            ("CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity/index.html", activity_bytes),
            ("CmuxNext_CmuxNextBrowser.bundle/Contents/Resources/BrowserDesignModeRuntime.js", design_bytes),
            ("CmuxNext_CmuxNextBrowser.bundle/Contents/Resources/PublicSuffixList.dat", psl_bytes),
            ("CmuxNext_CmuxNextBrowser.bundle/Contents/Resources/cmux_cef_shim.h", header_bytes),
            ("CmuxNext_CmuxNextBrowser.bundle/Contents/Resources/TopLevelDomains.txt", tld_bytes),
            ("CmuxNext_CmuxNextServer.bundle/Contents/Resources/pairing-words.txt", words_bytes),
            ("CmuxMessagesLab_MessagesLabHome.bundle/Contents/Resources/springs.json", springs_bytes),
            ("CmuxNext_CmuxNextUpdater.bundle/Contents/Resources/web-update-keys.json", keys_bytes),
        ]:
            raw_path = res / rel
            packed_path = raw_path.with_name(raw_path.name + ".deflate")
            self.assertFalse(raw_path.exists(), f"{rel} should be replaced by .deflate")
            self.assertTrue(packed_path.exists(), f"{rel}.deflate missing")
            self.assertEqual(zlib.decompress(packed_path.read_bytes(), -15), expected)

        # AgentQuestion Fixtures are consolidated into Fixtures/chunks.pack.
        self.assertFalse((question / "pending-with-html-preview.request.json").exists())
        q_parsed = self.pack._parse_deflate_archive((question / self.pack.ARCHIVE_NAME).read_bytes())
        assert q_parsed is not None
        self.assertEqual(
            zlib.decompress(q_parsed[b"pending-with-html-preview.request.json"], -15),
            fixture_bytes,
        )

        # Non-allowlisted files and single-block files remain raw.
        self.assertTrue((icons / "untouched.strings").exists())
        self.assertTrue((bimport / "browser-sources.json").exists())
        self.assertFalse((bimport / "browser-sources.json.deflate").exists())

    def test_pack_files_rejects_symlinks_and_parent_escape(self) -> None:
        root = Path(self.tmp.name) / "bundle"
        root.mkdir()
        outside = Path(self.tmp.name) / "secret.json"
        outside.write_bytes(b"secret " * 3000)
        link = root / "link.json"
        link.symlink_to(outside)

        done = self.pack.pack_files(root, ["link.json", "../secret.json"])
        self.assertEqual(done, [])
        self.assertTrue(outside.exists())
        self.assertFalse((root / "link.json.deflate").exists())

    def test_pack_deflate_archive_consolidates_shared_chunks_and_is_idempotent(self) -> None:
        res = Path(self.tmp.name) / "app-resources-shared"
        shared = res / "CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/__shared"
        shared.mkdir(parents=True)

        # Raw first-window JS/CSS files fold into chunks.pack as raw-DEFLATE (never .xz),
        # even when >= 4 KiB, to eliminate APFS slack without adding XZ first-window latency.
        base_css = b".base{margin:0;padding:0}\n" * 400
        kept_js = b"export const kept = 1;\n"
        (shared / "page-base.css").write_bytes(base_css)
        (shared / "kept.js").write_bytes(kept_js)

        # 20 tiny .deflate files (20 * 4 KiB = 80 KiB on APFS -> 1 single 4 KiB block in chunks.pack).
        expected: dict[bytes, bytes] = {
            b"page-base.css": base_css,
            b"kept.js": kept_js,
        }
        for i in range(20):
            name = f"chunk-{i:04d}.js"
            raw = f"export const c{i} = {i};\n".encode()
            deflated = self.pack.deflate_raw(raw)
            (shared / f"{name}.deflate").write_bytes(deflated)
            expected[name.encode("utf-8")] = raw

        # Symlinked .deflate must be ignored.
        outside = Path(self.tmp.name) / "outside.js.deflate"
        outside.write_bytes(self.pack.deflate_raw(b"outside"))
        (shared / "escape.js.deflate").symlink_to(outside)

        rc = self.pack.main(["--app-resources", str(res), "--no-cache"])
        self.assertEqual(rc, 0)

        archive_path = shared / self.pack.ARCHIVE_NAME
        self.assertTrue(archive_path.is_file())
        self.assertFalse((shared / "page-base.css").exists())
        self.assertFalse((shared / "kept.js").exists())
        self.assertTrue((shared / "escape.js.deflate").is_symlink())
        for i in range(20):
            self.assertFalse((shared / f"chunk-{i:04d}.js.deflate").exists())

        parsed = self.pack._parse_deflate_archive(archive_path.read_bytes())
        self.assertIsNotNone(parsed)
        assert parsed is not None
        self.assertEqual(set(parsed.keys()), set(expected.keys()))
        for name_bytes, raw in expected.items():
            self.assertEqual(zlib.decompress(parsed[name_bytes], -15), raw)

        # Second run with no new .deflate files is a clean no-op (idempotent).
        first_blob = archive_path.read_bytes()
        self.assertIsNone(self.pack.pack_deflate_archive(shared))
        self.assertEqual(archive_path.read_bytes(), first_blob)

        # Incremental merge: new chunk arrives + an existing archived chunk becomes unpacked raw.
        new_raw = b"export const incremental = true;\n"
        (shared / "chunk-new.js.deflate").write_bytes(self.pack.deflate_raw(new_raw))
        (shared / "chunk-0000.js").write_bytes(b"export const unpacked = true;\n")
        merged = self.pack.pack_deflate_archive(shared)
        self.assertIsNotNone(merged)
        parsed2 = self.pack._parse_deflate_archive(archive_path.read_bytes())
        assert parsed2 is not None
        self.assertNotIn(b"chunk-0000.js", parsed2)
        self.assertEqual(zlib.decompress(parsed2[b"chunk-new.js"], -15), new_raw)
        self.assertFalse((shared / "chunk-new.js.deflate").exists())

        # Raw-only incremental update (no new .deflate files): prunes replaced chunk from chunks.pack.
        (shared / "chunk-0001.js").write_bytes(b"export const unpacked1 = true;\n")
        pruned = self.pack.pack_deflate_archive(shared)
        self.assertIsNotNone(pruned)
        parsed3 = self.pack._parse_deflate_archive(archive_path.read_bytes())
        assert parsed3 is not None
        self.assertNotIn(b"chunk-0001.js", parsed3)
        self.assertIn(b"chunk-0002.js", parsed3)
        # Re-running after raw-only prune is idempotent.
        self.assertIsNone(self.pack.pack_deflate_archive(shared))

    def test_pack_deflate_archive_skips_when_blocks_not_reduced(self) -> None:
        d = Path(self.tmp.name) / "single-deflate"
        d.mkdir()
        (d / "only.js.deflate").write_bytes(self.pack.deflate_raw(b"export const x = 1;"))
        self.assertIsNone(self.pack.pack_deflate_archive(d))
        self.assertTrue((d / "only.js.deflate").is_file())
        self.assertFalse((d / self.pack.ARCHIVE_NAME).exists())


    def test_pack_app_resources_consolidates_viewer_chunks_and_assets_including_small_raw_files(self) -> None:
        res = Path(self.tmp.name) / "app-resources-viewers"
        wv_chunks = res / "markdown-viewer/webviews-app/chunks"
        wv_assets = res / "markdown-viewer/webviews-app/assets"
        ap_chunks = res / "CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/chunks"
        for d in (wv_chunks, wv_assets, ap_chunks):
            d.mkdir(parents=True)

        # Mix big (>= 4 KiB) and tiny (< 4 KiB) raw chunks so pack_folder packs big ones to .deflate
        # and leaves tiny ones raw, then pack_deflate_archive folds BOTH into chunks.pack.
        big_mjs = b"export const big = " + (b"1234567890" * 1000) + b";\n"
        (wv_chunks / "view.mjs").write_bytes(big_mjs)
        for i in range(10):
            (wv_chunks / f"tiny-{i}.mjs").write_bytes(f"export const t{i} = {i};\n".encode())
        # Non-allowlisted file stays raw.
        (wv_chunks / "notes.txt").write_bytes(b"keep me")

        # Webviews-app assets: mix .woff2 + .css.
        for i in range(6):
            (wv_assets / f"font-{i}.woff2").write_bytes(b"wOF2" + bytes([i]) * 200)
        (wv_assets / "style.css").write_bytes(b".katex{font-size:1em}\n")

        # Agent-pane chunks: mix font chunk + tiny chunks.
        font_chunk = b'var F="data:font/woff2;base64,d09GMg==";export{F as default};\n'
        (ap_chunks / "Inter-latin-wght-ABCD1234.js").write_bytes(font_chunk)
        for i in range(6):
            (ap_chunks / f"lazy-{i}.js").write_bytes(f"export const l{i} = {i};\n".encode())

        cache = Path(self.tmp.name) / "viewer-cache"
        rc = self.pack.main(["--app-resources", str(res), "--cache", str(cache)])
        self.assertEqual(rc, 0)

        for d in (wv_chunks, wv_assets, ap_chunks):
            self.assertTrue((d / self.pack.ARCHIVE_NAME).is_file(), f"missing chunks.pack in {d}")

        wv_parsed = self.pack._parse_deflate_archive((wv_chunks / self.pack.ARCHIVE_NAME).read_bytes())
        assert wv_parsed is not None
        self.assertEqual(zlib.decompress(wv_parsed[b"view.mjs"], -15), big_mjs)
        self.assertEqual(zlib.decompress(wv_parsed[b"tiny-0.mjs"], -15), b"export const t0 = 0;\n")
        self.assertNotIn(b"notes.txt", wv_parsed)
        self.assertTrue((wv_chunks / "notes.txt").is_file())
        self.assertFalse((wv_chunks / "tiny-0.mjs").exists())
        self.assertFalse((wv_chunks / "view.mjs.deflate").exists())

        assets_parsed = self.pack._parse_deflate_archive((wv_assets / self.pack.ARCHIVE_NAME).read_bytes())
        assert assets_parsed is not None
        self.assertEqual(zlib.decompress(assets_parsed[b"font-0.woff2"], -15), b"wOF2" + bytes([0]) * 200)
        self.assertFalse((wv_assets / "font-0.woff2").exists())

        ap_parsed = self.pack._parse_deflate_archive((ap_chunks / self.pack.ARCHIVE_NAME).read_bytes())
        assert ap_parsed is not None
        self.assertEqual(zlib.decompress(ap_parsed[b"Inter-latin-wght-ABCD1234.js"], -15), font_chunk)

        # Incremental raw rebuild overwrites archived entry and stays idempotent on second run.
        updated_tiny = b"export const t0 = 999;\n"
        (wv_chunks / "tiny-0.mjs").write_bytes(updated_tiny)
        rc2 = self.pack.main(["--app-resources", str(res), "--cache", str(cache)])
        self.assertEqual(rc2, 0)
        wv_parsed2 = self.pack._parse_deflate_archive((wv_chunks / self.pack.ARCHIVE_NAME).read_bytes())
        assert wv_parsed2 is not None
        self.assertEqual(zlib.decompress(wv_parsed2[b"tiny-0.mjs"], -15), updated_tiny)
        self.assertFalse((wv_chunks / "tiny-0.mjs").exists())

        blob_before = (wv_chunks / self.pack.ARCHIVE_NAME).read_bytes()
        self.assertIsNone(self.pack.pack_deflate_archive(wv_chunks, include_raw_extensions=self.pack.PACKED_EXTENSIONS))
        self.assertEqual((wv_chunks / self.pack.ARCHIVE_NAME).read_bytes(), blob_before)


    def test_pack_app_resources_uses_xz_for_macos_viewers_and_pages_shared(self) -> None:
        res = Path(self.tmp.name) / "app-resources-xz"
        ap_root = res / "CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane"
        ap_chunks = ap_root / "chunks"
        wv_chunks = res / "markdown-viewer/webviews-app/chunks"
        shared = res / "CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/__shared"
        for d in (ap_chunks, wv_chunks, shared):
            d.mkdir(parents=True)

        # Realistic semi-structured CSS/JS (> 64 KiB) where LZMA2 beats raw-DEFLATE by multiple 4 KiB blocks.
        pane_css = b"".join(
            f".cmux-token-{i:04d} {{ color: rgb({i % 255}, {(i * 7) % 255}, {(i * 13) % 255}); grid-column: {(i % 12) + 1}; }}\n".encode()
            for i in range(1800)
        )
        pane_js = b"".join(
            f"export function boot_{i:04d}(x) {{ return x + {(i * 31) % 997}; }}\n".encode()
            for i in range(1800)
        )
        big_chunk = b"".join(
            f"export const symbol_{i:04d} = {{ id: {i}, name: 'lang_{i % 64}', hash: '{i * 2654435761:08x}' }};\n".encode()
            for i in range(1800)
        )
        (ap_root / "pane.css").write_bytes(pane_css)
        (ap_root / "pane.js").write_bytes(pane_js)
        (ap_chunks / "shiki-big.js").write_bytes(big_chunk)
        (ap_chunks / "tiny.js").write_bytes(b"export const t = 1;\n")
        (wv_chunks / "view.mjs").write_bytes(big_chunk)
        (wv_chunks / "tiny.mjs").write_bytes(b"export const m = 1;\n")
        # pages/__shared must stay raw-DEFLATE for Linux cmux-tui-core compatibility.
        (shared / "page-big.js.deflate").write_bytes(self.pack.deflate_raw(big_chunk))
        (shared / "page-small.js.deflate").write_bytes(self.pack.deflate_raw(b"export const s = 1;\n"))

        cache = Path(self.tmp.name) / "xz-cache"
        rc = self.pack.main(["--app-resources", str(res), "--cache", str(cache)])
        self.assertEqual(rc, 0)

        # agent-pane/pane.css -> pane.css.xz, while pane.js stays pane.js.deflate.
        self.assertTrue((ap_root / "pane.css.xz").is_file())
        self.assertFalse((ap_root / "pane.css").exists())
        self.assertFalse((ap_root / "pane.css.deflate").exists())
        self.assertEqual(lzma.decompress((ap_root / "pane.css.xz").read_bytes()), pane_css)
        self.assertTrue((ap_root / "pane.js.deflate").is_file())
        self.assertFalse((ap_root / "pane.js.xz").exists())

        # macOS-only chunks.pack archives store big entries as `<name>.xz` and tiny ones as `<name>`.
        for d, big_name, tiny_name in [
            (ap_chunks, b"shiki-big.js", b"tiny.js"),
            (wv_chunks, b"view.mjs", b"tiny.mjs"),
        ]:
            parsed = self.pack._parse_deflate_archive((d / self.pack.ARCHIVE_NAME).read_bytes())
            assert parsed is not None
            self.assertIn(big_name + b".xz", parsed)
            self.assertNotIn(big_name, parsed)
            self.assertEqual(lzma.decompress(parsed[big_name + b".xz"]), big_chunk)
            self.assertIn(tiny_name, parsed)
            self.assertNotIn(tiny_name + b".xz", parsed)

        # pages/__shared upgrades large entries to <name>.xz and keeps small entries raw-DEFLATE.
        shared_parsed = self.pack._parse_deflate_archive((shared / self.pack.ARCHIVE_NAME).read_bytes())
        assert shared_parsed is not None
        self.assertIn(b"page-big.js.xz", shared_parsed)
        self.assertNotIn(b"page-big.js", shared_parsed)
        self.assertEqual(lzma.decompress(shared_parsed[b"page-big.js.xz"]), big_chunk)
        self.assertIn(b"page-small.js", shared_parsed)
        self.assertNotIn(b"page-small.js.xz", shared_parsed)
        self.assertEqual(zlib.decompress(shared_parsed[b"page-small.js"], -15), b"export const s = 1;\n")

        # Incremental rebuild where a previously XZ chunk shrinks to tiny removes the stale .xz key.
        (ap_chunks / "shiki-big.js").write_bytes(b"export const shrunk = 1;\n")
        rc2 = self.pack.main(["--app-resources", str(res), "--cache", str(cache)])
        self.assertEqual(rc2, 0)
        ap_parsed2 = self.pack._parse_deflate_archive((ap_chunks / self.pack.ARCHIVE_NAME).read_bytes())
        assert ap_parsed2 is not None
        self.assertNotIn(b"shiki-big.js.xz", ap_parsed2)
        self.assertEqual(zlib.decompress(ap_parsed2[b"shiki-big.js"], -15), b"export const shrunk = 1;\n")


    def test_pack_app_resources_packs_cold_subpage_html_and_fixtures_archive(self) -> None:
        res = Path(self.tmp.name) / "app-resources-wave48"
        pages = res / "CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages"
        hot_home = pages / "home-channels"
        hot_sidebar = pages / "sidebar-chats"
        cold_settings = pages / "settings"
        fixtures = res / "CmuxAgentQuestion_CmuxAgentQuestion.bundle/Contents/Resources/Fixtures"
        for d in (hot_home, hot_sidebar, cold_settings, fixtures):
            d.mkdir(parents=True)

        big_html = ("<!doctype html><html><body>" + ("<div>cmux page shell</div>\n" * 400) + "</body></html>").encode()
        (hot_home / "index.html").write_bytes(big_html)
        (hot_sidebar / "index.html").write_bytes(big_html)
        (cold_settings / "index.html").write_bytes(big_html)
        (fixtures / "alpha.request.json").write_bytes(b"{\"permissionId\":\"p1\",\"session\":\"s1\",\"request\":{}}")
        (fixtures / "alpha.json").write_bytes(b"{\"state\":\"pending\",\"title\":\"Alpha\"}")

        rc = self.pack.main(["--app-resources", str(res), "--no-cache"])
        self.assertEqual(rc, 0)

        # Hot first-window pages remain raw; cold subpage index.html is packed as .deflate.
        self.assertTrue((hot_home / "index.html").exists())
        self.assertFalse((hot_home / "index.html.deflate").exists())
        self.assertTrue((hot_sidebar / "index.html").exists())
        self.assertFalse((hot_sidebar / "index.html.deflate").exists())
        self.assertFalse((cold_settings / "index.html").exists())
        self.assertTrue((cold_settings / "index.html.deflate").exists())
        self.assertEqual(zlib.decompress((cold_settings / "index.html.deflate").read_bytes(), -15), big_html)

        # AgentQuestion Fixtures JSON files are consolidated into Fixtures/chunks.pack.
        self.assertFalse((fixtures / "alpha.request.json").exists())
        self.assertFalse((fixtures / "alpha.json").exists())
        parsed = self.pack._parse_deflate_archive((fixtures / self.pack.ARCHIVE_NAME).read_bytes())
        assert parsed is not None
        self.assertEqual(sorted(parsed), [b"alpha.json", b"alpha.request.json"])
        self.assertEqual(zlib.decompress(parsed[b"alpha.json"], -15), b"{\"state\":\"pending\",\"title\":\"Alpha\"}")


    def test_pack_app_resources_builds_solid_v2_archive_smaller_than_v1_and_updates_incrementally(self) -> None:
        res = Path(self.tmp.name) / "app-resources-solid-v2"
        wv_chunks = res / "markdown-viewer/webviews-app/chunks"
        wv_chunks.mkdir(parents=True)

        # Six grammar-like chunks sharing a large common vocabulary so solid XZ beats per-entry XZ.
        shared_vocab = "".join(
            f"const rule_{i:03d} = {{ match: /\\b(function|return|interface|export|import|async|await)_{i}\\b/, scope: \"keyword.control.{i}\" }};\n"
            for i in range(450)
        )
        raw_map: dict[bytes, bytes] = {}
        for k in range(6):
            body = (f"// grammar {k}\n" + shared_vocab + f"export const id = {k};\n").encode()
            name = f"lang-{k}.mjs"
            (wv_chunks / name).write_bytes(body)
            raw_map[name.encode()] = body
        # Also include a pre-compressed font-like chunk that stays standalone raw-DEFLATE.
        font_body = b"data:font/woff2;base64," + bytes((i * 73) % 256 for i in range(4096))
        (wv_chunks / "Geist-latin-wght-ABCD1234.js").write_bytes(font_body)
        raw_map[b"Geist-latin-wght-ABCD1234.js"] = font_body

        # Compare against a per-entry CMUXPK01 XZ archive.
        v1_entries = {
            (k + b".xz" if k != b"Geist-latin-wght-ABCD1234.js" else k): (
                lzma.compress(v, format=lzma.FORMAT_XZ, preset=6)
                if k != b"Geist-latin-wght-ABCD1234.js"
                else self.pack.deflate_raw(v)
            )
            for k, v in raw_map.items()
        }
        v1_blob = self.pack.build_deflate_archive(v1_entries)

        rc = self.pack.main(["--app-resources", str(res), "--no-cache"])
        self.assertEqual(rc, 0)
        v2_blob = (wv_chunks / self.pack.ARCHIVE_NAME).read_bytes()
        self.assertTrue(v2_blob.startswith(self.pack.ARCHIVE_V2_MAGIC))
        self.assertLess(len(v2_blob), len(v1_blob) // 2)

        decoded = self.pack.read_archive_raw(v2_blob)
        self.assertEqual(decoded, raw_map)

        # Incremental update replacing one chunk must preserve all other chunks cleanly.
        updated_body = b"// updated grammar 2\nexport const id = 222;\n"
        (wv_chunks / "lang-2.mjs").write_bytes(updated_body)
        raw_map[b"lang-2.mjs"] = updated_body
        rc2 = self.pack.main(["--app-resources", str(res), "--no-cache"])
        self.assertEqual(rc2, 0)
        decoded2 = self.pack.read_archive_raw((wv_chunks / self.pack.ARCHIVE_NAME).read_bytes())
        self.assertEqual(decoded2, raw_map)

    def test_noop_rebuild_skips_decompressing_unchanged_v2_archive(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            chunks = Path(tmp) / "chunks"
            chunks.mkdir()
            vocab = "".join(f"export function helper_{i}(arg_{i}) {{ return arg_{i} + {i * 17}; }}\n" for i in range(180))
            for idx in range(6):
                (chunks / f"c{idx}.js").write_text(vocab + f"export const id = {idx};\n", encoding="utf-8")
            first = self.pack.pack_deflate_archive(
                chunks, include_raw_extensions=(".js",), use_xz=True, xz_raw_entries=True
            )
            self.assertIsNotNone(first)
            self.assertTrue((chunks / self.pack.ARCHIVE_NAME).read_bytes().startswith(self.pack.ARCHIVE_V2_MAGIC))
            with mock.patch.object(self.pack, "_parse_solid_archive", side_effect=AssertionError("should not decode")), \
                 mock.patch.object(self.pack, "_deflate_cached", side_effect=AssertionError("should not re-deflate")):
                second = self.pack.pack_deflate_archive(
                    chunks, include_raw_extensions=(".js",), use_xz=True, xz_raw_entries=True
                )
            self.assertIsNone(second)

if __name__ == "__main__":
    unittest.main()
