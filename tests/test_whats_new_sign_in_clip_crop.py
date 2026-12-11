"""The iPhone sign-in What's New clip crops below the email field.

Regression: cmux-next iPhone What's New clips / Publish the iPhone clips was red on feat-cmux-next
(first red at d118a682de53, run 48737542043). The 2026-12-06-iphone-sign-in-hands-off-smoothly clip's
crop [0, 0.25, 1, 0.75] kept the onboarding email field in frame, and the demo types a real-looking
address there. pr-media's privacy gate refused clip-auto-{before,after}.webp.frames/0000.png as a
"personal email address"; a refusal uploads nothing, so the job exited 1 on every tour.

The `before` role replays the app at an older commit, so changing the typed address alone can never
clear that role: the crop has to leave the email field out.
"""
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIGN_IN_CLIP = ROOT / "release-notes/next/clips/2026-12-06-iphone-sign-in-hands-off-smoothly.json"
# On the 2026-12-11 fleet capture (1206x2622) the email field's text ends at about 30% of the height.
EMAIL_FIELD_BOTTOM = 0.30


class SignInClipCrop(unittest.TestCase):
    def test_crop_starts_below_the_email_field(self):
        x, y, w, h = json.loads(SIGN_IN_CLIP.read_text())["crop"]
        self.assertGreater(y, EMAIL_FIELD_BOTTOM, "the crop shows the email field, which the privacy gate refuses")
        self.assertLessEqual(y + h, 1.0)


if __name__ == "__main__":
    unittest.main()
