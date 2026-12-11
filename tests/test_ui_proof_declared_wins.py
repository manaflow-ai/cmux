"""A declared no visual change at a head is not overwritten by the router's pending (cmux#80531, 2026-12-11).

cmux/ui-proof at 334fde8736ab read success 23:41:08Z "Declared no visual change", pending 23:41:44Z "Visual change
(app): waiting for a look" (the route's post), success 23:42:10Z (the gate's repost). land-judge read the pending.
"""

from __future__ import annotations

import contextlib
import io
import pathlib
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_proof_verdict as v  # noqa: E402

SHA = "334fde8736ab8e58fc0f0eec4ef3ee27d545d7d7"
PENDING = "Visual change (app): waiting for a look at this head (cmux-ci hot-verify N --look --record)"
ENV = {"TOKENS": "t1", "REPO": "o/r", "SHA": SHA}


def run_status(current: dict | None, state: str = "pending", desc: str = PENDING):
    posts = []
    with mock.patch.dict("os.environ", ENV), \
            mock.patch.object(v, "current_status", return_value=current), \
            mock.patch.object(v, "post_status", side_effect=lambda *a, **k: posts.append(a) or True), \
            contextlib.redirect_stdout(io.StringIO()):
        rc = v.main(["status", state, desc])
    return rc, posts


class DeclaredWins(unittest.TestCase):
    def test_pending_does_not_overwrite_declared_success(self):
        rc, posts = run_status({"state": "success", "description": "Declared no visual change: copy only"})
        self.assertEqual((rc, posts), (0, []))

    def test_pending_posts_over_other_states(self):
        for cur in (None, {"state": "pending", "description": PENDING},
                    {"state": "success", "description": "Touches nothing a user sees"},
                    {"state": "failure", "description": "UI proof at this head failed: x"}):
            _, posts = run_status(cur)
            self.assertEqual(len(posts), 1, cur)

    def test_success_is_always_posted(self):
        _, posts = run_status({"state": "success", "description": "Declared no visual change: a"}, "success", "ok")
        self.assertEqual(len(posts), 1)

    def test_unread_status_posts_pending(self):
        with mock.patch.dict("os.environ", ENV), \
                mock.patch.object(v, "current_status", side_effect=OSError("x")), \
                mock.patch.object(v, "post_status", return_value=True) as post, \
                contextlib.redirect_stdout(io.StringIO()):
            v.main(["status", "pending", PENDING])
        post.assert_called_once()


if __name__ == "__main__":
    unittest.main()
