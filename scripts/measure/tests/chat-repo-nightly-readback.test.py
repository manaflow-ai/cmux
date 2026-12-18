#!/usr/bin/env python3
"""Guard the chat-repo NIGHTLY readback's isolated credential root.

Run 50191162078 staged an access token successfully, then the copy's bundled CLI answered
``chat_target.signed_out`` because the launcher and CLI did not share the token store root.
"""
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "chat-repo-nightly-readback.sh"


class ChatRepoReadbackSetup(unittest.TestCase):
    def test_copy_and_cli_share_an_isolated_state_root(self):
        script = SCRIPT.read_text()
        self.assertIn('CMUX_NEXT_STATE_ROOT="$CMUX_SIDE_ROOT/state"', script)
        self.assertIn('mkdir -m 700 "$CMUX_NEXT_STATE_ROOT"', script)
        self.assertIn('--bundle-env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT"', script)
        self.assertIn('launch "$name" --env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT"', script)


if __name__ == "__main__":
    unittest.main()
