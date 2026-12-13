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


owner_spellings, hosts_by_owner = load("owner_spellings", "hosts_by_owner")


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


class HostsByOwner(unittest.TestCase):
    # Rows from step 421741d6's exit tree: the holder carries the owner but no `--bootstrap-stdio`.
    LISTING = "\n".join([
        "43160 43154 /x/cmux DEV rshift.app/Contents/Resources/bin/cmux-tui daemon",
        "44050 43160 cmux-holder --socket /tmp/cmux-hd-502/ceb0fecb1d3c1d5d.sock "
        "--owner com.cmuxterm.app.debug.rshift:rshift@43160",
        "44051 43160 cmux-tui __terminal-host --bootstrap-stdio --owner cmux_DEV_rshift:rshift@43160",
        "44064 44050 -zsh",
        "50000 1 cmux-holder --socket /tmp/other.sock --owner com.cmuxterm.app.nightly:n@1",
    ])

    def test_the_holder_and_the_host_are_counted(self):
        owners = owner_spellings("com.cmuxterm.app.debug.rshift", OwnerSpellings.BUNDLE)
        self.assertEqual(hosts_by_owner(self.LISTING, owners),
                         {"--owner com.cmuxterm.app.debug.rshift:": [44050], "--owner cmux_DEV_rshift:": [44051]})


if __name__ == "__main__":
    unittest.main()
