"""Offline evidence checks. Run with python3 -IB cmux-next-android/scripts/test_android_parity_report.py."""

import base64
import hashlib
import json
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import zlib
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
REPORT = runpy.run_path(str(ROOT / "scripts/android-parity-report.py"))
DOCS = ROOT / "docs/android-parity"


def png(pixel):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    return (
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">II5B", 1, 1, 8, 0, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes([0, pixel]))) + chunk(b"IEND", b"")
    )


def mp4_structure():
    def box(name, data):
        return struct.pack(">I", len(data) + 8) + name + data

    return box(b"ftyp", b"isom") + box(b"mdat", b"sample") + box(b"moov", b"vide")


class OfflineReviewTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.roots = {os: self.root / os for os in ("ios", "android")}
        for path in self.roots.values():
            (path / "screens").mkdir(parents=True)
            (path / "videos").mkdir()

    def discover(self, review=None):
        rows, media = REPORT["discover"](self.roots, review or {}, self.root)
        return {row["key"]: row for row in rows}, media

    def test_exact_pairing_for_an_extra_route_and_variant(self):
        (self.roots["ios"] / "screens/phone-dark-wide.png").write_bytes(png(10))
        (self.roots["android"] / "screens/phone-dark.png").write_bytes(png(20))
        (self.roots["android"] / "videos/phone-dark-wide.mp4").write_bytes(mp4_structure())
        rows, media = self.discover()
        self.assertEqual(len(media), 3)
        self.assertEqual(rows["phone-dark-wide"]["status"], "partial")
        self.assertEqual(rows["phone-light-wide"]["status"], "missing")
        self.assertEqual(rows["phone-dark"]["status"], "partial")
        self.assertEqual(rows["phone-dark-wide"]["variant"], "wide")
        self.assertEqual(rows["phone-dark-wide"]["media"]["ios"]["image"]["width"], 1)

    def test_expected_scenes_and_planned_variants_are_reported_even_without_media(self):
        rows, media = self.discover({"variants": {"large-text": ["chief", "terminal"]}})
        self.assertFalse(media)
        self.assertEqual(len(rows), 2 * len(REPORT["SCENES"]) + 4)
        self.assertEqual(rows["terminal-light-large-text"]["status"], "missing")
        self.assertEqual(rows["chief-dark-large-text"]["variant"], "large-text")
        self.assertEqual(REPORT["related_contract"]("agent-list-empty"), "AC-01")
        for route in REPORT["SCENES"]:
            self.assertIsNotNone(REPORT["related_contract"](route), route)

    def test_review_cannot_follow_changed_evidence_or_duplicate_media(self):
        key = "setup-dark"
        ios = self.roots["ios"] / "screens/setup-dark.png"
        android = self.roots["android"] / "screens/setup-dark.png"
        ios.write_bytes(png(10))
        android.write_bytes(png(20))
        self.assertEqual(self.discover()[0][key]["status"], "paired")
        review = {"evidence": {key: {"status": "pass", "test": "ExampleTest", "notes": "Checked setup"}}}
        with self.assertRaises(ValueError):
            self.discover(review)
        review["evidence"][key]["hashes"] = {
            "ios.image": hashlib.sha256(png(10)).hexdigest(),
            "android.image": hashlib.sha256(png(20)).hexdigest(),
        }
        self.assertEqual(self.discover(review)[0][key]["status"], "verified")
        android.write_bytes(png(21))
        with self.assertRaises(ValueError):
            self.discover(review)
        android.write_bytes(png(10))
        self.assertEqual(self.discover(review)[0][key]["status"], "flagged")

    def make_tour(self):
        # Small structural fixtures keep the schema checks independent of FFmpeg.
        evidence = {}
        for number, scene in enumerate(["feed-dark-wide", "terminal-dark-wide"]):
            hashes = {}
            for idx, (platform, path) in enumerate(self.roots.items()):
                shot = png(10 * number + idx)
                video = mp4_structure().replace(b"sample", b"sample" if idx else b"frames")
                (path / f"screens/{scene}.png").write_bytes(shot)
                (path / "videos/tour-dark-wide.mp4").write_bytes(video)
                hashes[f"{platform}.image"] = hashlib.sha256(shot).hexdigest()
                hashes[f"{platform}.video"] = hashlib.sha256(video).hexdigest()
            recording = {"key": "tour-dark-wide", "ios": [number, number + 1],
                         "android": [number + .2, number + 1.2]}
            evidence[scene] = {"recording": recording, "interaction": True, "hashes": hashes,
                               "status": "pass", "notes": "Reviewed intervals", "test": "Test#example"}
        return {"evidence": evidence}

    def test_one_tour_covers_several_interactions_without_duplicating_media(self):
        review = self.make_tour()
        probe = Mock(return_value=3.0)
        with patch.dict(REPORT["discover"].__globals__, video_duration=probe):
            rows, media = self.discover(review)
        self.assertEqual(probe.call_count, 2)
        self.assertNotIn("tour-dark-wide", rows)
        self.assertEqual(len(media), 6)
        for scene, entry in review["evidence"].items():
            row = rows[scene]
            self.assertTrue(row["interaction"])
            self.assertEqual(row["recording"], entry["recording"])
            self.assertEqual(row["status"], "verified")
            for platform in self.roots:
                self.assertEqual(row["media"][platform]["video"]["hash"], entry["hashes"][platform + ".video"])
        output = self.root / "report.html"
        REPORT["materialize"](DOCS / "report.html", output, {"rows": list(rows.values())}, media)
        self.assertEqual(output.read_text().count('id="chunks-'), 6)

    def test_reject_stale_video_hash_missing_side_and_invalid_intervals(self):
        review = self.make_tour()
        comparison = review["evidence"]["feed-dark-wide"]
        with patch.dict(REPORT["discover"].__globals__, video_duration=lambda path: 3.0):
            for change in [{"ios": span} for span in (
                    [-1, 1], [1, 1], [1, 0], [1, 3.1], [True, 2], [0, float("nan")], ["1", 2], [0])]:
                with self.subTest(change=change), patch.dict(comparison["recording"], change):
                    with self.assertRaisesRegex(ValueError, "time range"):
                        self.discover(review)
            for stem in ("tour-dark", "tour-light-wide", "other-dark-wide"):
                with patch.dict(comparison["recording"], key=stem), self.assertRaises(ValueError):
                    self.discover(review)
            with patch.dict(comparison["hashes"], {"ios.video": "stale"}), self.assertRaises(ValueError):
                self.discover(review)
            del comparison["recording"]["ios"]
            with self.assertRaisesRegex(ValueError, "paired screenshots and videos"):
                self.discover(review)
            del comparison["status"]
            rows, _ = self.discover(review)
            self.assertNotIn("video", rows["feed-dark-wide"]["media"]["ios"])
            self.assertIn("video", rows["feed-dark-wide"]["media"]["android"])

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg unavailable")
    def test_clip_end_uses_real_video_track_duration(self):
        path = self.root / "tour.mp4"
        subprocess.run([
            "ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=32x32:r=10:d=1.5",
            "-c:v", "mpeg4", str(path),
        ], check=True, capture_output=True)
        self.assertAlmostEqual(REPORT["video_duration"](path), 1.5)
        path.write_bytes(mp4_structure())
        with self.assertRaisesRegex(ValueError, "ffprobe"):
            REPORT["video_duration"](path)

    def test_timeline_cannot_change_approved_intervals_or_grant_a_pass(self):
        review = self.make_tour()
        key = "feed-dark-wide"
        clip = review["evidence"][key]["recording"]
        path = self.root / "tour-dark-wide.json"
        path.write_text(json.dumps({
            "evidence": {key: {"status": "pass", "recording": {"key": clip["key"], "android": clip["android"]}}},
            "sha256": {"tour-dark-wide.mp4": "a" * 64, f"{key}.png": "b" * 64},
        }))
        imported = {}
        REPORT["merge_timeline"](path, imported, {})
        self.assertNotIn("status", imported["evidence"][key])
        REPORT["merge_timeline"](path, review, {})
        clip["android"] = [.1, .4]
        with self.assertRaisesRegex(ValueError, "Conflicting recording"):
            REPORT["merge_timeline"](path, review, {})
        del clip["android"]
        with self.assertRaisesRegex(ValueError, "explicit review"):
            REPORT["merge_timeline"](path, review, {})

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg unavailable")
    def test_timeline_cli_pairs_batch_with_direct_recording_and_rejects_changed_files(self):
        shot = self.roots["android"] / "screens/feed-dark.png"
        shot.write_bytes(png(4))
        (self.roots["ios"] / "screens/feed-dark.png").write_bytes(png(6))
        (self.roots["ios"] / "videos/feed-dark.mp4").write_bytes(mp4_structure())
        video = self.roots["android"] / "videos/tour-dark.mp4"
        subprocess.run([
            "ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=32x32:r=10:d=1",
            "-c:v", "mpeg4", str(video),
        ], check=True, capture_output=True)
        timeline = video.with_suffix(".json")
        timeline.write_text(json.dumps({
            "evidence": {"feed-dark": {"recording": {"key": video.stem, "android": [0, 1]}}},
            "sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (shot, video)},
        }))
        output = self.root / "tour.html"
        command = [
            sys.executable, "-IB", str(ROOT / "scripts/android-parity-report.py"),
            "--android", str(self.roots["android"]), "--ios", str(self.roots["ios"]),
            "--timeline", str(timeline), "--output", str(output),
        ]
        subprocess.run(command, check=True, capture_output=True)
        html = output.read_text()
        rows = [row for page in re.findall(r'id="rows-\d+">(.*?)</script>', html) for row in json.loads(page)]
        feed = next(row for row in rows if row["key"] == "feed-dark")
        self.assertEqual(feed["media"]["ios"]["video"]["file"], "feed-dark.mp4")
        self.assertEqual(feed["media"]["android"]["video"]["file"], "tour-dark.mp4")
        self.assertEqual(feed["recording"]["android"], [0, 1])
        shot.write_bytes(png(8))
        failed = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("stale android timeline", failed.stderr)
        self.assertEqual(output.read_text(), html)

    def test_reject_incomplete_files_and_remote_inputs(self):
        for raw, suffix in [(png(4)[:-12], ".png"), (b"", ".png"), (mp4_structure()[:-1], ".mp4")]:
            with self.assertRaises(ValueError):
                REPORT["inspect_media"](raw, suffix)
        with self.assertRaises(ValueError):
            self.discover({"evidence": {"welcome": {"ios": {"image": "https://example.org/t.png"}}}})

    def test_overrides_stay_below_the_review_directory(self):
        with tempfile.TemporaryDirectory(dir=self.root.parent) as other:
            outside = Path(other) / "unrelated.png"
            outside.write_bytes(png(33))
            (self.root / "jump").symlink_to(Path(other), target_is_directory=True)
            for override in (str(outside), f"../{outside.parent.name}/unrelated.png", "jump/unrelated.png"):
                with self.subTest(override=override), self.assertRaisesRegex(ValueError, "local capture"):
                    self.discover({"evidence": {"welcome-dark": {"ios": {"image": override}}}})
            local = self.root / "extra"
            local.mkdir()
            (local / "phone.png").write_bytes(png(48))
            rows, _ = self.discover({"evidence": {"welcome-dark": {"ios": {"image": "extra/phone.png"}}}})
            self.assertEqual(rows["welcome-dark"]["media"]["ios"]["image"]["file"], "phone.png")

    def test_capture_directory_cannot_redirect_to_another_tree(self):
        folder = self.roots["ios"] / "screens"
        folder.rmdir()
        alternate = self.root / "other"
        alternate.mkdir()
        (alternate / "sample-dark.png").write_bytes(png(17))
        folder.symlink_to(alternate, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "local capture"):
            self.discover()

    def test_matrix_includes_gestures_and_all_id_rows(self):
        matrix = DOCS / "ios-parity-matrix.md"
        rows, variants = REPORT["contracts"](matrix)
        ids = {row["id"] for row in rows}
        self.assertIn("LA-01", ids)
        self.assertIn("RU-10", ids)
        self.assertIn("Edge back", {row["title"] for row in rows})
        self.assertTrue(set(re.findall(r"^\| ([A-Z]+-\d+) \|", matrix.read_text(), re.M)) <= ids)
        self.assertIn("portrait", variants)
        self.assertIn("adaptive-workspaces", " ".join(line for row in rows for line in row["flows"]))

    def test_large_gallery_bounds_index_and_recording_chunks(self):
        key = "sample"
        original = mp4_structure() + struct.pack(">I4s", 1048584, b"free") + bytes(1048576)
        (self.roots["android"] / "videos/sample.mp4").write_bytes(original)
        rows, media = self.discover({"expected": [f"demo-{n}-dark" for n in range(3000)]})
        output = self.root / "report.html"
        REPORT["materialize"](DOCS / "report.html", output, {"rows": list(rows.values())}, media)
        html = output.read_text()
        pages = [json.loads(page) for page in re.findall(r'id="rows-\d+">(.*?)</script>', html)]
        self.assertGreater(len(pages), 60)
        self.assertLessEqual(max(map(len, pages)), REPORT["PAGE_SIZE"])
        self.assertEqual([row["key"] for page in pages for row in page], list(rows))
        chunks = re.findall(r'id="asset-([a-f0-9]+)-(\d+)">(.*?)</script>', html)
        self.assertGreater(len(chunks), 10)
        self.assertEqual([int(index) for _, index, _ in chunks], list(range(len(chunks))))
        self.assertLessEqual(max(len(text) for _, _, text in chunks), REPORT["RAW_CHUNK"] * 4 // 3)
        self.assertEqual(original, b"".join(base64.b64decode(text, validate=True) for _, _, text in chunks))
        self.assertIn(rows[key]["media"]["android"]["video"]["hash"], html)

    def test_failed_rebuild_leaves_last_report_untouched(self):
        file = self.roots["android"] / "screens/agent-dark.png"
        file.write_bytes(png(10))
        rows, media = self.discover()
        output = self.root / "report.html"
        output.write_text("Previous report")
        file.write_bytes(png(11))
        with self.assertRaises(ValueError):
            REPORT["materialize"](DOCS / "report.html", output, {"rows": list(rows.values())}, media)
        self.assertEqual(output.read_text(), "Previous report")

    @unittest.skipUnless(shutil.which("cwebp") or shutil.which("magick"), "WebP encoder unavailable")
    def test_compact_mode_separates_display_and_source_hashes(self):
        # An ancillary PNG text chunk makes the original larger than its lossless copy.
        original = png(3)
        text = b"tEXtComment\0" + bytes(1024)
        source = (original[:-12] + struct.pack(">I", len(text) - 4) + text
                  + struct.pack(">I", zlib.crc32(text)) + original[-12:])
        (self.roots["ios"] / "screens/agent-dark.png").write_bytes(source)
        rows, media = self.discover()
        output = self.root / "report.html"
        REPORT["materialize"](DOCS / "report.html", output, {"rows": list(rows.values())}, media, compact=True)
        html = output.read_text()
        digest = hashlib.sha256(source).hexdigest()
        webp = base64.b64decode(re.search(f'id="asset-{digest}-0">(.*?)</script>', html).group(1))
        self.assertIn(b"VP8L", webp)
        self.assertIn(f'id="webp-{digest}" content="{hashlib.sha256(webp).hexdigest()}"', html)
        self.assertEqual(rows["agent-dark"]["media"]["ios"]["image"]["hash"], digest)
        cache = self.root / "local-cache"
        encoder = shutil.which("cwebp") or shutil.which("magick")
        self.assertEqual(REPORT["compact_image"](source, encoder, cache), webp)
        self.assertEqual(REPORT["compact_image"](source, "missing-encoder", cache), webp)
        next(cache.iterdir()).write_bytes(b"truncated")
        self.assertEqual(REPORT["compact_image"](source, encoder, cache), webp)

    def test_landscape_orientation_is_not_stripped_by_the_compact_encoder(self):
        for order, signature in ((">", b"MM"), ("<", b"II")):
            image = png(9)
            directory = struct.pack(order + "HIHHHIHI", 42, 8, 1, 0x112, 3, 1, 8, 0)
            exif = b"eXIf" + signature + directory
            with_exif = (image[:33] + struct.pack(">I", len(exif) - 4) + exif
                         + struct.pack(">I", zlib.crc32(exif)) + image[33:])
            self.assertEqual(REPORT["png_orientation"](with_exif), 8)
            with patch("shutil.which", return_value=None):
                self.assertEqual(REPORT["compact_image"](with_exif, "cwebp", None), with_exif)
        self.assertEqual(REPORT["png_orientation"](image), 1)

    def test_apk_and_source_stamps_use_actual_file_hashes(self):
        apk = self.root / "test.apk"
        apk.write_bytes(b"test package bytes")
        output = self.root / "stamped.html"
        subprocess.run([
            sys.executable, "-IB", str(ROOT / "scripts/android-parity-report.py"),
            "--android", str(self.roots["android"]), "--ios", str(self.roots["ios"]),
            "--apk", str(apk), "--output", str(output),
        ], check=True, capture_output=True)
        manifest = json.loads(re.search(r'id="manifest">(.*?)</script>', output.read_text()).group(1))
        hashes = manifest["hashes"]
        self.assertEqual(manifest["verification"], [])
        self.assertNotIn("Verification", hashes)
        self.assertEqual(hashes["APK"], hashlib.sha256(apk.read_bytes()).hexdigest())
        self.assertEqual(hashes["Matrix"], hashlib.sha256((DOCS / "ios-parity-matrix.md").read_bytes()).hexdigest())

    def test_verification_summary_round_trips_as_text_without_affecting_coverage(self):
        path = self.root / "verification.json"
        output = self.root / "review.html"
        entries = [
            {"title": "Build </script><script>problem()</script>", "status": "pass", "detail": "A & B"},
            {"title": "Checks", "status": "fail", "detail": '<img src="https://example.invalid/x">'},
            {"title": "Evidence", "status": "pending", "detail": "First line\nSecond line · 画面"},
        ]
        path.write_text(json.dumps(entries, ensure_ascii=False))
        subprocess.run([
            sys.executable, "-IB", str(ROOT / "scripts/android-parity-report.py"),
            "--android", str(self.roots["android"]), "--ios", str(self.roots["ios"]),
            "--verification", str(path), "--output", str(output),
        ], check=True, capture_output=True)
        html = output.read_text()
        manifest = json.loads(re.search(r'id="manifest">(.*?)</script>', html).group(1))
        self.assertEqual(manifest["verification"], entries)
        self.assertEqual(manifest["hashes"]["Verification"], hashlib.sha256(path.read_bytes()).hexdigest())
        self.assertNotIn(entries[0]["title"], html)
        self.assertNotIn("<img src=", html)
        self.assertNotIn("innerHTML", html)
        self.assertNotIn(str(self.root), html)
        for page in re.findall(r'id="rows-\d+">(.*?)</script>', html):
            self.assertEqual({entry["status"] for entry in json.loads(page)}, {"missing"})

    def test_verification_summary_rejects_malformed_input(self):
        path = self.root / "verification.json"
        read = REPORT["read_verification"]
        with self.assertRaisesRegex(ValueError, "local JSON file"):
            read(path)
        path.write_text("[]")
        self.assertEqual(read(path)[0], [])
        valid = dict(title="Check", detail="Observation", status="pending")
        for bad in [valid, None, [None], [{}], [dict(valid, title=" ")], [dict(valid, detail=1)],
                    [dict(valid, status=["pass"])], [dict(valid, status="verified")], [dict(valid, html="<p>")]]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                path.write_text(json.dumps(bad))
                read(path)

    def test_embedding_preserves_bytes_and_escapes_script_content(self):
        (self.roots["ios"] / "screens/agent-dark.png").write_bytes(png(10))
        (self.roots["ios"] / "screens/chief-dark.png").write_bytes(png(10))
        (self.roots["android"] / "videos/agent-dark.mp4").write_bytes(mp4_structure())
        rows, media = self.discover()
        output = self.root / "report.html"
        meta = {"build": "</script><script>problem()</script>"}
        report = {"rows": list(rows.values()), "meta": meta}
        REPORT["materialize"](DOCS / "report.html", output, report, media)
        html = output.read_text()
        self.assertNotIn(meta["build"], html)
        data = re.search(r'id="manifest">(.*?)</script>', html).group(1)
        manifest = json.loads(data)
        self.assertEqual(manifest["meta"], report["meta"])
        merged = [item for group in re.findall(r'id="rows-\d+">(.*?)</script>', html)
                  for item in json.loads(group)]
        self.assertEqual(merged, report["rows"])
        assets = re.findall(r'id="asset-([a-f0-9]+)-0">(.*?)</script>', html)
        self.assertEqual(len(assets), 2)
        for digest, payload in assets:
            self.assertEqual(base64.b64decode(payload, validate=True), media[digest].read_bytes())
        self.assertNotIn(str(self.root), html)
        if shutil.which("node"):
            script = html.split("<script>")[-1].split("</script>")[0]
            subprocess.run(["node", "--check"], input=script, text=True, check=True)


if __name__ == "__main__":
    unittest.main()
