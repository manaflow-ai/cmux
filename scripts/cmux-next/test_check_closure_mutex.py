#!/usr/bin/env python3
"""Tests for check-closure-mutex.py: catches qualified/inferred/unchecked closure locks without false positives."""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("closure_mutex", Path(__file__).with_name("check-closure-mutex.py"))
closure_mutex = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(closure_mutex)


class ClosureMutexCheckTests(unittest.TestCase):
    def check(self, files: dict[str, str]) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, text in files.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            return closure_mutex.check([str(root)])

    def test_catches_qualified_typealias_in_os_allocated_unfair_lock(self):
        # Exact shape of the AgentSessionAttachClient HandlerBox stack-overflow crash.
        src = (
            "public actor AgentSessionAttachClient {\n"
            "    public typealias EventHandler = @Sendable (_ event: String, _ line: Data) -> Void\n"
            "}\n"
            "private final class HandlerBox: Sendable {\n"
            "    private let lock = OSAllocatedUnfairLock<AgentSessionAttachClient.EventHandler?>(initialState: nil)\n"
            "    var current: AgentSessionAttachClient.EventHandler? { lock.withLock { $0 } }\n"
            "    func set(_ h: AgentSessionAttachClient.EventHandler?) { lock.withLock { $0 = h } }\n"
            "}\n"
        )
        findings = self.check({"Sources/CmuxNextDaemon/Client.swift": src})
        self.assertEqual(len(findings), 2)

    def test_catches_cross_file_qualified_alias_even_with_nominal_collision(self):
        decl = (
            "public actor Client {\n"
            "    public typealias EventHandler = @Sendable (String) -> Void\n"
            "}\n"
        )
        collision = "struct EventHandler {}\n"
        use = (
            "final class Box {\n"
            "    let lock = OSAllocatedUnfairLock<Client.EventHandler?>(initialState: nil)\n"
            "    func read() { _ = lock.withLockUnchecked { $0 } }\n"
            "}\n"
        )
        findings = self.check({
            "Sources/M/Client.swift": decl,
            "Sources/M/Collision.swift": collision,
            "Sources/M/Box.swift": use,
        })
        self.assertEqual(len(findings), 1)

    def test_catches_inferred_closure_lock_and_transitive_alias(self):
        src = (
            "typealias Callback = @Sendable () -> Void\n"
            "typealias MaybeCallback = Callback?\n"
            "final class Box {\n"
            "    let a = Mutex({ })\n"
            "    let b = OSAllocatedUnfairLock(initialState: nil as MaybeCallback)\n"
            "    func f() {\n"
            "        _ = a.withLock { $0 }\n"
            "        _ = b.withLockIfAvailable { $0 }\n"
            "    }\n"
            "}\n"
        )
        findings = self.check({"Sources/M/Box.swift": src})
        self.assertEqual(len(findings), 2)

    def test_non_function_typealias_does_not_false_positive_on_cross_file_function_alias(self):
        c_fn = (
            "enum Rules {\n"
            "    typealias JSON = @convention(c) (Int) -> Int\n"
            "}\n"
        )
        value_alias = (
            "private typealias JSON = JSONValue\n"
            "func bench() {\n"
            "    let shown = OSAllocatedUnfairLock<JSON?>(initialState: nil)\n"
            "    shown.withLock { $0 = nil }\n"
            "}\n"
        )
        findings = self.check({
            "Sources/A/Rules.swift": c_fn,
            "Sources/B/Bench.swift": value_alias,
        })
        self.assertEqual(findings, [])

    def test_struct_wrapper_and_load_store_pass(self):
        src = (
            "public actor Client {\n"
            "    public typealias EventHandler = @Sendable (String) -> Void\n"
            "}\n"
            "final class SafeBox {\n"
            "    private struct State { var handler: Client.EventHandler? }\n"
            "    private let lock = Mutex(State())\n"
            "    private let direct = Mutex<Client.EventHandler?>(nil)\n"
            "    var current: Client.EventHandler? { lock.withLock { $0.handler } }\n"
            "    func readDirect() -> Client.EventHandler? { direct.load() }\n"
            "    func writeDirect(_ h: Client.EventHandler?) { direct.store(h) }\n"
            "}\n"
        )
        findings = self.check({"Sources/M/SafeBox.swift": src})
        self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
