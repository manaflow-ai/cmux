"""A demo script types only fixture addresses, and the sign-in clip crops below its email field.

Regression: cmux-next iPhone What's New clips / Publish the iPhone clips was red on feat-cmux-next from
2026-12-10 (runs 48510828270 .. 48572073216). OnboardingDemoScript typed a teammate's real address
(a cmux.dev mailbox) into the email sheet, the 2026-12-06-iphone-sign-in-hands-off-smoothly clip
recorded it, and pr-media's privacy gate refused its frames as a personal email address. A refusal
uploads nothing, so 0 of 7 planned clips shipped on every tour.

The clip's `before` role replays the app at an older commit, which still types the old address, so
the spec's crop must also leave the email field out; the fixture address fixes every later recording.
"""
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRIVACY = ROOT / "scripts/ci/pr_media_privacy.py"
SIGN_IN_CLIP = ROOT / "release-notes/next/clips/2026-12-06-iphone-sign-in-hands-off-smoothly.json"
EMAIL = re.compile(r'"[A-Za-z0-9._%+-]+@([A-Za-z0-9.-]+\.[A-Za-z]{2,})"')
# The email sheet's field ends at 30% of the phone's height (2026-12-10 capture, 1044 px tall).
EMAIL_FIELD_BOTTOM = 0.30


def public_domains():
    match = re.search(r"PUBLIC_EMAIL_DOMAINS\s*=\s*\(([^)]*)\)", PRIVACY.read_text())
    return set(re.findall(r'"([^"]+)"', match.group(1)))


def demo_sources():
    """App code that drives a recorded demo: `*Demo*.swift` under a Sources folder."""
    for base in (ROOT / "cmux-next-ios", ROOT / "Packages"):
        for path in sorted(base.rglob("*Demo*.swift")):
            if "/Sources/" in path.as_posix():
                yield path


class DemoFixtureEmails(unittest.TestCase):
    def test_the_privacy_gate_lists_public_domains(self):
        self.assertIn("example.com", public_domains())

    def test_demo_scripts_type_only_fixture_addresses(self):
        allowed = public_domains()
        found = [f"{path.relative_to(ROOT)}: {match.group(0)}"
                 for path in demo_sources() for match in EMAIL.finditer(path.read_text())
                 if not any(match.group(1) == d or match.group(1).endswith("." + d) for d in allowed)]
        self.assertEqual(found, [], "demo scripts are recorded into public clips; type an example.com address")

    def test_sign_in_clip_crops_below_the_email_field(self):
        x, y, w, h = json.loads(SIGN_IN_CLIP.read_text())["crop"]
        self.assertGreater(y, EMAIL_FIELD_BOTTOM, "the before role still types the old address in that field")
        self.assertLessEqual(y + h, 1.0)


if __name__ == "__main__":
    unittest.main()
