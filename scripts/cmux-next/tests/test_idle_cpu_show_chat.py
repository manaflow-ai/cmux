#!/usr/bin/env python3
"""idle_cpu.py --show-chat: before the idle, the bench brings a chat made by --chats to the front, so every run is
measured with an agent page shown and its prompt focused. Without it a fresh launch ended on whichever page it
restored: on cmux36 3 of 6 runs ended with an agent page shown (its GPU process woke 62.8 times a second), and on
cmux23 0 of 20, so an A/B of what a shown page costs could not be made.
Run: python3 -I scripts/cmux-next/tests/test_idle_cpu_show_chat.py (not a CI job)."""
import ctypes, os, sys, unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
if sys.platform == "darwin":
    import idle_cpu  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import idle_cpu  # noqa: E402


class ShowChat(unittest.TestCase):
    def test_it_brings_the_chat_to_the_front(self):
        client = mock.MagicMock()
        client.action.return_value = {"ok": True}
        self.assertEqual(idle_cpu.show_chat_page(client, "ws-1", settle_s=0), {"workspace": "ws-1"})
        client.action.assert_called_once_with("goToWorkspace", workspace="ws-1")

    def test_a_refusal_or_no_chat_is_reported(self):
        client = mock.MagicMock()
        client.action.return_value = {"error": "no such workspace"}
        self.assertIn("error", idle_cpu.show_chat_page(client, "ws-1", settle_s=0))
        self.assertIn("error", idle_cpu.show_chat_page(client, None, settle_s=0))

    def test_it_needs_a_chat(self):
        self.assertTrue(idle_cpu.parse_args(["--app", "/x.app", "--chats", "1", "--show-chat"]).show_chat)
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            idle_cpu.check_args(idle_cpu.parse_args(["--app", "/x.app", "--show-chat"]))


if __name__ == "__main__":
    unittest.main()
