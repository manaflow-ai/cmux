#!/usr/bin/env python3
"""scripts/ci/check-swift-acpmux-protocol.py is red on each kind of Swift-to-acpmux drift and green without it."""

from __future__ import annotations

import importlib.util
import json
import shutil
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("check", ROOT / "scripts/ci/check-swift-acpmux-protocol.py")
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)

PROTOCOL = {
    "version": 1,
    "methods": [
        {"kind": "request", "name": "initialize", "params": True, "result": True},
        {"kind": "request", "name": "session/prompt", "params": True, "result": True},
        {"kind": "request", "name": "acp.session.fork", "params": {"$ref": "#/types/ForkParams"}, "result": True},
        {"kind": "request", "name": "_acpmux/attach", "params": {"$ref": "#/types/AttachParams"}, "result": True},
        # A closed object with no properties: the method takes no param.
        {"kind": "request", "name": "_acpmux/peers", "params": {"type": "object", "additionalProperties": False},
         "result": True},
    ],
    "types": {
        # No additionalProperties: an open object, so a key beyond its properties is allowed.
        "ForkParams": {"properties": {"sessionId": {"type": "string"}}},
        "AttachParams": {
            "additionalProperties": False,
            "properties": {"sessionId": {"type": "string"}, "afterSeq": {"type": ["integer", "null"]}},
        },
        "AcpmuxRequestMeta": {
            "type": "object",
            "additionalProperties": False,
            "properties": {"promptId": {}, "localAppToken": {}, "decisionNonce": {}, "personDecision": {}},
        },
    },
}

PANE = '''
nonisolated enum AcpmuxPaneMethods {
    public static let initialize = "{initialize}"
    public static let requests: Set<String> = [
        "session/prompt", "_acpmux/attach", "_acpmux/peers", {extra_request}
    ]
    public static let notifications: Set<String> = ["session/prompt"]
}
'''

PARAMS = '''
extension AcpmuxPaneMethods {
    static let knownParams: [String: (params: Set<String>, acpmux: Set<String>)] = [
        "_acpmux/attach": (["sessionId", "afterSeq"{extra_param}], ["promptId"]),
        "acp.session.fork": (["sessionId", "cwd"], []),
        "_acpmux/peers": ([{peers_param}], [{extra_meta}]),
    ]
    static let other: [String: (params: Set<String>, acpmux: Set<String>)] = [
        "_acpmux/attach": (["notAParam"], []),
    ]
}
'''


class CheckTests(unittest.TestCase):
    def tree(self, *, client: str = "", extra_request: str = "", extra_param: str = "", allow: str = "",
             initialize: str = "initialize", peers_param: str = "", extra_meta: str = "", pane_extra: str = "") -> Path:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        (root / check.PROTOCOL).parent.mkdir(parents=True)
        (root / check.PROTOCOL).write_text(json.dumps(PROTOCOL))
        pane = root / check.PANE
        pane.mkdir(parents=True)
        (pane / "AcpmuxPaneMethods.swift").write_text(
            PANE.replace("{extra_request}", extra_request).replace("{initialize}", initialize))
        (pane / "AcpmuxPaneMethods+Params.swift").write_text(
            PARAMS.replace("{extra_param}", extra_param).replace("{peers_param}", peers_param)
            .replace("{extra_meta}", extra_meta))
        (pane / "AgentPaneTransport.swift").write_text(pane_extra)
        (root / check.SOURCES / "Client.swift").write_text(client)
        (root / check.ALLOWLIST).parent.mkdir(parents=True)
        (root / check.ALLOWLIST).write_text(allow)
        return root

    def test_green_when_every_name_is_in_the_protocol(self):
        client = 'let a = "_acpmux/attach" // "_acpmux/nope" in a comment\nlet p = "_acpmux/" + op\n'
        self.assertEqual(check.check(self.tree(client=client)), [])

    def test_a_method_literal_the_protocol_lacks(self):
        problems = check.check(self.tree(client='send(method: "_acpmux/attachh")\n'))
        self.assertEqual(len(problems), 1)
        self.assertIn("Client.swift:1: '_acpmux/attachh'", problems[0])

    def test_a_pane_method_the_protocol_lacks(self):
        problems = check.check(self.tree(extra_request='"session/promptt"'))
        # Reported once, at its literal: the policy pass does not name it again.
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("AcpmuxPaneMethods.swift:5: 'session/promptt'", problems[0])

    def test_a_param_key_the_typed_params_lack(self):
        problems = check.check(self.tree(extra_param=', "promptID"'))
        self.assertEqual(problems, [
            "AcpmuxPaneMethods.knownParams[_acpmux/attach]: '_acpmux/attach#promptID' is not in "
            f"{check.PROTOCOL}"
        ])

    def test_the_first_frames_method_is_checked(self):
        problems = check.check(self.tree(initialize="initialise"))
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("'initialise'", problems[0])

    def test_multiline_and_raw_strings(self):
        # `//` inside a multiline string is not a comment; a raw string's method is still seen.
        client = 'let doc = """\n  see https://x // "_acpmux/attachh"\n  """\nlet m = #"_acpmux/rawdrift"#\n'
        problems = check.check(self.tree(client=client))
        self.assertEqual(sorted(p.split("'")[1] for p in problems), ["_acpmux/attachh", "_acpmux/rawdrift"], problems)

    def test_a_closed_empty_schema_takes_no_param(self):
        problems = check.check(self.tree(peers_param='"sessionId"'))
        self.assertEqual(problems, [
            "AcpmuxPaneMethods.knownParams[_acpmux/peers]: '_acpmux/peers#sessionId' is not in "
            f"{check.PROTOCOL}"
        ])

    def test_raw_and_multiline_strings_in_the_method_list(self):
        # A raw or multiline literal in `requests` is read as its value, and a `]` inside a string
        # does not end the list early.
        problems = check.check(self.tree(
            extra_request='#"_acpmux/rawdrift"#, """\n        _acpmux/multidrift\n        """, "a]b"'))
        names = sorted(p.split("'")[1] for p in problems)
        self.assertEqual(names, ["_acpmux/multidrift", "_acpmux/rawdrift", "a]b"], problems)

    def test_raw_strings_in_known_params(self):
        problems = check.check(self.tree(extra_param=', #"promptID"#'))
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("'_acpmux/attach#promptID'", problems[0])

    def test_meta_acpmux_keys_are_checked(self):
        problems = check.check(self.tree(
            extra_meta='"promptId", "promptID"',
            pane_extra='''
                acpmux["localAppToken"] = token
                acpmux["steerOnly"] = true
                if acpmux["model"] == nil {}
                setAcpmuxMeta("approverDecisions", signed)
                setAcpmuxMeta(["decisionNonce": nonce, field: proof])
                func setDecision(nonce: String, proof: some Sendable, field: String = "personDecision") {}
                box.setDecision(nonce: n, proof: d, field: "approverDecision")
            '''))
        names = sorted(p.split("'")[1] for p in problems)
        self.assertEqual(names, ["_meta.acpmux#approverDecision", "_meta.acpmux#approverDecisions",
                                 "_meta.acpmux#promptID", "_meta.acpmux#steerOnly"], problems)

    def test_a_missing_meta_type_fails(self):
        root = self.tree()
        spec = json.loads((root / check.PROTOCOL).read_text())
        del spec["types"]["AcpmuxRequestMeta"]
        (root / check.PROTOCOL).write_text(json.dumps(spec))
        self.assertEqual(len(check.check(root)), 1)

    def test_a_listed_name_is_allowed_and_a_stale_one_fails(self):
        allow = "_acpmux/attachh not registered yet (owner: acpmux)\n_acpmux/gone stale\nsession/prompt now defined\n"
        problems = check.check(self.tree(client='"_acpmux/attachh"\n', allow=allow))
        self.assertEqual(len(problems), 2, problems)
        self.assertIn("'_acpmux/gone' is no longer named", problems[0])
        self.assertIn("'session/prompt' is in the protocol now", problems[1])

    def test_a_source_with_no_method_literal_skips_the_comment_strip(self):
        # The scan reads every Swift source of the app (~10k files); the agent-preflight check that runs it
        # has 10s. strip_comments walks a file one character at a time, so it runs only on a file that has a
        # method-shaped literal: stripping only removes text, so a file with none has none after it.
        root = self.tree(client='send(method: "_acpmux/attachh")\n')
        (root / check.SOURCES / "Plain.swift").write_text("let plainMarker = 1 // no method here\n")
        stripped: list[str] = []
        real = check.strip_comments

        def spy(text: str) -> str:
            stripped.append(text)
            return real(text)

        check.strip_comments = spy
        try:
            problems = check.check(root)
        finally:
            check.strip_comments = real
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("Client.swift:1: '_acpmux/attachh'", problems[0])
        self.assertFalse([t for t in stripped if "plainMarker" in t], "Plain.swift went through strip_comments")

    def test_strip_comments_handles_strings_and_comments(self):
        sample = textwrap.dedent('''\
            let a = "keep // and /* inside */ \"quoted\"" // trailing
            let b = #"raw // /* \"# // after raw
            let c = """
            multiline // not a comment
            /* also kept */
            """ /* block
            across lines */ let d = 1
            let e = #"""
            raw multiline // kept
            """#
            let f = 2
        ''')
        stripped = check.strip_comments(sample)
        self.assertIn('"keep // and /* inside */ \"quoted\"" ', stripped)
        self.assertIn('#"raw // /* \"#', stripped)
        self.assertIn("multiline // not a comment", stripped)
        self.assertIn("/* also kept */", stripped)
        self.assertIn("raw multiline // kept", stripped)
        self.assertNotIn("trailing", stripped)
        self.assertNotIn("after raw", stripped)
        self.assertNotIn("across lines", stripped)
        self.assertEqual(stripped.count("\n"), sample.count("\n"))
        self.assertEqual(check.strip_comments("let plain = 42\n"), "let plain = 42\n")

    def test_a_pane_file_with_no_meta_write_skips_the_comment_strip(self):
        root = self.tree()
        (root / check.PANE / "SneakyPane.swift").write_text('acpmux/* inline */["sneakyKey"] = true\n')
        (root / check.PANE / "PlainPane.swift").write_text("let panePlainMarker = 1 // no meta write\n")
        stripped: list[str] = []
        real = check.strip_comments

        def spy(text: str) -> str:
            stripped.append(text)
            return real(text)

        check.strip_comments = spy
        try:
            problems = check.check(root)
        finally:
            check.strip_comments = real
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("_meta.acpmux#sneakyKey", problems[0])
        self.assertFalse([t for t in stripped if "panePlainMarker" in t], "PlainPane.swift went through strip_comments")

    def test_the_repository_is_green(self):
        self.assertEqual(check.check(ROOT), [])


if __name__ == "__main__":
    unittest.main()
