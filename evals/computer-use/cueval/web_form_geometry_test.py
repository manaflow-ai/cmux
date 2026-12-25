import argparse
import os
import re
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "fixtures"))
import web_app  # noqa: E402

from cueval import tooltier  # noqa: E402


class WebFormGeometryTest(unittest.TestCase):
    """The tool and multi-agent tiers aim clicks with the form's window and widget frames (Ctx.point,
    Ctx.ensure_frame). On macOS the form is web_app.py's page, which must post them as fixture_app.py does."""

    def test_the_web_form_posts_the_window_and_every_widget_the_tiers_aim_at(self):
        page = web_app.page(argparse.Namespace(mode="form", title="", code="1234"))
        self.assertIn("post({window:", page)
        posted = set(re.findall(r"\['([a-z]+)','[a-z]+'\]", page))
        src = open(tooltier.__file__).read()
        aimed = set(re.findall(r'c\.point\("form", "([a-z]+)"', src))
        self.assertTrue(aimed)
        self.assertLessEqual(aimed, posted)


if __name__ == "__main__":
    unittest.main()
