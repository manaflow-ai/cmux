#!/usr/bin/env python3
"""protocol_skew_check.py over a scratch repository: each skew it must fail, and what it must let through.

python3 -m unittest tests/test_ci_protocol_skew_check.py
"""
from __future__ import annotations

import base64
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/protocol_skew_check.py"
sys.path.insert(0, str(SCRIPT.parent))
import protocol_skew_check as skew  # noqa: E402

BASE_POLICY = {
    "initialize": "initialize",
    "requests": ["_acpmux/attach", "_acpmux/old_thing", "session/new"],
    "notifications": ["session/cancel"],
    "known_params": {
        "initialize": {"params": ["protocolVersion"], "acpmux": ["clientName"]},
        "_acpmux/attach": {"params": ["sessionId"], "acpmux": []},
    },
}
PAGE = "webviews/src/agent-session/acpmux/client.ts"
STRIP = "pub fn stripping_unknown_params() {}\n"


class Repo:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True,
                              text=True).stdout.strip()

    def write(self, path: str, text: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commit(self, files: dict[str, str]) -> str:
        for path, text in files.items():
            self.write(path, text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "c", "--allow-empty")
        return self.git("rev-parse", "HEAD")


def policy(**changes) -> str:
    p = json.loads(json.dumps(BASE_POLICY))
    p.update(changes)
    return json.dumps(p)


class SkewTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))
        self.cwd = os.getcwd()
        os.chdir(self.tmp.name)

    def tearDown(self) -> None:
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def base(self, strips: bool, page: str = 'send("_acpmux/attach")') -> str:
        return self.repo.commit({skew.POLICY: policy(), skew.PARAMS_RS: STRIP if strips else "\n", PAGE: page})

    def run_gate(self, base: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(["--base", base, "--nightly-feed", "", "--stable-feed", ""])
        return code, out.getvalue()

    def test_a_new_initialize_key_fails_against_a_relay_that_refuses_unknown_keys(self) -> None:
        # cmux#46563: the page sent initialize _meta.acpmux.peerRowBatches; the NIGHTLY's relay refused it.
        base = self.base(strips=False)
        known = dict(BASE_POLICY["known_params"])
        known["initialize"] = {"params": ["protocolVersion"], "acpmux": ["clientName", "peerRowBatches"]}
        self.repo.commit({skew.POLICY: policy(known_params=known)})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("initialize gains _meta.acpmux.peerRowBatches", out)

    def test_the_same_key_passes_once_the_old_relay_drops_unknown_keys(self) -> None:
        base = self.base(strips=True)
        known = dict(BASE_POLICY["known_params"])
        known["initialize"] = {"params": ["protocolVersion"], "acpmux": ["clientName", "peerRowBatches"]}
        self.repo.commit({skew.POLICY: policy(known_params=known)})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_new_key_off_the_open_path_only_warns(self) -> None:
        base = self.base(strips=False)
        known = dict(BASE_POLICY["known_params"])
        known["_acpmux/old_thing"] = {"params": ["fresh"], "acpmux": []}
        self.repo.commit({skew.POLICY: policy(known_params=known)})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::", out)

    def test_a_new_open_path_method_the_page_sends_fails(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({skew.POLICY: policy(requests=BASE_POLICY["requests"] + ["session/resume"]),
                          PAGE: 'send("_acpmux/attach"); send("session/resume")'})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("session/resume", out)

    def test_a_new_method_off_the_open_path_only_warns(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({skew.POLICY: policy(requests=BASE_POLICY["requests"] + ["_acpmux/turn_shots"]),
                          PAGE: 'send("_acpmux/attach"); send("_acpmux/turn_shots")'})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)
        self.assertIn("_acpmux/turn_shots", out)

    def test_dropping_a_method_the_old_page_sends_fails(self) -> None:
        base = self.base(strips=True, page='send("_acpmux/attach"); send("_acpmux/old_thing")')
        self.repo.commit({skew.POLICY: policy(requests=["_acpmux/attach", "session/new"]),
                          PAGE: 'send("_acpmux/attach")'})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("_acpmux/old_thing, which this relay no longer allows", out)

    def test_a_new_strict_decoder_fails_unless_it_says_why(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/wire.rs": "#[serde(deny_unknown_fields)]\nstruct A;\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("cmux-tui/crates/x/src/wire.rs:1", out)

        base = self.repo.git("rev-parse", "HEAD")
        self.repo.commit({"cmux-tui/crates/x/src/token.rs":
                          "// skew: strict a signed token: an unknown field is a forgery\n"
                          "#[serde(deny_unknown_fields)]\nstruct T;\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_test_file_naming_a_strict_decoder_passes(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/tests/readers.rs":
                          'const S: &str = "#[serde(deny_unknown_fields)]";\n',
                          "cmux-tui/crates/x/src/wire_tests.rs": "#[serde(deny_unknown_fields)]\nstruct A;\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_comment_naming_a_strict_decoder_passes(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/hello.rs":
                          "//! both sides decode with\n//! `deny_unknown_fields`, so the hello stays fixed\n"
                          "/// a peer's `.strict()` schema\nstruct H;\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_resource_operation_newly_refusing_extra_params_fails(self) -> None:
        self.repo.commit({skew.RESOURCE_SPEC: '{"a": {"params": {"extra": false}}}'})
        base = self.base(strips=True)
        self.repo.commit({skew.RESOURCE_SPEC: '{"a": {"params": {"extra": false, "unknown_params": "refuse"}}}'})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn('"unknown_params": "refuse"', out)

    def test_a_new_operation_born_strict_passes(self) -> None:
        self.repo.commit({skew.RESOURCE_SPEC: '{"a": {"params": {"unknown_params": "refuse"}}}'})
        base = self.base(strips=True)
        self.repo.commit({skew.RESOURCE_SPEC: '{"a": {"params": {"unknown_params": "refuse"}}, '
                          '"b": {"params": {"unknown_params": "refuse"}}}'})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_skew_the_base_already_has_against_an_old_build_only_warns(self) -> None:
        old = self.base(strips=False)
        known = json.loads(policy())["known_params"]
        known["_acpmux/attach"]["params"].append("attending")
        base = self.repo.commit({skew.POLICY: policy(known_params=known)})
        self.repo.commit({"README.md": "x"})
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(["--base", base, "--old", old, "--nightly-feed", ""])
        self.assertEqual(code, 0, out.getvalue())
        self.assertIn("gains attending, and that relay refuses keys it does not know (already on the base)",
                      out.getvalue())

    def test_a_new_protocol_equality_gate_fails_anywhere(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/hello.rs": "if hello.version != PROTOCOL_VERSION { refuse() }\n",
                          "workers/presence/src/plane.ts": "if (value.v !== CONTROL_PROTOCOL_VERSION) return false\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("cmux-tui/crates/x/src/hello.rs:1", out)
        self.assertIn("workers/presence/src/plane.ts:1", out)
        self.assertIn("RFD 0246 rule 2", out)

    def test_a_range_a_same_build_peer_and_a_test_pass(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/hello.rs":
                          "if !(PROTOCOL_MIN..=PROTOCOL_VERSION).contains(&v) { refuse() }\n"
                          "if v >= PROTOCOL_MIN { ok() }\n"
                          "// compat: same-build the sidecar ships inside the app bundle\n"
                          "if request.version != PROTOCOL_VERSION { refuse() }\n"
                          "// a peer at `!= PROTOCOL_VERSION` used to be refused\n",
                          "cmux-tui/crates/x/src/hello_tests.rs": "assert!(v == PROTOCOL_VERSION);\nif v == PROTOCOL {}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_gate_already_on_the_base_is_not_judged(self) -> None:
        self.repo.commit({"web/model.ts": "if (r.protocol_version !== CONNECTIVITY_PROTOCOL_VERSION) return null\n"})
        base = self.base(strips=True)
        self.repo.commit({"web/model.ts": "if (r.protocol_version !== CONNECTIVITY_PROTOCOL_VERSION) return null\nx()\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_an_unchanged_tree_passes(self) -> None:
        base = self.base(strips=False)
        self.repo.commit({"README.md": "x"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_sends_reads_the_page_once_and_matches_git_grep(self) -> None:
        # One read per commit, not one `git grep` per method (a loaded host's pre-push sat 20+ min in that loop).
        nested = "webviews/src/agent-session/deep/more.tsx"
        head = self.repo.commit({PAGE: "send('session/new')\nx = `_acpmux/sessions`\n", nested: 'a("initialize")',
                                 "webviews/src/other.ts": 'send("_acpmux/status")'})
        calls = []
        real = skew.git
        skew.git = lambda *a, **k: (calls.append(a[0]), real(*a, **k))[1]
        try:
            for method in ("session/new", "_acpmux/sessions", "initialize", "_acpmux/status", "session", "a"):
                grep = subprocess.run(["git", "grep", "-q", "-E", f"[\"'`]{__import__('re').escape(method)}[\"'`]",
                                       head, "--", skew.PAGE]).returncode == 0
                self.assertEqual(skew.sends(head, method), grep, method)
        finally:
            skew.git = real
        self.assertEqual(calls.count("ls-tree"), 1)
        self.assertFalse(skew.sends("0" * 40, "session/new"))  # a ref that does not resolve: an empty page
        self.assertFalse(skew.sends(self.repo.commit({}) + "~99", "session/new"))


class FeedTests(unittest.TestCase):
    def test_the_highest_build_names_the_nightly(self) -> None:
        feed = ("<item><sparkle:version>5</sparkle:version><cmux:sourceCommit xmlns:cmux=\"x\">" + "a" * 40 +
                "</cmux:sourceCommit></item><item><sparkle:version>9</sparkle:version>"
                "<cmux:sourceCommit xmlns:cmux=\"x\">" + "b" * 40 + "</cmux:sourceCommit></item>")
        with tempfile.NamedTemporaryFile("w", suffix=".xml", delete=False) as f:
            f.write(feed)
        try:
            self.assertEqual(skew.nightly_commit(Path(f.name).as_uri()), "b" * 40)
        finally:
            os.unlink(f.name)

    def test_every_build_the_feed_serves_highest_first_once(self) -> None:
        a, b = "a" * 40, "b" * 40
        feed = "".join(f"<item><sparkle:version>{v}</sparkle:version><cmux:sourceCommit xmlns:cmux=\"x\">{c}"
                       "</cmux:sourceCommit></item>" for v, c in ((5, a), (9, b), (3, a)))
        with tempfile.NamedTemporaryFile("w", suffix=".xml", delete=False) as f:
            f.write(feed)
        try:
            self.assertEqual(skew.shipped_commits(Path(f.name).as_uri()), [b, a])
        finally:
            os.unlink(f.name)

    def test_an_unreadable_feed_is_none_not_empty(self) -> None:
        self.assertIsNone(skew.shipped_commits(Path("/nonexistent/feed.xml").as_uri()))

    def test_an_item_without_source_commit_reads_its_notes_head(self) -> None:
        sha = "d" * 40
        with tempfile.TemporaryDirectory() as d:
            feed = Path(d, "feed.xml")
            feed.write_text("<item><sparkle:version>7</sparkle:version></item>"
                            "<item><sparkle:version>8</sparkle:version></item>")
            Path(d, "7.json").write_text(json.dumps({"build": "7", "head": sha}))
            notes = Path(d).as_uri() + "/{build}.json"
            self.assertEqual(skew.shipped_commits(feed.as_uri(), notes), [sha])
            self.assertEqual(skew.shipped_commits(feed.as_uri()), [])

    def test_the_channel_file_names_its_commit(self) -> None:
        sha = "c" * 40
        payload = base64.b64encode(json.dumps({"channel": "cloud-machine", "commit": sha}).encode()).decode()
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"payload": payload, "signature": "x"}, f)
        try:
            self.assertEqual(skew.channel_commit(Path(f.name).as_uri()), sha)
        finally:
            os.unlink(f.name)


class ShippedWindowTests(unittest.TestCase):
    """The gate judges every shipped build, not only the newest NIGHTLY."""

    setUp = SkewTests.setUp
    tearDown = SkewTests.tearDown
    base = SkewTests.base

    def feed(self, *commits: str) -> str:
        items = "".join(f"<item><sparkle:version>{9 - i}</sparkle:version><cmux:sourceCommit xmlns:cmux=\"x\">{c}"
                        "</cmux:sourceCommit></item>" for i, c in enumerate(commits))
        path = Path(self.tmp.name) / f"feed-{len(commits)}-{commits[0][:6]}.xml"
        path.write_text(items)
        return path.as_uri()

    def test_an_older_stable_build_still_judged(self) -> None:
        # The stable app's page sends _acpmux/old_thing; the base and the newest NIGHTLY no longer do.
        stable = self.base(strips=False, page='send("_acpmux/attach"); send("_acpmux/old_thing")')
        base = self.repo.commit({PAGE: 'send("_acpmux/attach")'})
        # This change drops _acpmux/old_thing from the relay: the stable app's chats would be refused.
        self.repo.commit({skew.POLICY: policy(requests=["_acpmux/attach", "session/new"])})
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(["--base", base, "--nightly-feed", self.feed(base), "--stable-feed", self.feed(stable)])
        self.assertEqual(code, 1, out.getvalue())
        self.assertIn(f"stable {stable[:11]}", out.getvalue())

    def test_the_channel_commit_is_the_base(self) -> None:
        live = self.base(strips=False)
        self.repo.commit({"README.md": "x"})
        payload = base64.b64encode(json.dumps({"commit": live}).encode()).decode()
        channel = Path(self.tmp.name) / "cloud-machine.json"
        channel.write_text(json.dumps({"payload": payload}))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(["--channel-base", channel.as_uri(), "--nightly-feed", "", "--stable-feed", ""])
        self.assertEqual(code, 0, out.getvalue())

    def test_an_unreadable_channel_is_exit_2_not_a_hold(self) -> None:
        self.base(strips=False)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(["--channel-base", Path("/nonexistent/c.json").as_uri(), "--nightly-feed", ""])
        self.assertEqual(code, 2, out.getvalue())


if __name__ == "__main__":
    unittest.main()
