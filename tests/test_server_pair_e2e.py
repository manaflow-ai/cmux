#!/usr/bin/env python3
"""scripts/cmux-next/server-pair-e2e.py reads the app's line and computes the check words as both ends do."""
import base64
import importlib.util
import os
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("server_pair_e2e", os.path.join(ROOT, "scripts/cmux-next/server-pair-e2e.py"))
e2e = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e2e)


def read(path):
    with open(os.path.join(ROOT, path)) as f:
        return f.read()


class ServerPairE2E(unittest.TestCase):
    def test_the_line_is_the_apps_with_two_words_more(self):
        source = read(e2e.LINE)
        line = e2e.shown_line(source, "--json")
        self.assertRegex(line, r'^\(d="\$\(mktemp -d\)" && curl -fsSL https://cmux\.com/tui/install-static/[0-9a-f]{64}\.sh -o ')
        self.assertTrue(line.endswith('; exit "$s") && ~/.cmux/bin/cmux server pair --json'), line)

    def test_the_iphones_line_is_the_macs_with_the_invite(self):
        mac = e2e.shown_line(read(e2e.LINE), "").removesuffix("server pair")
        self.assertEqual(e2e.phone_line(read(e2e.PHONE_LINE), "ABCDE-12345", "--json"), f"{mac}pair ABCDE-12345 --json")

    def test_a_line_that_ends_otherwise_is_refused(self):
        with self.assertRaises(e2e.Failed):
            e2e.shown_line(read(e2e.LINE).replace("cmux server pair\"", "cmux server up\""), "")

    def test_the_check_words_are_the_clients(self):
        # The golden of cmux-server-core/tests/pairing.rs, whose 32 bytes stand for a thumbprint's.
        raw = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
        thumbprint = base64.urlsafe_b64encode(raw).decode().rstrip("=")
        self.assertEqual(e2e.check_words(thumbprint, read(e2e.WORDS).split()), ["capable", "various", "jewel", "dress"])


if __name__ == "__main__":
    unittest.main()
