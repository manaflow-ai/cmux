# SPDX-License-Identifier: MIT
"""Synthetic response streams for the eval client's readiness probes."""
import io
import queue
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

if __package__:
    from . import mcp
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import mcp


class BrokenStream:
    def __iter__(self):
        yield b'{"id": 1, "result": {"ready": true}}\n'
        raise OSError("fixture read error")


def client_for(stream):
    client = mcp.McpClient.__new__(mcp.McpClient)
    client.proc = SimpleNamespace(stdout=stream, poll=lambda: None)
    client._responses = queue.Queue()
    client._next_id = 1
    client._send = Mock()
    client._terminal_error = None
    return client


class ReaderTests(unittest.TestCase):
    def test_noisy_stdout_preserves_following_response(self):
        for noise in (b'null', b'17', b'true', b'["id", "result"]',
                      b'"id result"', b'\xff', b'ordinary log'):
            with self.subTest(noise=noise):
                client = client_for(io.BytesIO(noise + b'\n{"id": 1, "result": 42}\n'))
                client._read()
                self.assertEqual(client.request("status", timeout=0.1), 42)
                with self.assertRaisesRegex(mcp.McpError, "server exited"):
                    client.request("status", timeout=0.1)

    def test_boolean_id_cannot_answer_integer_request(self):
        for bogus in (b'{"id": true, "result": "unrelated"}',
                      b'{"id": true, "error": {"code": -32603}}'):
            with self.subTest(bogus=bogus):
                client = client_for(io.BytesIO(bogus + b'\n{"id": 1, "result": 42}\n'))
                client._read()
                self.assertEqual(client.request("status", timeout=0.1), 42)

    def test_boolean_only_response_does_not_report_success(self):
        client = client_for(io.BytesIO(b'{"id": true, "result": {"ready": true}}\n'))
        client._read()
        with self.assertRaisesRegex(mcp.McpError, "server exited"):
            client.request("status", timeout=0.1)

    def test_read_error_preserves_response_and_reports_terminal_failure(self):
        client = client_for(BrokenStream())
        client._read()
        self.assertEqual(client.request("status", timeout=0.1), {"ready": True})
        with self.assertRaisesRegex(mcp.McpError, "response reader failed.*OSError"):
            client.request("status", timeout=0.1)

    def test_terminal_failure_remains_available_to_later_requests(self):
        for stream, diagnostic in ((io.BytesIO(), "server exited"),
                                   (BrokenStream(), "response reader failed.*OSError")):
            with self.subTest(diagnostic=diagnostic):
                client = client_for(stream)
                client._read()
                if isinstance(stream, BrokenStream):
                    self.assertEqual(client.request("status", timeout=0.1), {"ready": True})
                with self.assertRaisesRegex(mcp.McpError, diagnostic):
                    client.request("status", timeout=0.1)
                sent = client._send.call_count
                for _ in range(3):
                    with self.assertRaisesRegex(mcp.McpError, diagnostic):
                        client.request("status", timeout=0.1)
                self.assertEqual(client._send.call_count, sent)

    def test_normal_eof_remains_distinct_from_reader_failure(self):
        client = client_for(io.BytesIO())
        client._read()
        with self.assertRaisesRegex(mcp.McpError, "server exited"):
            client.request("status", timeout=0.1)


if __name__ == "__main__":
    unittest.main()
