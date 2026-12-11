#!/usr/bin/env python3
"""A `debug…` function a bench build calls must exist in a bench build.

The bench configuration (reload.sh --config bench: Release with CMUX_BENCH_HOOKS) keeps the debug.* control verbs, so
their Swift is under `#if DEBUG || CMUX_BENCH_HOOKS`. A helper those verbs call that sits under `#if DEBUG` alone
compiles in every Debug build and every PR check, and breaks only the bench build, which nothing compiles on a pull
request (it is a full Release build of the app): 2026-12-07, `debugDropFiles` (#76484) stopped every benchmark of the
tip. This reads the conditions around each `func debug…` and each `.debug…(` call under
Packages/macOS/CmuxNext/Sources and fails when a call that a bench build compiles has no declaration a bench build
compiles. It parses `#if` lines only; it is no compiler, and a name it cannot place is left alone.
"""

from __future__ import annotations

import os, re, sys, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = os.path.join(ROOT, "Packages", "macOS", "CmuxNext", "Sources")
DECLARED = re.compile(r"\bfunc\s+(debug[A-Z]\w*)\s*[(<]")
CALLED = re.compile(r"\.(debug[A-Z]\w*)\s*\(")


def in_bench(condition: str) -> bool:
    """Whether a `#if` condition can hold in a bench build (Release, CMUX_BENCH_HOOKS set, DEBUG not) (pure).
    Only the two names matter; a condition with neither holds as far as this check knows."""
    text = condition.split("//")[0]
    if "CMUX_BENCH_HOOKS" in text:
        return not re.search(r"!\s*CMUX_BENCH_HOOKS", text) or "||" in text
    if re.search(r"(?<![!\w])DEBUG\b", text):
        return "||" in text and bool(re.sub(r"(?<![!\w])DEBUG\b|\|\||\s|[()]", "", text))
    return True


def scan(text: str):
    """(declared, called): each a list of (name, line number, compiled in a bench build) (pure)."""
    stack: list = []  # one bool per open #if: whether its current branch can hold in a bench build
    declared, called = [], []
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("#if "):
            stack.append(in_bench(stripped[4:]))
            continue
        if stripped.startswith("#elseif "):
            if stack:
                stack[-1] = in_bench(stripped[8:])
            continue
        if stripped.startswith("#else"):
            if stack:
                stack[-1] = True  # the other branch: not ruled out by this check
            continue
        if stripped.startswith("#endif"):
            if stack:
                stack.pop()
            continue
        if stripped.startswith("//"):
            continue
        live = all(stack)
        declared += [(name, number, live) for name in DECLARED.findall(line)]
        called += [(name, number, live) for name in CALLED.findall(line)]
    return declared, called


def problems(files: dict) -> list:
    """The calls a bench build compiles whose every declaration is outside a bench build (pure). `files`: {path: text}."""
    bench_declared, declared_at, calls = set(), {}, []
    for path, text in files.items():
        declared, called = scan(text)
        for name, number, live in declared:
            declared_at.setdefault(name, []).append(f"{path}:{number}")
            if live:
                bench_declared.add(name)
        calls += [(name, f"{path}:{number}") for name, number, live in called if live]
    return sorted({f"{where}: .{name}() is compiled in a bench build, and its only declarations are DEBUG only "
                   f"({', '.join(declared_at[name][:3])}): give them `#if DEBUG || CMUX_BENCH_HOOKS`"
                   for name, where in calls if name in declared_at and name not in bench_declared})


class Rules(unittest.TestCase):
    def test_conditions(self):
        self.assertFalse(in_bench("DEBUG"))
        self.assertTrue(in_bench("DEBUG || CMUX_BENCH_HOOKS"))
        self.assertTrue(in_bench("CMUX_BENCH_HOOKS"))
        self.assertTrue(in_bench("!DEBUG"))
        self.assertTrue(in_bench("canImport(AppKit)"))
        self.assertFalse(in_bench("DEBUG && canImport(AppKit)"))
        self.assertTrue(in_bench("DEBUG || os(macOS)"))

    def test_the_fault_of_2026_12_07_is_caught_and_its_fix_passes(self):
        caller = "#if DEBUG || CMUX_BENCH_HOOKS\nfunc run() async { _ = await pane.debugDropFiles(paths: []) }\n#endif\n"
        broken = "extension V {\n}\n#if DEBUG\nextension V {\n    public func debugDropFiles(paths: [String]) async -> String? { nil }\n}\n#endif\n"
        found = problems({"Control/DebugAgentPane.swift": caller, "AgentPaneView+DropFocus.swift": broken})
        self.assertEqual(len(found), 1)
        self.assertIn("Control/DebugAgentPane.swift:2: .debugDropFiles()", found[0])
        fixed = broken.replace("#if DEBUG\n", "#if DEBUG || CMUX_BENCH_HOOKS\n")
        self.assertEqual(problems({"Control/DebugAgentPane.swift": caller, "AgentPaneView+DropFocus.swift": fixed}), [])

    def test_a_debug_only_caller_and_an_unknown_name_are_left_alone(self):
        caller = "#if DEBUG\nfunc run() { pane.debugOnly() ; other.debugElsewhere() }\n#endif\n"
        declared = "#if DEBUG\nfunc debugOnly() {}\n#endif\n"
        self.assertEqual(problems({"a.swift": caller, "b.swift": declared}), [])


class Tree(unittest.TestCase):
    def test_no_bench_call_of_a_debug_only_function(self):
        if not os.path.isdir(SOURCES):
            self.skipTest("no Packages/macOS/CmuxNext/Sources in this checkout")
        files = {}
        for folder, _dirs, names in os.walk(SOURCES):
            for name in names:
                if name.endswith(".swift"):
                    path = os.path.join(folder, name)
                    with open(path, encoding="utf-8", errors="replace") as handle:
                        files[os.path.relpath(path, ROOT)] = handle.read()
        found = problems(files)
        self.assertEqual(found, [], "\n" + "\n".join(found))


if __name__ == "__main__":
    unittest.main()
