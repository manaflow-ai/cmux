import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-tui-artifacts.yml"


class RcNeverDefersToSameShaOwner(unittest.TestCase):
    def test_same_sha_election_skips_rc_refs(self):
        text = WF.read_text()
        start = text.index("RC_NO_SAME_SHA_OWNER")
        block = text[start:text.index("same_sha_json=", start)]
        self.assertIn('"$REF" != refs/heads/rc/*', block)
        self.assertIn('"$REF" != refs/heads/rc-dry/*', block)

    def test_rc_build_owns_key_even_when_tree_published(self):
        text = WF.read_text()
        self.assertRegex(text, r'rc_build=true')
        self.assertRegex(text, r'\[\[ "\$rc_build" == true \]\] \|\| ! \[\[ "\$tree_ready" == true')

    def test_cmux_bot_tokens_use_client_id(self):
        self.assertNotIn("app-id: ${{ vars.CMUX_BOT_APP_ID }}", WF.read_text())


if __name__ == "__main__":
    unittest.main()
