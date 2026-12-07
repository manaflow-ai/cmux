#!/usr/bin/env python3
"""Every op the app's agent page host lists by name (AgentPageOps.methods in AgentPageProvider.swift) is in
schemas/agent-bridge/contract.json's ops.

The Swift suite AgentBridgeContractTests and the webviews test agentBridgeContract.test.ts check the same table, but
neither runs on a pull request that edits AgentPageProvider.swift: the Swift one is not in the CmuxNext route of that
file and the web one reads the files rather than importing them. #74614 added `annotations.changed` to the app with
no contract row, and both tests were red on feat-cmux-next after it merged. This test names both files, so
python-tests-reading-changes (ci/steps.toml) runs it on any pull request that changes either one.

It reads only the ops written as string literals; ops that come from other tables (the request types' `methods`
sets) stay with the Swift suite."""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROVIDER = ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPageProvider.swift"
CONTRACT = ROOT / "schemas/agent-bridge/contract.json"

TABLE_START = "static let methods: [String: String] = {"
LIST = re.compile(r"Dictionary\(uniqueKeysWithValues:\s*\[(?P<body>.*?)\]\.map", re.S)
LITERAL = re.compile(r'"([^"\\]+)"')
ASSIGNED = re.compile(r'methods\["([^"\\]+)"\]\s*=\s*"([^"\\]+)"')


def literal_ops(source: str) -> dict[str, str]:
    """AgentPageOps.methods' ops written as literals: op suffix -> old bridge method."""
    start = source.index(TABLE_START)
    end = source.index("}()", start)
    table = "\n".join(line.split("//", 1)[0] for line in source[start:end].splitlines())
    listed = LIST.search(table)
    if listed is None:
        raise ValueError("AgentPageOps.methods has no Dictionary(uniqueKeysWithValues: [...].map list: did it move?")
    ops = {name: name for name in LITERAL.findall(listed.group("body"))}
    ops.update(dict(ASSIGNED.findall(table)))
    return ops


def missing_from(contract_ops: dict[str, str], ops: dict[str, str]) -> dict[str, str]:
    """The ops the contract does not list with the same bridge method."""
    return {op: method for op, method in ops.items() if contract_ops.get(op) != method}


class AgentBridgeContractOpsTests(unittest.TestCase):
    def test_every_op_the_app_names_is_in_the_contract(self) -> None:
        ops = literal_ops(PROVIDER.read_text(encoding="utf-8"))
        contract_ops = json.loads(CONTRACT.read_text(encoding="utf-8"))["ops"]
        missing = missing_from(contract_ops, ops)
        rows = "\n".join(f'    "{op}": "{method}",' for op, method in sorted(missing.items()))
        self.assertEqual(missing, {}, f"add to {CONTRACT.relative_to(ROOT)} ops (AgentPageOps.methods has them):\n{rows}")

    def test_the_table_is_read(self) -> None:
        ops = literal_ops(PROVIDER.read_text(encoding="utf-8"))
        self.assertGreater(len(ops), 100, "found few literal ops: did AgentPageOps.methods change shape?")
        self.assertEqual(ops.get("handshake"), "ready")
        self.assertEqual(ops.get("session.persist"), "chat.persistSession")
        self.assertEqual(ops.get("account.add"), "account.add")

    def test_an_op_added_without_a_contract_row_is_named(self) -> None:
        source = """
    static let methods: [String: String] = {
        var methods = Dictionary(uniqueKeysWithValues: [
            "pane.edit", "cloud.forkFirst",
            // The chat's viewer annotations after each change (annotations/viewerAnnotationBridge.ts).
            "annotations.changed",
        ].map { ($0, $0) })
        methods["handshake"] = "ready"
        return methods
    }()
"""
        contract_ops = {"pane.edit": "pane.edit", "cloud.forkFirst": "cloud.forkFirst", "handshake": "ready"}
        self.assertEqual(missing_from(contract_ops, literal_ops(source)), {"annotations.changed": "annotations.changed"})
        contract_ops["handshake"] = "handshake"
        self.assertEqual(set(missing_from(contract_ops, literal_ops(source))), {"annotations.changed", "handshake"})


if __name__ == "__main__":
    unittest.main()
