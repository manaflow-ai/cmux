#!/usr/bin/env python3
"""restore-journey's exit-tree helpers: a terminal host is counted under either owner spelling it may carry
(host_session.rs `host_owner_args`: the daemon's CMUX_BUNDLE_ID, else its `.app` name), so a quit row does not read
"hosts 0 -> 0" for a build whose hosts it never matched (ask-f9684bc5a1)."""

import ast, os, unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "restore-journey.py")


def load(*names):
    """The named top-level functions of restore-journey.py, without running the script (it parses its options and
    talks to an app at import)."""
    tree = ast.parse(open(SCRIPT).read())
    body = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
    scope = {"os": os}
    exec(compile(ast.Module(body=body, type_ignores=[]), SCRIPT, "exec"), scope)
    return [scope[name] for name in names]


(owner_spellings,) = load("owner_spellings")


class OwnerSpellings(unittest.TestCase):
    BUNDLE = "/Library/Application Support/w/Debug/cmux DEV rshift.app"

    def test_both_spellings(self):
        self.assertEqual(owner_spellings("com.cmuxterm.app.debug.rshift", self.BUNDLE),
                         ["--owner com.cmuxterm.app.debug.rshift:", "--owner cmux_DEV_rshift:"])

    def test_a_host_named_by_its_bundle_is_matched(self):
        # The daemon had no CMUX_BUNDLE_ID (bench_launch drops it from the app's environment): its host's argv.
        host = "cmux-tui __terminal-host --bootstrap-stdio --owner cmux_DEV_rshift:rshift@51760"
        self.assertTrue(any(owner in host for owner in owner_spellings("com.cmuxterm.app.debug.rshift", self.BUNDLE)))

    def test_no_bundle_id(self):
        self.assertEqual(owner_spellings(None, self.BUNDLE + "/"), ["--owner cmux_DEV_rshift:"])
        self.assertEqual(owner_spellings(None, None), [])


if __name__ == "__main__":
    unittest.main()
