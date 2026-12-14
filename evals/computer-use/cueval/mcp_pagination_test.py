# SPDX-License-Identifier: MIT
"""Synthetic MCP catalog pages, without a live bridge or unbounded waits."""
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, call

if __package__:
    from . import mcp
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import mcp


def client_for(*pages):
    client = mcp.McpClient.__new__(mcp.McpClient)
    client.tools = [{"name": "previous"}]
    client.request = Mock(side_effect=pages)
    return client


class PaginationTests(unittest.TestCase):
    def test_finite_catalog_preserves_order_and_request_cursors(self):
        client = client_for(
            {"tools": [{"name": "first"}], "nextCursor": "page-2"},
            {"tools": [{"name": "second"}], "nextCursor": "page-3"},
            {"tools": [{"name": "third"}]},
        )
        expected = [{"name": name} for name in ("first", "second", "third")]
        self.assertEqual(client.list_tools(), expected)
        self.assertEqual(client.tools, expected)
        self.assertEqual(client.request.call_args_list, [
            call("tools/list", {}),
            call("tools/list", {"cursor": "page-2"}),
            call("tools/list", {"cursor": "page-3"}),
        ])

    def test_terminal_cursor_compatibility(self):
        for page in ({"tools": []}, {"tools": [], "nextCursor": None},
                     {"tools": [], "nextCursor": ""}):
            with self.subTest(page=page):
                client = client_for(page)
                self.assertEqual(client.list_tools(), [])
                self.assertEqual(client.tools, [])
                client.request.assert_called_once_with("tools/list", {})

    def test_repeated_cursor_fails_without_publishing_partial_catalog(self):
        client = client_for(
            {"tools": [{"name": "first"}], "nextCursor": "again"},
            {"tools": [{"name": "second"}], "nextCursor": "again"},
        )
        with self.assertRaisesRegex(mcp.McpError, "repeated pagination cursor"):
            client.list_tools()
        self.assertEqual(client.request.call_count, 2)
        self.assertEqual(client.tools, [{"name": "previous"}])

    def test_longer_cycle_fails_before_revisiting_a_page(self):
        client = client_for(
            {"tools": [], "nextCursor": "a"},
            {"tools": [], "nextCursor": "b"},
            {"tools": [], "nextCursor": "a"},
        )
        with self.assertRaisesRegex(mcp.McpError, "repeated pagination cursor"):
            client.list_tools()
        self.assertEqual(client.request.call_count, 3)

    def test_invalid_cursor_fails_even_when_falsy(self):
        for cursor in (False, 0, 7, [], {}):
            with self.subTest(cursor=cursor):
                client = client_for({"tools": [], "nextCursor": cursor})
                with self.assertRaisesRegex(mcp.McpError, "invalid pagination cursor"):
                    client.list_tools()
                client.request.assert_called_once_with("tools/list", {})
                self.assertEqual(client.tools, [{"name": "previous"}])


if __name__ == "__main__":
    unittest.main()
