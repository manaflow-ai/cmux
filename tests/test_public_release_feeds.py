"""Synthetic R2 CAS and public release readbacks. Never connect to a live service."""
import hashlib
import io
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import public_release_feeds as p  # noqa: E402


def feed(*arches, build=117):
    items = "".join(f'<item><sparkle:version>{build}</sparkle:version>'
                    f'<enclosure url="{p.RELEASES}download/v2.0.0/cmux-macos{arch}.dmg" length="72"/>'
                    '</item>' for arch in arches)
    return f'<rss xmlns:sparkle="{p.SPARKLE[1:-1]}"><channel>{items}</channel></rss>'.encode()


def response(data, status=200, **headers):
    stream = io.BytesIO(data)
    stream.headers, stream.status = headers, status
    return stream


class PublicReleaseFeeds(unittest.TestCase):
    def setUp(self):
        self.candidate = dict(zip(p.NAMES, (feed("-arm64"), feed("-x86_64"), feed("", "-arm64", "-x86_64"))))
        self.origin = dict.fromkeys(p.NAMES, feed("", build=113))
        self.expected = {k: hashlib.sha256(v).hexdigest() for k, v in self.origin.items()}
        self.github = self.candidate.copy()
        self.writes = []
        self.downloads = []
        self.race = self.stale = self.bad_size = False
        self.endpoint = "https://" + "a"*32 + ".r2.cloudflarestorage.com"
        for context in (patch.dict(os.environ, dict(R2_ENDPOINT=self.endpoint, AWS_ACCESS_KEY_ID="fixture",
                                                    AWS_SECRET_ACCESS_KEY="fixture"), clear=True),
                        patch.object(p.uploader, "_open_signed_request", self.signed),
                        patch.object(p.urllib.request, "urlopen", self.public)):
            context.start()
            self.addCleanup(context.stop)

    def signed(self, request, timeout):
        name = request.full_url.rsplit("/", 1)[1]
        self.assertEqual(request.full_url, self.endpoint + "/cmux-binaries/stable/" + name)
        if request.get_method() == "GET":
            return response(self.origin[name], ETag='"old"')
        self.assertEqual(request.get_method(), "PUT")
        self.assertEqual(request.get_header("If-match"), '"old"')
        self.assertIn("if-match", request.get_header("Authorization"))
        if self.race and name == p.NAMES[1]:
            raise RuntimeError("412")
        self.origin[name] = request.data
        self.writes.append(name)
        return response(b"")

    def public(self, request, timeout):
        url = request.full_url
        name = url.rsplit("/", 1)[1]
        if url.startswith(p.LATEST):
            return response(self.github[name])
        if url.startswith(p.PUBLIC):
            return response(b"stale" if self.stale else self.origin[name])
        self.assertTrue(url.startswith(p.RELEASES + "download/v2.0.0/"))
        self.assertEqual(request.get_header("Range"), "bytes=0-0")
        self.downloads.append(name)
        return response(b"x", 206, **{"Content-Range": "bytes 0-0/72" if not self.bad_size else "bytes 0-0/73"})

    def run_phase(self, action):
        return action(self.candidate, self.expected, "v2.0.0", "117")

    def test_read_only_preflight_then_only_metadata_and_reuse(self):
        self.github = self.origin.copy()
        self.run_phase(p.preflight)
        self.assertEqual((self.writes, self.downloads), ([], []))
        self.github = self.candidate.copy()
        self.assertEqual(self.run_phase(p.publish)["feeds_written"], 3)
        self.assertEqual(self.writes, list(p.NAMES))
        self.assertCountEqual(self.downloads, ["cmux-macos.dmg", "cmux-macos-arm64.dmg", "cmux-macos-x86_64.dmg"])
        self.expected = {}
        self.run_phase(p.preflight)
        self.assertEqual(self.run_phase(p.publish)["feeds_written"], 0)

    def test_refuse_split_and_use_the_universal_download_once(self):
        self.candidate["appcast.xml"] = feed("-arm64", "-x86_64")
        self.github = self.candidate.copy()
        with self.assertRaisesRegex(ValueError, "universal"):
            self.run_phase(p.publish)
        self.assertEqual((self.downloads, self.writes), ([], []))
        self.origin = dict.fromkeys(p.NAMES, feed("", build=113))
        self.candidate = self.github = dict.fromkeys(p.NAMES, feed(""))
        self.run_phase(p.publish)
        self.assertEqual(self.downloads, ["cmux-macos.dmg"])

    def test_lost_cas_then_retry_only_missing_feeds(self):
        self.race = True
        with self.assertRaisesRegex(RuntimeError, "412"):
            self.run_phase(p.publish)
        self.assertEqual(self.writes, [p.NAMES[0]])
        self.race = False
        self.assertEqual(self.run_phase(p.publish)["feeds_written"], 2)
        self.assertEqual(self.writes, list(p.NAMES))

    def test_refuse_changed_live_bytes_wrong_tag_or_missing_compatibility_feed(self):
        for candidate, expected in (
            (self.candidate, {}),
            (self.candidate, {**self.expected, "appcast.xml": "0"*64}),
            ({"appcast-arm64.xml": feed("-arm64")}, self.expected),
            ({**self.candidate, "appcast.xml": feed("").replace(b"v2.0.0", b"rc")}, self.expected),
            ({**self.candidate, "appcast.xml": feed("", build=118)}, self.expected),
        ):
            with self.assertRaises(ValueError):
                p.preflight(candidate, expected, "v2.0.0", "117")
        self.github["appcast.xml"] = feed("", build=118)
        with self.assertRaisesRegex(ValueError, "not newer"):
            self.run_phase(p.preflight)
        self.github = self.candidate.copy()
        self.origin["appcast.xml"] = feed("", build=119)
        self.expected["appcast.xml"] = hashlib.sha256(self.origin["appcast.xml"]).hexdigest()
        with self.assertRaisesRegex(ValueError, "not newer"):
            self.run_phase(p.publish)
        self.assertEqual(self.writes, [])

    def test_public_readback_is_required(self):
        self.bad_size = True
        with self.assertRaisesRegex(ValueError, "size"):
            self.run_phase(p.publish)
        self.assertEqual(self.writes, [])
        self.bad_size, self.stale = False, True
        with self.assertRaisesRegex(ValueError, "wrong public feed"):
            self.run_phase(p.publish)


if __name__ == "__main__":
    unittest.main()
