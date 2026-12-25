# SPDX-License-Identifier: MIT
"""Image measurements must survive stream redaction without retaining pixels."""
import base64
import json
import struct
import sys
import unittest
from pathlib import Path

if __package__:
    from .metrics import describe_images, strip_images
else:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from cueval.metrics import describe_images, strip_images


def image_data(width=800, height=600, padding=0):
    header = b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sII", 13, b"IHDR", width, height)
    return base64.b64encode(header + b"\x00" * padding).decode("ascii")


class ImageLogTests(unittest.TestCase):
    def round_trip(self, block):
        line = json.dumps({"type": "user", "message": {"content": [block]}})
        logged = strip_images(line)
        result = json.loads(logged)["message"]["content"][0]
        self.assertEqual(describe_images([result]), describe_images([block]))
        self.assertEqual(strip_images(logged), logged)
        return logged, result

    def test_short_claude_image_is_redacted(self):
        data = image_data()
        logged, result = self.round_trip({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": data}})
        self.assertNotIn(data, logged)
        self.assertEqual(result["source"]["data"], f"<{len(data)} base64 bytes; 800x600>")

    def test_long_codex_image_preserves_dimensions_and_bytes(self):
        data = image_data(1280, 720, 4096)
        logged, result = self.round_trip({"type": "image", "mimeType": "image/png", "data": data})
        self.assertNotIn(data, logged)
        self.assertEqual(result["data"], f"<{len(data)} base64 bytes; 1280x720>")

    def test_legacy_placeholder_retains_length_without_inventing_dimensions(self):
        block = {"type": "image", "mimeType": "image/png", "data": "<123456 base64 bytes>"}
        measured = describe_images([block])[0]
        self.assertEqual((measured["b64_bytes"], measured["w"], measured["h"], measured["est_tokens"]),
                         (123456, None, None, None))
        logged, result = self.round_trip(block)
        self.assertEqual(result["data"], block["data"])

    def test_unknown_header_retains_length(self):
        data = base64.b64encode(b"synthetic unknown image encoding").decode("ascii")
        logged, result = self.round_trip({"type": "image", "mimeType": "image/unknown", "data": data})
        self.assertNotIn(data, logged)
        self.assertEqual(result["data"], f"<{len(data)} base64 bytes>")
        self.assertIsNone(describe_images([result])[0]["est_tokens"])

    def test_multiple_nested_images_and_nonimage_data(self):
        a, b = image_data(300, 200), image_data(20, 10)
        event = {"content": [{"type": "image", "data": a},
                             {"type": "text", "data": "ordinary diagnostic"},
                             {"more": [{"type": "image", "source": {"data": b}}]}]}
        logged = strip_images(json.dumps(event))
        self.assertNotIn(a, logged)
        self.assertNotIn(b, logged)
        self.assertEqual(json.loads(logged)["content"][1], event["content"][1])

    def test_nonimage_events_are_unchanged(self):
        line = '{ "type": "text", "data": "ordinary diagnostic" }'
        self.assertEqual(strip_images(line), line)


if __name__ == "__main__":
    unittest.main()
