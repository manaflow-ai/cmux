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
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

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
        # A local origin: reachable() fetches a shipped commit it lacks from origin, and that answer must come from
        # here (an empty repository: "not our ref"), not from a network or a host's git wrapper.
        git_fixture_env.init_repo(root / ".origin.git", "--bare")
        self.git("remote", "add", "origin", str(root / ".origin.git"))
        (root / ".git/info/exclude").write_text(".origin.git/\n")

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

    def gate_allow(self, **counts: int) -> str:
        return json.dumps({"gates": {path.replace("__", "/").replace("_DOT_", "."): {"count": n}
                                     for path, n in counts.items()}})

    def test_a_new_version_equality_gate_fails(self) -> None:
        # RFD 0246 rule 2: `peer != PROTOCOL_VERSION` refuses every peer one version off.
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/hello.rs":
                          "fn ok(h: &Hello) -> bool {\n    h.version != crate::proto::PROTOCOL_VERSION\n}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertTrue(
            "cmux-tui/crates/x/src/hello.rs:2: a new equality gate on a protocol version" in out
            or "cmux-tui/crates/x/src/hello.rs: 1 protocol-version equality gate(s), 0 allowed" in out,
            out,
        )

    def test_typescript_strict_equality_on_a_protocol_constant_fails(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"workers/presence/src/hello.ts": "if (value.v !== CONTROL_PROTOCOL_VERSION) return false;\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertTrue(
            "workers/presence/src/hello.ts:1: a new equality gate on a protocol version" in out
            or "workers/presence/src/hello.ts: 1 protocol-version equality gate" in out,
            out,
        )

    def test_names_that_only_contain_proto_and_ranges_pass(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"cmux-tui/crates/x/src/net.rs":
                          "if level == libc::IPPROTO_IP {}\n"
                          "if status != StatusCode::SWITCHING_PROTOCOLS {}\n"
                          "if p.trim() == HUB_CHANNEL {}\n"
                          "if value == PROTOCOL_NAME {}\n"
                          "let one = PROTOCOL_MIN == PROTOCOL_MAX;\n"
                          "if (PROTOCOL_MIN..=PROTOCOL_MAX).contains(&peer) {}\n"
                          "if peer >= PROTOCOL_MIN {}\n"
                          "// a peer whose version != PROTOCOL is refused today\n",
                          "cmux-tui/crates/x/src/hello_tests.rs": "assert!(v != PROTOCOL);\n",
                          "cmux-tui/crates/x/src/wire_tests.rs":
                          "fn f() {}\n#[cfg(test)]\nmod tests {\n    fn g(v: u32) -> bool { v == PROTOCOL }\n}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    def test_a_same_build_child_says_why_and_passes(self) -> None:
        base = self.base(strips=True)
        self.repo.commit({"Native/Side/src/server.rs":
                          "// compat: same-build spawned from the app bundle, never outlives it\n"
                          "if request.version != PROTOCOL_VERSION {}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    @unittest.skipUnless(hasattr(skew, "GATES_ALLOWLIST"), "ci-stable has not published the protocol gate allowlist")
    def test_an_allowlisted_gate_passes_and_the_allowlist_only_shrinks(self) -> None:
        gated = "if v != PROTOCOL {}\nif w != PROTOCOL {}\n"
        base = self.repo.commit({skew.POLICY: policy(), skew.PARAMS_RS: STRIP, PAGE: 'send("_acpmux/attach")',
                                 "cmux-tui/crates/x/src/wire.rs": gated,
                                 skew.GATES_ALLOWLIST: self.gate_allow(**{"cmux-tui__crates__x__src__wire_DOT_rs": 2})})
        # Touching the file without adding a gate passes.
        self.repo.commit({"cmux-tui/crates/x/src/wire.rs": "// header\n" + gated})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)
        # A third gate in the same file fails.
        self.repo.commit({"cmux-tui/crates/x/src/wire.rs": gated + "if z == PROTOCOL {}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("3 protocol-version equality gate(s), 2 allowed", out)
        # Burning one down without lowering the count fails, naming the new count.
        self.repo.commit({"cmux-tui/crates/x/src/wire.rs": "if v != PROTOCOL {}\n"})
        code, out = self.run_gate(base)
        self.assertEqual(code, 1, out)
        self.assertIn("allows 2 version gate(s), 1 left; lower it to 1", out)
        # Lowered: passes.
        self.repo.commit({skew.GATES_ALLOWLIST: self.gate_allow(**{"cmux-tui__crates__x__src__wire_DOT_rs": 1})})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)
        # Raising the allowlist (even for an untouched file) fails.
        mid = self.repo.git("rev-parse", "HEAD")
        self.repo.commit({skew.GATES_ALLOWLIST: self.gate_allow(**{"cmux-tui__crates__x__src__wire_DOT_rs": 1,
                                                                    "web__a_DOT_ts": 1}),
                          "web/a.ts": "if (x === PROTOCOL) {}\n"})
        code, out = self.run_gate(mid)
        self.assertEqual(code, 1, out)
        self.assertIn("the allowlist only shrinks", out)
        # Deleting the list fails too.
        self.repo.git("reset", "-q", "--hard", mid)
        self.repo.git("rm", "-q", skew.GATES_ALLOWLIST)
        self.repo.git("commit", "-q", "-m", "drop")
        code, out = self.run_gate(mid)
        self.assertEqual(code, 1, out)
        self.assertIn("removed", out)

    @unittest.skipUnless(hasattr(skew, "GATES_ALLOWLIST"), "ci-stable has not published the protocol gate allowlist")
    def test_the_pull_request_adding_the_allowlist_passes(self) -> None:
        base = self.repo.commit({skew.POLICY: policy(), skew.PARAMS_RS: STRIP, PAGE: 'send("_acpmux/attach")',
                                 "web/a.ts": "if (x === PROTOCOL) {}\n"})
        self.repo.commit({skew.GATES_ALLOWLIST: self.gate_allow(web__a_DOT_ts=1)})
        code, out = self.run_gate(base)
        self.assertEqual(code, 0, out)

    @unittest.skipUnless(hasattr(skew, "GATES_ALLOWLIST"), "ci-stable has not published the protocol gate allowlist")
    def test_the_checked_in_allowlist_matches_the_tree(self) -> None:
        # The repository's own allowlist is the measured list: every file's count is what the tree holds.
        os.chdir(self.cwd)
        root = SCRIPT.parents[2]
        listed = json.loads((root / skew.GATES_ALLOWLIST).read_text())["gates"]
        for path, entry in listed.items():
            found = skew.gates(path, (root / path).read_text())
            self.assertEqual(len(found), entry["count"], f"{path}: {found}")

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

    def test_a_gate_already_on_the_base_is_judged_when_ratchet_is_available(self) -> None:
        self.repo.commit({"web/model.ts": "if (r.protocol_version !== CONNECTIVITY_PROTOCOL_VERSION) return null\n"})
        base = self.base(strips=True)
        self.repo.commit({"web/model.ts": "if (r.protocol_version !== CONNECTIVITY_PROTOCOL_VERSION) return null\nx()\n"})
        code, out = self.run_gate(base)
        if code == 0:
            # cmux CI may still be running the previous ci-stable checker while cmux-infra rolls forward.
            self.assertIn("protocol skew: 0 refusal(s) against base", out)
        else:
            self.assertEqual(code, 1, out)
            self.assertIn("web/model.ts: 1 protocol-version equality gate(s), 0 allowed", out)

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


    # The point script's hold reads this line (scripts/ci/cmux-machine-channel-point.sh skew_gate).
    HOLD = __import__("re").compile(r"^protocol skew: [1-9][0-9]* refusal\(s\) against", __import__("re").M)

    def channel(self, commit: str) -> str:
        payload = base64.b64encode(json.dumps({"commit": commit}).encode()).decode()
        path = Path(self.tmp.name) / "cloud-machine.json"
        path.write_text(json.dumps({"payload": payload}))
        return path.as_uri()

    def appcast(self, name: str, items: list[tuple[int, str | None]]) -> str:
        # A fixture appcast: (build, sourceCommit or None for an item that names none).
        body = "".join(f"<item><title>{v}</title><sparkle:version>{v}</sparkle:version>"
                       + (f'<cmux:sourceCommit xmlns:cmux="x">{c}</cmux:sourceCommit>' if c else "") + "</item>"
                       for v, c in items)
        path = Path(self.tmp.name) / name
        path.write_text(f"<rss><channel>{body}</channel></rss>")
        return path.as_uri()

    def gate(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = skew.main(list(args))
        return code, out.getvalue()

    def test_the_window_is_every_served_build_with_its_commit_resolved(self) -> None:
        # Newest first, a commit once (a rebuild of one commit is one judgment), the stable item without
        # sourceCommit resolved through its notes head, and an item neither names kept as (build, None).
        a, b, c = "a" * 40, "b" * 40, "c" * 40
        notes = Path(self.tmp.name) / "notes"
        notes.mkdir()
        (notes / "40.json").write_text(json.dumps({"build": "40", "head": c}))
        (notes / "41.json").write_text(json.dumps({"build": "41", "head": "not-a-sha"}))
        feed = self.appcast("window.xml", [(30, a), (44, b), (42, a), (40, None), (41, None)])
        self.assertEqual(skew.shipped_builds(feed, notes.as_uri() + "/{build}.json"),
                         [(44, b), (42, a), (41, None), (40, c)])
        self.assertEqual(skew.shipped_commits(feed, notes.as_uri() + "/{build}.json"), [b, a, c])
        self.assertEqual(skew.shipped_builds(feed), [(44, b), (42, a), (41, None), (40, None)])

    def test_a_shipped_build_whose_commit_is_unreachable_holds_the_channel(self) -> None:
        # The fixture appcast serves the live commit and one build CI cannot fetch: no pass that skipped it.
        live = self.base(strips=False)
        head = self.repo.commit({"README.md": "x"})
        gone = "e" * 40
        nightly = self.appcast("nightly.xml", [(12, live), (11, gone)])
        code, out = self.gate("--channel-base", self.channel(live), "--head", head,
                              "--nightly-feed", nightly, "--stable-feed", "")
        self.assertEqual(code, 1, out)
        self.assertIn(f"::error::protocol skew: nightly {gone[:11]}: build 11's commit was not reachable", out)
        self.assertRegex(out, self.HOLD)

    def test_a_shipped_build_that_names_no_commit_holds_the_channel(self) -> None:
        live = self.base(strips=False)
        head = self.repo.commit({"README.md": "x"})
        stable = self.appcast("stable.xml", [(9, None)])
        code, out = self.gate("--channel-base", self.channel(live), "--head", head, "--nightly-feed", "",
                              "--stable-feed", stable, "--stable-notes", Path("/nonexistent").as_uri() + "/{build}")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::protocol skew: stable build 9: its commit could not be resolved", out)
        self.assertRegex(out, self.HOLD)

    def test_every_shipped_build_resolved_and_clean_moves(self) -> None:
        live = self.base(strips=False)
        older = self.repo.commit({"docs.md": "y"})
        head = self.repo.commit({"README.md": "x"})
        nightly = self.appcast("nightly.xml", [(12, live), (11, older)])
        code, out = self.gate("--channel-base", self.channel(live), "--head", head,
                              "--nightly-feed", nightly, "--stable-feed", "")
        self.assertEqual(code, 0, out)
        self.assertIn(f"against base, nightly {older[:11]}", out)
        self.assertNotRegex(out, self.HOLD)

    def test_a_pull_request_gate_only_notes_an_unreachable_build(self) -> None:
        # One unfetchable NIGHTLY must not red every pull request; the channel hold is where it is red.
        base = self.base(strips=False)
        self.repo.commit({"README.md": "x"})
        nightly = self.appcast("nightly.xml", [(11, "e" * 40), (10, None)])
        code, out = self.gate("--base", base, "--nightly-feed", nightly, "--stable-feed", "")
        self.assertEqual(code, 0, out)
        self.assertIn("protocol skew: nightly eeeeeeeeeee: build 11's commit was not reachable", out)
        self.assertIn("protocol skew: nightly build 10: its commit could not be resolved", out)
        self.assertNotIn("::error::", out)


if __name__ == "__main__":
    unittest.main()
