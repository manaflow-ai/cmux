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


if __name__ == "__main__":
    unittest.main()
