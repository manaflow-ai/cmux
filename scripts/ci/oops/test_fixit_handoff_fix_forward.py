#!/usr/bin/env python3
"""fix_forward opens the issue even when GitHub refuses to assign the culprit's author (an agent account)."""
from __future__ import annotations

import argparse
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import fixit_handoff as fh  # noqa: E402

AGENT_REFUSAL = (
    "gh api POST repos/o/r/issues: gh: Assigning agents is not supported with GitHub App installation tokens. "
    "Use a user token (personal access token or OAuth token) instead. (HTTP 403)"
)


class FakeApi:
    def __init__(self, refuse_assign: bool, other_error: str = "") -> None:
        self.refuse_assign = refuse_assign
        self.other_error = other_error
        self.posts: list[dict] = []

    def __call__(self, path: str, method: str = "GET", fields: dict | None = None):
        if method == "GET" and "/issues?" in path:
            return []
        if method == "GET" and "/pulls/" in path:
            return {"user": {"login": "some-agent"}}
        if method == "POST":
            self.posts.append(dict(fields or {}))
            if self.other_error:
                raise RuntimeError(self.other_error)
            if self.refuse_assign and "assignees" in (fields or {}):
                raise RuntimeError(AGENT_REFUSAL)
            return {"html_url": "https://example.invalid/issues/1"}
        raise AssertionError(f"unexpected call {method} {path}")


def args() -> argparse.Namespace:
    ns = argparse.Namespace(repo="o/r", branch="feat", check="cargo", culprit="abc", tip="def", reason="red", good="0", origin="")
    return ns


class FixForwardAssignee(unittest.TestCase):
    def run_ff(self, api: FakeApi) -> dict:
        try:
            return fh.fix_forward(args(), {}, "7", "abc1234", "subject", api=api)
        except AttributeError as error:  # namespace field the function reads that this test did not set
            self.fail(f"fix_forward needs another arg: {error}")

    def test_assignable_author_is_assigned(self) -> None:
        api = FakeApi(refuse_assign=False)
        out = self.run_ff(api)
        self.assertEqual(out["action"], "fix-forward")
        self.assertEqual(len(api.posts), 1)
        self.assertEqual(api.posts[0]["assignees"], ["some-agent"])

    def test_agent_refusal_retries_unassigned(self) -> None:
        api = FakeApi(refuse_assign=True)
        out = self.run_ff(api)
        self.assertEqual(out["action"], "fix-forward")
        self.assertEqual(out["url"], "https://example.invalid/issues/1")
        self.assertEqual(len(api.posts), 2)
        self.assertNotIn("assignees", api.posts[1])
        self.assertIn("`some-agent`", api.posts[1]["body"])
        self.assertNotIn("@some-agent", api.posts[1]["body"])

    def test_unrelated_error_still_raises(self) -> None:
        api = FakeApi(refuse_assign=False, other_error="gh api POST repos/o/r/issues: HTTP 500")
        with self.assertRaises(RuntimeError):
            self.run_ff(api)
        self.assertEqual(len(api.posts), 1)


if __name__ == "__main__":
    unittest.main()
