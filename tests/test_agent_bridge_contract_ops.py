#!/usr/bin/env python3
"""Every op the app's agent page host serves (AgentPageOps.methods in AgentPageProvider.swift) is in
schemas/agent-bridge/contract.json's ops.

The Swift suite AgentBridgeContractTests and the webviews test agentBridgeContract.test.ts check the same table, but
neither runs on a pull request that edits AgentPageProvider.swift: the file reaches more CmuxNext test targets than a
pull request runs, so its Swift suites wait for the post-merge candidate, and the web test reads the files rather than
importing them. #74614 added `annotations.changed` to the app with no contract row, and both tests were red on
feat-cmux-next after it merged. This test spells every file the table is built from (TYPE_FILES), so
python-tests-reading-changes (ci/steps.toml) runs it on any pull request that changes one of them.

The table is read from the Swift source: its literal ops, `Type.member` constants, the `for x in Enum.allCases` loop,
and every `Type.methods` set it unions. A shape this reader does not know fails the test rather than being skipped."""

from __future__ import annotations

import json
import re
import unittest
from collections.abc import Callable
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROVIDER = "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPageProvider.swift"
CONTRACT = "schemas/agent-bridge/contract.json"

# Each type AgentPageOps.methods reads ops from, and the file that defines them.
TYPE_FILES = {
    "AgentPageFlickerLog": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPageFlickerLog.swift",
    "AgentPaneIMessageAction": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneIMessage.swift",
    "AgentPaneReplyRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneReplyRequest.swift",
    "AgentPaneEnvironmentRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneEnvironmentRequest.swift",
    "AgentPaneCloudMachineRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudMachineRequest.swift",
    "AgentPaneCloudRepositoryRequest":
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudRepositoryRequest.swift",
    "AgentPaneCloudEnvironmentRequest":
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudEnvironmentRequest.swift",
    "AgentPaneCloudFolderEnvRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudFolderEnv.swift",
    "AgentPaneGitHubRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneGitHubRequest.swift",
    "AgentPaneCloudReservationRequest":
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudReservationRequest.swift",
    "AgentPaneCloudTurnRewind": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudTurnRewind.swift",
    "AgentProjectPaletteRequest": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentProjectPalette.swift",
    "AgentPaneCloudSnapshotRequest":
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudSnapshotRequest.swift",
    "AgentPaneCloudSpareWarmRequest":
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudSpareWarmRequest.swift",
}

TABLE_START = re.compile(r"static let methods: \[String: String\] = \{")
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
MEMBER = re.compile(r"^([A-Z]\w*)\.(\w+)$")
ASSIGNED = re.compile(r'methods\["([^"\\]+)"\]\s*=\s*"([^"\\]+)"')
ALL_CASES = re.compile(r'for (\w+) in ([A-Z]\w*)\.allCases \{ methods\["([^"\\]*)\\\(\1\.rawValue\)"\] = "\3\\\(\1\.rawValue\)" \}')
UNION = re.compile(r"for method in (.*?)\{ methods\[method\] = method \}", re.S)
SETS = re.compile(r"\b([A-Z]\w*)\.methods\b")


class CannotRead(ValueError):
    """The Swift source has a shape this reader does not know."""


def strip_comments(source: str) -> str:
    """The source without its `//` comments; a `//` inside a string literal stays."""
    out = []
    for line in source.splitlines():
        quoted, cut = False, len(line)
        i = 0
        while i < len(line):
            ch = line[i]
            if quoted and ch == "\\":
                i += 2
                continue
            if ch == '"':
                quoted = not quoted
            elif not quoted and line.startswith("//", i):
                cut = i
                break
            i += 1
        out.append(line[:cut])
    return "\n".join(out)


def balanced(text: str, open_at: int) -> str:
    """The text between the bracket at `open_at` and its match (string literals skipped)."""
    pairs = {"{": "}", "[": "]", "(": ")"}
    stack = [pairs[text[open_at]]]
    i, quoted = open_at + 1, False
    while i < len(text):
        ch = text[i]
        if quoted:
            if ch == "\\":
                i += 1
            elif ch == '"':
                quoted = False
        elif ch == '"':
            quoted = True
        elif ch in pairs:
            stack.append(pairs[ch])
        elif ch == stack[-1]:
            stack.pop()
            if not stack:
                return text[open_at + 1:i]
        i += 1
    raise CannotRead(f"no match for {text[open_at]!r}")


def items(body: str) -> list[str]:
    """The top-level comma-separated items of a list body."""
    found, depth, quoted, start = [], 0, False, 0
    for i, ch in enumerate(body):
        if quoted:
            quoted = not (ch == '"' and body[i - 1] != "\\")
        elif ch == '"':
            quoted = True
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "," and depth == 0:
            found.append(body[start:i].strip())
            start = i + 1
    found.append(body[start:].strip())
    return [item for item in found if item]


def declaration(source: str, type_name: str) -> str:
    """The source from `type_name`'s declaration on."""
    match = re.search(rf"\b(?:struct|enum|class|actor|extension)\s+{type_name}\b", source)
    if match is None:
        raise CannotRead(f"{type_name} is not declared in its TYPE_FILES file")
    return source[match.start():]


def constant(source: str, type_name: str, member: str) -> str:
    match = re.search(rf"\bstatic let {member}(?:: String)? = \"([^\"\\]+)\"", declaration(source, type_name))
    if match is None:
        raise CannotRead(f"{type_name}.{member} is not a string constant")
    return match.group(1)


def item_value(item: str, source: str, type_name: str | None, read: Callable[[str], str]) -> str:
    """A list item's string: a literal, a constant of `type_name` (in `source`), or `Type.member`."""
    literal = LITERAL.fullmatch(item)
    if literal:
        return literal.group(1)
    member = MEMBER.match(item)
    if member:
        return constant(read(member.group(1)), member.group(1), member.group(2))
    if type_name and re.fullmatch(r"\w+", item):
        return constant(source, type_name, item)
    raise CannotRead(f"cannot read the op {item!r}")


def set_ops(source: str, type_name: str, read: Callable[[str], str]) -> set[str]:
    """`type_name.methods` (`static let methods: Set<String> = [...]`)."""
    body = declaration(strip_comments(source), type_name)
    match = re.search(r"\bstatic let methods: Set<String> = \[", body)
    if match is None:
        raise CannotRead(f"{type_name}.methods is not a Set<String> literal")
    return {item_value(item, body, type_name, read) for item in items(balanced(body, match.end() - 1))}


def enum_raw_values(source: str, type_name: str) -> list[str]:
    body = declaration(strip_comments(source), type_name)
    values = []
    for case in re.findall(r"^\s*case\s+([^\n]+)$", balanced(body, body.index("{")), re.M):
        for item in items(case):
            name, _, raw = item.partition("=")
            raw = raw.strip()
            values.append(LITERAL.fullmatch(raw).group(1) if raw else name.strip())
    return values


def types_read(source: str) -> set[str]:
    """The types AgentPageOps.methods reads ops from."""
    table = table_of(source)
    return ({m.group(1) for m in re.finditer(r"\b([A-Z]\w*)\.(?:allCases|methods|\w+)\b", table)}
            - {"Dictionary", "Set", "String"})


def table_of(source: str) -> str:
    code = strip_comments(source)
    start = TABLE_START.search(code)
    if start is None:
        raise CannotRead("AgentPageOps.methods ([String: String] = { ... }()) is not in AgentPageProvider.swift")
    return balanced(code, start.end() - 1)


def page_ops(source: str, read: Callable[[str], str]) -> dict[str, str]:
    """AgentPageOps.methods: op suffix -> old bridge method."""
    table = table_of(source)
    listed = re.search(r"Dictionary\(uniqueKeysWithValues:\s*\[", table)
    if listed is None:
        raise CannotRead("AgentPageOps.methods has no Dictionary(uniqueKeysWithValues: [...]) list")
    ops = {}
    for item in items(balanced(table, listed.end() - 1)):
        value = item_value(item, table, None, read)
        ops[value] = value
    loops = 0
    for match in ALL_CASES.finditer(table):
        loops += 1
        _var, enum, prefix = match.groups()
        for raw in enum_raw_values(read(enum), enum):
            ops[prefix + raw] = prefix + raw
    for match in UNION.finditer(table):
        loops += 1
        for type_name in SETS.findall(match.group(1)):
            for method in set_ops(read(type_name), type_name, read):
                ops[method] = method
    if loops != len(re.findall(r"\bfor\b", table)):
        raise CannotRead("AgentPageOps.methods has a loop this reader does not know")
    ops.update(dict(ASSIGNED.findall(table)))
    return ops


def missing_from(contract_ops: dict[str, str], ops: dict[str, str]) -> dict[str, str]:
    """The ops the contract does not list with the same bridge method."""
    return {op: method for op, method in ops.items() if contract_ops.get(op) != method}


def read_type(type_name: str) -> str:
    path = TYPE_FILES.get(type_name)
    if path is None:
        raise CannotRead(f"add {type_name}'s file to TYPE_FILES in {Path(__file__).name}")
    return (ROOT / path).read_text(encoding="utf-8")


def fixture_reader(files: dict[str, str]) -> Callable[[str], str]:
    return lambda type_name: files[type_name]


class AgentBridgeContractOpsTests(unittest.TestCase):
    def test_every_op_the_app_serves_is_in_the_contract(self) -> None:
        ops = page_ops((ROOT / PROVIDER).read_text(encoding="utf-8"), read_type)
        contract_ops = json.loads((ROOT / CONTRACT).read_text(encoding="utf-8"))["ops"]
        missing = missing_from(contract_ops, ops)
        rows = "\n".join(f'    "{op}": "{method}",' for op, method in sorted(missing.items()))
        self.assertEqual(missing, {}, f"add to {CONTRACT} ops (AgentPageOps.methods serves them):\n{rows}")

    def test_every_type_the_table_reads_has_its_file_listed(self) -> None:
        unlisted = types_read((ROOT / PROVIDER).read_text(encoding="utf-8")) - set(TYPE_FILES)
        self.assertEqual(unlisted, set(), "add each type's defining file to TYPE_FILES, so a change to it runs this test")

    def test_the_whole_table_is_read(self) -> None:
        ops = page_ops((ROOT / PROVIDER).read_text(encoding="utf-8"), read_type)
        self.assertGreater(len(ops), 250, "found few ops: did AgentPageOps.methods change shape?")
        expected = {
            "handshake": "ready", "session.persist": "chat.persistSession", "account.add": "account.add",
            "diag.flicker": "diag.flicker", "imessage.full_disk_access": "imessage.full_disk_access",
            "imessage.status": "imessage.status", "chat.turnCheckpoint": "chat.turnCheckpoint",
            "cloud.spare.warm": "cloud.spare.warm", "link.inspect": "link.inspect",
        }
        self.assertEqual({op: ops.get(op) for op in expected}, expected)

    def test_an_op_added_without_a_contract_row_is_named(self) -> None:
        provider = r'''
    static let methods: [String: String] = {
        var methods = Dictionary(uniqueKeysWithValues: [
            "pane.edit", "link.note // not a comment", "cloud.forkFirst", Flicker.method,
            // The chat's viewer annotations after each change (annotations/viewerAnnotationBridge.ts).
            "annotations.changed",
        ].map { ($0, $0) })
        let later = { 1 }()
        for action in Action.allCases { methods["imessage.\(action.rawValue)"] = "imessage.\(action.rawValue)" }
        for method in Reply.methods.union(Rewind.methods) { methods[method] = method }
        methods["handshake"] = "ready"
        return methods
    }()
'''
        files = {
            "Flicker": 'enum Flicker {\n    nonisolated static let method = "diag.flicker"\n}\n',
            "Action": 'enum Action: String, CaseIterable {\n    case status, connect\n    case fullDiskAccess = "full_disk_access"\n}\n',
            "Reply": 'struct Reply {\n    static let methods: Set<String> = [\n        "link.inspect", // a note\n        "cloud.newThing",\n    ]\n}\n',
            "Rewind": 'enum Rewind {\n    static let one = "chat.turnCheckpoint"\n    static let methods: Set<String> = [one]\n}\n',
        }
        ops = page_ops(provider, fixture_reader(files))
        self.assertEqual(set(ops), {
            "pane.edit", "link.note // not a comment", "cloud.forkFirst", "diag.flicker", "annotations.changed",
            "imessage.status", "imessage.connect", "imessage.full_disk_access", "link.inspect", "cloud.newThing",
            "chat.turnCheckpoint", "handshake",
        })
        contract_ops = {op: method for op, method in ops.items() if op not in {"annotations.changed", "cloud.newThing"}}
        self.assertEqual(missing_from(contract_ops, ops),
                         {"annotations.changed": "annotations.changed", "cloud.newThing": "cloud.newThing"})
        contract_ops["handshake"] = "handshake"
        self.assertIn("handshake", missing_from(contract_ops, ops))

    def test_an_unknown_shape_fails_rather_than_skips(self) -> None:
        provider = '''
    static let methods: [String: String] = {
        var methods = Dictionary(uniqueKeysWithValues: ["pane.edit"].map { ($0, $0) })
        for name in extraNames { methods[name] = name }
        return methods
    }()
'''
        with self.assertRaises(CannotRead):
            page_ops(provider, fixture_reader({}))
        with self.assertRaises(CannotRead):
            page_ops(provider.replace('"pane.edit"', "someFunction()"), fixture_reader({}))


if __name__ == "__main__":
    unittest.main()
