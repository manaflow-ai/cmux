# SPDX-License-Identifier: MIT
import io
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, mock_open, patch

if __package__:
    from . import mcp
else:  # Changed test files CI invokes this file directly.
    import mcp


class CleanupTests(unittest.TestCase):
    def cleanup(self, client):
        # Also reap the child and close pipes on the historical version.
        if client.proc.poll() is None:
            client.proc.kill()
        client.proc.wait(timeout=5)
        client._reader.join(timeout=5)
        for stream in (client.proc.stdin, client.proc.stdout):
            if stream is not None:
                stream.close()

    def test_matrix_releases_all_clients_and_pipes(self):
        for count in (1, 2, 4, 8, 16, 32):
            with self.subTest(sessions=count):
                clients = []
                for _ in range(count):
                    client = mcp.McpClient.__new__(mcp.McpClient)
                    client.proc = SimpleNamespace(stdin=io.BytesIO(), stdout=io.BytesIO(),
                                                  wait=Mock(return_value=0), kill=Mock())
                    client._reader = Mock()
                    client._reader.is_alive.return_value = False
                    client._stderr = io.BytesIO()
                    clients.append(client)
                for client in clients:
                    client.close()
                    self.assertTrue(client.proc.stdin.closed)
                    self.assertTrue(client.proc.stdout.closed)
                    self.assertTrue(client._stderr.closed)
                    client._reader.join.assert_called_once()
                    client.proc.kill.assert_not_called()
                    client.close()  # repeated cleanup is harmless

    def test_normal_child_releases_real_pipes(self):
        client = mcp.McpClient([sys.executable, "-c", "import sys; sys.stdin.buffer.read()"])
        self.addCleanup(self.cleanup, client)
        client.close()
        self.assertEqual(client.proc.returncode, 0)
        self.assertFalse(client._reader.is_alive())
        self.assertTrue(client.proc.stdout.closed)

    def test_stubborn_child_is_reaped_before_close_returns(self):
        client = mcp.McpClient([sys.executable, "-c", "import time; time.sleep(60)"])
        self.addCleanup(self.cleanup, client)
        with patch.object(mcp, "CLOSE_TIMEOUT", 0.5, create=True):
            client.close()
        self.assertIsNotNone(client.proc.returncode)
        self.assertFalse(client._reader.is_alive())
        self.assertTrue(client.proc.stdout.closed)

    def test_failed_spawn_releases_stderr_file(self):
        with patch.object(mcp, "open", mock_open(), create=True) as opened:
            with patch.object(mcp.subprocess, "Popen", side_effect=OSError("synthetic spawn failure")):
                with self.assertRaises(OSError):
                    mcp.McpClient([sys.executable], stderr_path="fixture.stderr")
            opened.return_value.close.assert_called_once()

    def test_retained_response_pipe_fails_bounded_cleanup(self):
        client = mcp.McpClient.__new__(mcp.McpClient)
        client.proc = SimpleNamespace(stdin=io.BytesIO(), stdout=io.BytesIO(),
                                      wait=Mock(return_value=0), kill=Mock())
        client._reader = Mock()
        client._reader.is_alive.return_value = True
        client._stderr = io.BytesIO()
        with self.assertRaises(mcp.McpError):
            client.close()
        self.assertTrue(client._stderr.closed)
        self.assertFalse(client.proc.stdout.closed)
        client.proc.kill.assert_not_called()
        client._reader.join.assert_called_once()


if __name__ == "__main__":
    unittest.main()
