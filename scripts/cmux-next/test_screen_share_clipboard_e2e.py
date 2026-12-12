#!/usr/bin/env python3
"""Tests of screen_share_clipboard_e2e.py's pure parts: the seeded items both jobs derive, the uri-list both ways,
the staging folder verdict and the result file. Stdlib only:
    python3 scripts/cmux-next/test_screen_share_clipboard_e2e.py
"""
from __future__ import annotations

import importlib.util
import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("ssclip", HERE / "screen_share_clipboard_e2e.py")
ssclip = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ssclip)


def png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    out, i = [], 8
    while i < len(data):
        (n,) = struct.unpack(">I", data[i:i + 4])
        kind, body = data[i + 4:i + 8], data[i + 8:i + 8 + n]
        (crc,) = struct.unpack(">I", data[i + 8 + n:i + 12 + n])
        assert crc == zlib.crc32(kind + body) & 0xFFFFFFFF, kind
        out.append((kind, body))
        i += 12 + n
    return out


class Items(unittest.TestCase):
    def test_both_jobs_derive_the_same_items(self):
        self.assertEqual(ssclip.png("r1", "A"), ssclip.png("r1", "A"))
        self.assertEqual(ssclip.file_item("r1", "F1"), ssclip.file_item("r1", "F1"))

    def test_items_differ_by_label_and_seed(self):
        self.assertNotEqual(ssclip.png("r1", "A"), ssclip.png("r1", "B"))
        self.assertNotEqual(ssclip.png("r1", "A"), ssclip.png("r2", "A"))
        self.assertNotEqual(ssclip.file_item("r1", "F1")[1], ssclip.file_item("r1", "F2")[1])
        self.assertNotEqual(ssclip.file_item("r1", "F1")[1], ssclip.file_item("r2", "F1")[1])

    def test_png_is_valid_and_sized(self):
        chunks = png_chunks(ssclip.png("seed", "A", 40, 30))
        self.assertEqual([k for k, _ in chunks], [b"IHDR", b"IDAT", b"IEND"])
        w, h, depth, color = struct.unpack(">IIBB", chunks[0][1][:10])
        self.assertEqual((w, h, depth, color), (40, 30, 8, 2))
        rows = zlib.decompress(chunks[1][1])
        self.assertEqual(len(rows), 30 * (1 + 40 * 3))

    def test_png_spans_several_parts(self):
        # Noise does not compress: the default image is past one 16 KiB part, so reassembly is exercised.
        self.assertGreater(len(ssclip.png("seed", "A")), 16 * 1024 * 2)

    def test_file_item_is_large_with_a_spaced_name(self):
        name, data = ssclip.file_item("seed", "F2")
        self.assertEqual(name, "ssclip F2.bin")
        self.assertGreaterEqual(len(data), 200_000)
        self.assertLess(len(data), 200_000 + 65_536)

    def test_markers_are_per_run(self):
        self.assertEqual(ssclip.marker("123-1", "ready"), "ssclip-123-1-ready")
        self.assertNotEqual(ssclip.marker("1", "got-A"), ssclip.marker("2", "got-A"))
        with self.assertRaises(ValueError):
            ssclip.marker("1", "go")


class UriList(unittest.TestCase):
    def test_round_trip_with_spaces_and_unicode(self):
        paths = ["/tmp/ssclip F1.bin", "/run/user/1000/cmux-rd-clipboard/x/naïve #1.png"]
        data = ssclip.uri_list(paths)
        self.assertTrue(data.endswith(b"\r\n"))
        self.assertNotIn(b" ", data)
        self.assertEqual(ssclip.parse_uris(data), paths)

    def test_gnome_copied_files_and_comments(self):
        data = b"copy\nfile:///tmp/a%20b\n# a comment\nhttps://example.com/x\nfile://localhost/tmp/c\n"
        self.assertEqual(ssclip.parse_uris(data), ["/tmp/a b", "/tmp/c"])

    def test_remote_host_file_uri_is_not_local(self):
        self.assertEqual(ssclip.parse_uris(b"file://otherhost/tmp/a\n"), [])


class Staging(unittest.TestCase):
    good = {"root": 0o700, "folder": 0o700, "file": 0o600}

    def test_xdg_runtime_dir_root(self):
        ok, why = ssclip.staging_verdict("/run/user/1000/cmux-rd-clipboard/abc/f.bin", 1000, "/run/user/1000",
                                         self.good, False)
        self.assertTrue(ok, why)

    def test_tmp_fallback_root_names_the_uid(self):
        self.assertTrue(ssclip.staging_verdict("/tmp/cmux-rd-clipboard-1000/abc/f.bin", 1000, None, self.good, False)[0])
        self.assertFalse(ssclip.staging_verdict("/tmp/cmux-rd-clipboard-1001/abc/f.bin", 1000, None, self.good, False)[0])

    def test_elsewhere_is_refused(self):
        ok, why = ssclip.staging_verdict("/tmp/abc/f.bin", 1000, "/run/user/1000", self.good, False)
        self.assertFalse(ok)
        self.assertIn("not $XDG_RUNTIME_DIR", why)

    def test_loose_modes_are_named(self):
        for key, mode in (("root", 0o755), ("folder", 0o777), ("file", 0o644)):
            modes = dict(self.good, **{key: mode})
            ok, why = ssclip.staging_verdict("/run/user/1/cmux-rd-clipboard/a/f", 1, "/run/user/1", modes, False)
            self.assertFalse(ok)
            self.assertIn(key, why)

    def test_symlinked_root_is_refused(self):
        ok, why = ssclip.staging_verdict("/run/user/1/cmux-rd-clipboard/a/f", 1, "/run/user/1", self.good, True)
        self.assertFalse(ok)
        self.assertIn("symlink", why)


class Results(unittest.TestCase):
    def test_ok_only_when_every_check_passed(self):
        with tempfile.TemporaryDirectory() as tmp:
            checks = ssclip.Checks(Path(tmp), "host")
            self.assertEqual(checks.finish(), 1, "no checks is not a pass")
            checks.add("one", True)
            self.assertTrue(json.loads((Path(tmp) / "result.json").read_text())["ok"])
            checks.add("two", False, why="x")
            self.assertEqual(checks.finish(), 1)
            data = json.loads((Path(tmp) / "result.json").read_text())
            self.assertEqual((data["role"], data["ok"], len(data["checks"])), ("host", False, 2))

    def test_wait_for_returns_the_value_or_none(self):
        seen = iter([None, None, "v"])
        self.assertEqual(ssclip.wait_for(lambda: next(seen), 5, 0.01), "v")
        self.assertIsNone(ssclip.wait_for(lambda: None, 0.05, 0.01))

    def test_as_json_reads_the_last_json_line(self):
        self.assertEqual(ssclip.as_json('note\n{"a": 1}\n'), {"a": 1})
        self.assertIsNone(ssclip.as_json("no json"))


if __name__ == "__main__":
    unittest.main()
