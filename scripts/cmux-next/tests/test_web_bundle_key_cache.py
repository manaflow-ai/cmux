#!/usr/bin/env python3
"""web-bundle-key.py's digest cache (DigestCache): a hit returns what a read would, and any write is seen, even one
that keeps the size and puts the mtime back (ctime moves). Run: python3 scripts/cmux-next/tests/test_web_bundle_key_cache.py"""
import importlib.util
import os
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("web_bundle_key", os.path.join(HERE, "..", "web-bundle-key.py"))


def load(cache_dir):
    os.environ["CMUX_WEB_BUNDLE_KEY_CACHE"] = cache_dir
    module = importlib.util.module_from_spec(SPEC)
    SPEC.loader.exec_module(module)
    return module


class DigestCacheTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.join(self.tmp.name, "root")
        os.makedirs(self.root)
        self.file = os.path.join(self.root, "a.txt")
        with open(self.file, "w") as f:
            f.write("one")
        old = time.time() - 60
        os.utime(self.file, (old, old))
        self.cache = os.path.join(self.tmp.name, "cache")

    def tearDown(self):
        os.environ.pop("CMUX_WEB_BUNDLE_KEY_CACHE", None)
        self.tmp.cleanup()

    def fresh(self, racy_ns=0):
        # setUp's utime moved the file's ctime to now, so the default racy-clean window would keep it out of the cache.
        m = load(self.cache)
        m.DigestCache.RACY_NS = racy_ns
        m.DIGESTS.bind(self.root)
        return m

    def test_highlights_only_invalidate_when_a_tip_is_possible(self):
        import subprocess
        from pathlib import Path
        from unittest.mock import patch

        root = Path(self.root)
        m = self.fresh()
        note = root / "release-notes/next/highlights/chief.md"
        note.parent.mkdir(parents=True)
        rel = note.relative_to(root).as_posix()

        def git(*args):
            subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                           cwd=root, check=True, capture_output=True)

        def commit(text):
            note.write_text(text)
            git("add", rel)
            git("commit", "-m", "note")

        git("init")
        commit("title: Chief\n\nReconnected.")
        with patch.object(m, "source_inputs", return_value=[m.HIGHLIGHT_GLOB]), \
                patch.object(m, "toolchain_identity", return_value="test"):
            before = m.source_key(root)
            commit("title: Chief reconnects\n\nReconnected.")
            self.assertEqual(before, m.source_key(root))
            self.assertEqual(m.tip_inputs(root, "HEAD^", "HEAD"), [])
            self.assertIsNone(m.tip_inputs(root, "unknown", "HEAD"))
            commit("title: Chief\r\n TiP : agent.browser\r\n\r\nReconnected.")
            self.assertNotEqual(before, m.source_key(root))
            self.assertEqual(m.tip_inputs(root, "HEAD^", "HEAD"), [rel])
            commit("title: Chief\n\nReconnected.")
            self.assertEqual(before, m.source_key(root))
            self.assertEqual(m.tip_inputs(root, "HEAD^", "HEAD"), [rel])

    def test_source_key_tracks_web_catalogs_and_falls_back_on_unknown_paths(self):
        import subprocess
        from pathlib import Path
        from unittest.mock import patch

        m = self.fresh()
        root = Path(self.root)
        sources = root / "Packages/macOS/CmuxNext/Sources"
        used = sources / "Web/Strings.xcstrings.d/title.xcstrings"
        other = sources / "Native/Strings.xcstrings"
        for catalog in (used, other):
            catalog.parent.mkdir(parents=True)
            catalog.write_text("one")
        generator = root / m.GEN_STRINGS
        generator.parent.mkdir(parents=True)
        generator.write_text('const sources = "Packages/macOS/CmuxNext/Sources";\n'
                             'const page = {file: `${sources}/Web/Strings.xcstrings.d`};')
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        with patch.object(m, "toolchain_identity", return_value="test"):
            before = m.source_key(root)
            other.write_text("two")
            self.assertEqual(before, m.source_key(root))
            used.write_text("two")
            self.assertNotEqual(before, m.source_key(root))
            generator.write_text(generator.read_text() + "\nconst another = {file: computed};")
            broad = m.source_key(root)
            other.write_text("three")
            self.assertNotEqual(broad, m.source_key(root))

    def test_hit_matches_read_and_survives_a_new_process(self):
        m = self.fresh()
        want = m._read_digest(self.file)
        self.assertEqual(m.file_digest(self.file), want)
        m.DIGESTS.save()
        m2 = self.fresh()
        self.assertIn(os.path.abspath(self.file), m2.DIGESTS.entries)
        self.assertEqual(m2.file_digest(self.file), want)

    def test_same_size_write_with_mtime_put_back_is_seen(self):
        m = self.fresh()
        m.file_digest(self.file)
        m.DIGESTS.save()
        st = os.stat(self.file)
        time.sleep(0.01)
        with open(self.file, "w") as f:
            f.write("two")
        os.utime(self.file, ns=(st.st_atime_ns, st.st_mtime_ns))
        m2 = self.fresh()
        self.assertEqual(m2.file_digest(self.file), m2._read_digest(self.file))

    def test_a_just_written_file_is_not_remembered(self):
        with open(self.file, "w") as f:
            f.write("racy")
        m = self.fresh(racy_ns=2_000_000_000)
        m.file_digest(self.file)
        self.assertNotIn(os.path.abspath(self.file), m.DIGESTS.entries)

    def test_off_reads_every_time(self):
        m = load("0")
        m.DIGESTS.bind(self.root)
        self.assertIsNone(m.DIGESTS.path)
        self.assertEqual(m.file_digest(self.file), m._read_digest(self.file))

    def test_verify_stamp_and_outputs_cache_output_digests_across_processes(self):
        import io
        import subprocess
        from pathlib import Path
        from unittest.mock import patch

        root = Path(self.root)
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        src_file = root / "webviews/src/index.ts"
        src_file.parent.mkdir(parents=True)
        src_file.write_text("export const v = 1;\n")
        out_file = root / "Resources/markdown-viewer/webviews-app/app.js"
        out_file.parent.mkdir(parents=True)
        out_file.write_text("console.log(1);\n")
        old = time.time() - 60
        os.utime(src_file, (old, old))
        os.utime(out_file, (old, old))

        # Cold --verify-stamp persists both source and output digests in one cache file.
        m1 = self.fresh()
        with patch.object(m1, "routed_inputs", return_value=["webviews/src/index.ts"]), \
                patch.object(m1, "toolchain_identity", return_value="test"), \
                patch("sys.stdout", new_callable=io.StringIO) as buf1:
            self.assertEqual(m1.main(["web-bundle-key.py", str(root), "--verify-stamp"]), 0)
            stamp1 = buf1.getvalue().strip()
        self.assertIn(os.path.abspath(src_file), m1.DIGESTS.entries)
        self.assertIn(os.path.abspath(out_file), m1.DIGESTS.entries)

        # Warm second process hits the cache for BOTH sources and outputs (0 file reads).
        m2 = self.fresh()
        with patch.object(m2, "routed_inputs", return_value=["webviews/src/index.ts"]), \
                patch.object(m2, "toolchain_identity", return_value="test"), \
                patch.object(m2, "_read_digest", side_effect=AssertionError("unexpected disk read on warm hit")), \
                patch("sys.stdout", new_callable=io.StringIO) as buf2:
            self.assertEqual(m2.main(["web-bundle-key.py", str(root), "--verify-stamp"]), 0)
            self.assertEqual(buf2.getvalue().strip(), stamp1)

        # Standalone --source does not prune cached output digests.
        m3 = self.fresh()
        with patch.object(m3, "routed_inputs", return_value=["webviews/src/index.ts"]), \
                patch.object(m3, "toolchain_identity", return_value="test"):
            m3.DIGESTS.dirty = True
            m3.source_key(str(root))
        m4 = self.fresh()
        self.assertIn(os.path.abspath(out_file), m4.DIGESTS.entries)

        # Standalone --outputs binds the cache and hits with 0 disk reads; editing invalidates.
        m5 = load(self.cache)
        m5.DigestCache.RACY_NS = 0
        with patch.object(m5, "_read_digest", side_effect=AssertionError("unexpected read on warm --outputs")):
            d1 = m5.output_digest(str(root))
        time.sleep(0.01)
        out_file.write_text("console.log(2);\n")
        m6 = self.fresh()
        self.assertNotEqual(m6.output_digest(str(root)), d1)




    def test_non_bundle_test_bench_gallery_edits_do_not_invalidate_source_key(self):
        import subprocess
        from pathlib import Path
        from unittest.mock import patch

        root = Path(self.root)
        m = self.fresh()

        def git(*args):
            subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                           cwd=root, check=True, capture_output=True)

        def write(rel, body):
            fp = root / rel
            fp.parent.mkdir(parents=True, exist_ok=True)
            fp.write_text(body)

        write("webviews/src/app.tsx", "export const x = 1;\n")
        write("webviews/dev-server/viteCacheDir.mjs", "export const d = 1;\n")
        write("webviews/test/foo.test.ts", "expect(1).toBe(1);\n")
        write("webviews/bench/scroll.bench.ts", "export const b = 1;\n")
        write("webviews/src/agent-session/acpmux-preview/main.tsx", "export const p = 1;\n")
        write("webviews/src/app.test.tsx", "test(1);\n")
        write("webviews/src/Card.gallery.tsx", "export const g = 1;\n")
        git("init")
        git("add", "-A")
        git("commit", "-m", "init")

        with patch.object(m, "routed_inputs", return_value=["webviews"]), \
                patch.object(m, "toolchain_identity", return_value="test"):
            base = m.source_key(root)
            write("webviews/test/foo.test.ts", "expect(2).toBe(2);\n")
            write("webviews/bench/scroll.bench.ts", "export const b = 2;\n")
            write("webviews/src/agent-session/acpmux-preview/main.tsx", "export const p = 2;\n")
            write("webviews/src/app.test.tsx", "test(2);\n")
            write("webviews/src/Card.gallery.tsx", "export const g = 2;\n")
            write("webviews/src/extra.spec.ts", "spec(1);\n")
            self.assertEqual(base, m.source_key(root))
            write("webviews/dev-server/viteCacheDir.mjs", "export const d = 2;\n")
            self.assertNotEqual(base, m.source_key(root))
            write("webviews/dev-server/viteCacheDir.mjs", "export const d = 1;\n")
            self.assertEqual(base, m.source_key(root))
            write("webviews/src/app.tsx", "export const x = 2;\n")
            self.assertNotEqual(base, m.source_key(root))


class SpecifierCacheTests(unittest.TestCase):
    def setUp(self):
        import subprocess
        from pathlib import Path

        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.cache = os.path.join(self.tmp.name, "cache")
        self.root.mkdir()
        self.git_env = {
            **os.environ,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        subprocess.run(["git", "-C", str(self.root), "init", "-q", "-b", "main"], env=self.git_env, check=True)
        self.write("web/data/a.json", '{"v": 1}\n')
        self.write("web/data/b.json", '{"v": 2}\n')
        self.write("webviews/src/local.ts", "export const x = 1;\n")
        self.write("webviews/src/entry.ts", "import './local';\nimport a from '../../web/data/a.json';\nexport { a };\n")
        subprocess.run(["git", "-C", str(self.root), "add", "-A"], env=self.git_env, check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-qm", "base"], env=self.git_env, check=True)

    def tearDown(self):
        os.environ.pop("CMUX_WEB_BUNDLE_KEY_CACHE", None)
        self.tmp.cleanup()

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        return p

    def test_warm_specifier_cache_skips_reopening_webviews_files_and_matches_uncached(self):
        import builtins
        from unittest.mock import patch

        m_unc = load("0")
        with patch.object(m_unc, "toolchain_identity", return_value="test"):
            want_inputs = m_unc.imported_inputs(str(self.root))
            want_key = m_unc.source_key(str(self.root))
        self.assertEqual(want_inputs, ["web/data/a.json"])

        # Populate cache (RACY_NS=0 so fresh setUp files are cached immediately)
        m1 = load(self.cache)
        m1.DigestCache.RACY_NS = 0
        with patch.object(m1, "toolchain_identity", return_value="test"):
            self.assertEqual(m1.source_key(str(self.root)), want_key)
        self.assertIn(os.path.abspath(self.root / "webviews/src/entry.ts"), m1.DIGESTS.specifiers)

        # Second process must NOT reopen settled webviews/src files during imported_inputs
        m2 = load(self.cache)
        m2.DigestCache.RACY_NS = 0
        real_open = builtins.open
        reopened = []

        def tracking_open(file, *args, **kwargs):
            if isinstance(file, (str, os.PathLike)) and "webviews/src/" in os.fspath(file):
                reopened.append(os.fspath(file))
            return real_open(file, *args, **kwargs)

        with patch.object(m2, "toolchain_identity", return_value="test"), (
            patch.object(builtins, "open", side_effect=tracking_open)
        ):
            got_inputs = m2.imported_inputs(str(self.root))
            got_key = m2.source_key(str(self.root))
        self.assertEqual(got_inputs, want_inputs)
        self.assertEqual(got_key, want_key)
        self.assertEqual(reopened, [])

    def test_same_size_edit_with_restored_mtime_and_racy_edit_both_invalidate_specifier_cache(self):
        from unittest.mock import patch

        m1 = load(self.cache)
        m1.DigestCache.RACY_NS = 0
        with patch.object(m1, "toolchain_identity", return_value="test"):
            k1 = m1.source_key(str(self.root))

        # Same-size edit with mtime put back (ctime moves) switches a.json -> b.json
        entry = self.root / "webviews/src/entry.ts"
        st = os.stat(entry)
        time.sleep(0.01)
        entry.write_text("import './local';\nimport b from '../../web/data/b.json';\nexport { b };\n", encoding="utf-8")
        os.utime(entry, ns=(st.st_atime_ns, st.st_mtime_ns))

        m2 = load(self.cache)
        with patch.object(m2, "toolchain_identity", return_value="test"):
            self.assertEqual(m2.imported_inputs(str(self.root)), ["web/data/b.json"])
            k2 = m2.source_key(str(self.root))
        self.assertNotEqual(k2, k1)
        # Default RACY_NS kept the just-written file out of the specifier cache
        self.assertNotIn(os.path.abspath(entry), m2.DIGESTS.specifiers)

    def test_legacy_v1_cache_without_specifiers_loads_and_upgrades(self):
        import json
        from pathlib import Path
        from unittest.mock import patch

        m1 = load(self.cache)
        m1.DigestCache.RACY_NS = 0
        with patch.object(m1, "toolchain_identity", return_value="test"):
            want = m1.source_key(str(self.root))

        cache_files = list(Path(self.cache).glob("*.json"))
        self.assertEqual(len(cache_files), 1)
        data = json.loads(cache_files[0].read_text(encoding="utf-8"))
        self.assertIn("specifiers", data)
        data.pop("specifiers")
        cache_files[0].write_text(json.dumps(data), encoding="utf-8")

        m2 = load(self.cache)
        m2.DigestCache.RACY_NS = 0
        with patch.object(m2, "toolchain_identity", return_value="test"):
            self.assertEqual(m2.source_key(str(self.root)), want)
        upgraded = json.loads(cache_files[0].read_text(encoding="utf-8"))
        self.assertIn("specifiers", upgraded)
        self.assertIn(os.path.abspath(self.root / "webviews/src/entry.ts"), upgraded["specifiers"])



    def test_changed_specifiers_code_key_invalidates_cached_specifiers_but_keeps_file_digests(self):
        import json
        from pathlib import Path
        from unittest.mock import patch

        m1 = load(self.cache)
        m1.DigestCache.RACY_NS = 0
        with patch.object(m1, "toolchain_identity", return_value="test"):
            want = m1.source_key(str(self.root))

        cache_files = list(Path(self.cache).glob("*.json"))
        self.assertEqual(len(cache_files), 1)
        data = json.loads(cache_files[0].read_text(encoding="utf-8"))
        self.assertTrue(data.get("specifiers_key"))
        # Poison cached specifier under an outdated script digest
        entry_key = os.path.abspath(self.root / "webviews/src/entry.ts")
        data["specifiers_key"] = "stale-script-digest"
        data["specifiers"][entry_key][1] = [["../../web/data/b.json", "web/data/b.json"]]
        cache_files[0].write_text(json.dumps(data), encoding="utf-8")

        m2 = load(self.cache)
        m2.DigestCache.RACY_NS = 0
        # File digests must still load, while stale specifiers must be discarded and re-extracted
        with patch.object(m2, "toolchain_identity", return_value="test"):
            self.assertEqual(m2.imported_inputs(str(self.root)), ["web/data/a.json"])
            self.assertEqual(m2.source_key(str(self.root)), want)
        self.assertIn(entry_key, m2.DIGESTS.entries)

    def test_outputs_save_preserves_cached_specifiers(self):
        import json
        from pathlib import Path
        from unittest.mock import patch

        out_file = self.write("Resources/markdown-viewer/webviews-app/app.js", "console.log(1);\n")
        m1 = load(self.cache)
        m1.DigestCache.RACY_NS = 0
        with patch.object(m1, "toolchain_identity", return_value="test"):
            m1.source_key(str(self.root))
        entry_key = os.path.abspath(self.root / "webviews/src/entry.ts")
        self.assertIn(entry_key, m1.DIGESTS.specifiers)

        # Running --outputs (which does not walk webviews specifiers) must not wipe specifiers on save
        out_file.write_text("console.log(2);\n", encoding="utf-8")
        m2 = load(self.cache)
        m2.DigestCache.RACY_NS = 0
        m2.output_digest(str(self.root))

        cache_files = list(Path(self.cache).glob("*.json"))
        data = json.loads(cache_files[0].read_text(encoding="utf-8"))
        self.assertIn(entry_key, data.get("specifiers", {}))

    def test_exec_without_dunder_file_in_globals_succeeds(self):
        ns = {"__name__": "web_bundle_key_exec_no_file"}
        with open(SPEC.origin, encoding="utf-8") as fh:
            source = fh.read()
        exec(compile(source, "<web-bundle-key>", "exec"), ns)
        self.assertIsNone(ns["DigestCache"]._specifiers_code_key())
        self.assertIsNone(ns["DIGESTS"].specifiers_key)


if __name__ == "__main__":
    unittest.main()
