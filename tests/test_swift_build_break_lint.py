"""scripts/ci/swift_build_break_lint.py: each rule is replayed on the break that taught it.

Every fixture below is cut down from a culprit commit on feat-cmux-next that turned the
NEXT nightly's compile red, next to the fix that made it compile again:

  public-uses-internal-import  #74425 (d7fdd199dc97 -> 60aeac923d7a, ReopenCoordinator)
                               #74112 (15aa2bdea394 -> 2861a6f8a7e6, AgentPaneMachineLink)
  deinit-isolation             #72807 (6af254ae6d53 -> f26044a4ac15, LiveResizeHoldingView)
  async-overload-in-async      #74123 (048b3dc7bf70 -> ce2965c8cbfa, TerminalComputerUsePreview)

The culprit must give a finding and the fix none, so a rule that stops catching its own
history fails here, not in the nightly.
"""
from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "swift_build_break_lint.py"
spec = importlib.util.spec_from_file_location("swift_build_break_lint", SCRIPT)
lint = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules[spec.name] = lint  # Python 3.12's @dataclass looks its module up here
spec.loader.exec_module(lint)

PACKAGE = """// swift-tools-version: 6.0
import PackageDescription
let settings: [SwiftSetting] = [.enableUpcomingFeature("InternalImportsByDefault")]
let package = Package(name: "Fixture", targets: [])
"""


class Tree:
    def __init__(self, files: dict[str, str]):
        self.dir = tempfile.TemporaryDirectory()
        self.root = Path(self.dir.name) / "Packages"
        (self.root / "Pkg").mkdir(parents=True)
        (self.root / "Pkg" / "Package.swift").write_text(PACKAGE)
        for rel, text in files.items():
            p = self.root / "Pkg" / "Sources" / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(textwrap.dedent(text))

    def lint(self, changed: list[str]) -> list:
        paths = [str(self.root / "Pkg" / "Sources" / c) for c in changed]
        return lint.run(root=str(self.root), index_root=str(self.root), changed=paths)

    def close(self):
        self.dir.cleanup()


ACTIONS = """
    public struct ActionWork: Sendable {}
    public struct ActionWorkFailure: Error {}
"""


def reopen(import_line: str) -> dict[str, str]:
    return {
        "Actions/ActionWork.swift": ACTIONS,
        "Daemon/ReopenCoordinator.swift": f"""
            {import_line}
            import Foundation

            public final class ReopenCoordinator {{
                public init() {{}}
                public func reopen(_ work: ActionWork) throws(ActionWorkFailure) {{}}
                func local(_ w: ActionWork) {{}}
            }}
        """,
    }


def machine_link(import_line: str) -> dict[str, str]:
    return {
        "AgentPane/AgentPaneMachineLink.swift": f"""
            {import_line}

            public final class AgentPaneMachineLink {{
                public nonisolated struct State: Equatable, Sendable {{
                    public var machine: String
                    public var retryAt: Date?
                    public init(machine: String, retryAt: Date? = nil) {{
                        self.machine = machine; self.retryAt = retryAt
                    }}
                }}
            }}
        """,
    }


def live_resize(base_deinit: str) -> dict[str, str]:
    return {
        "Design/LiveResizeHoldingView.swift": f"""
            public import AppKit

            open class LiveResizeHoldingView: NSView {{
                {base_deinit}
            }}
        """,
        "App/WorkspaceContentView.swift": """
            import AppKit
            import Design

            final class WorkspaceContentView: LiveResizeHoldingView {
                nonisolated deinit {}
            }
        """,
    }


def preview(call: str) -> dict[str, str]:
    return {
        "Terminal/TerminalComputerUsePreview.swift": f"""
            import AppKit

            final class Preview {{
                func fade(_ view: NSView) async {{
                    {call}
                }}
                func syncFade(_ view: NSView) {{
                    NSAnimationContext.runAnimationGroup {{ ctx in ctx.duration = 0.2 }}
                }}
            }}
        """,
    }


class ReplayTests(unittest.TestCase):
    def check(self, culprit: dict, fix: dict, changed: list[str], rule: str):
        bad, good = Tree(culprit), Tree(fix)
        try:
            found = bad.lint(changed)
            self.assertTrue(found, "culprit gave no finding")
            self.assertEqual({f.rule for f in found}, {rule})
            self.assertEqual(good.lint(changed), [])
        finally:
            bad.close()
            good.close()

    def test_74425_public_func_uses_internally_imported_module(self):
        self.check(reopen("import Actions"), reopen("public import Actions"),
                   ["Daemon/ReopenCoordinator.swift"], "public-uses-internal-import")

    def test_74112_public_property_in_nonisolated_struct_uses_internal_foundation(self):
        self.check(machine_link("import Foundation"), machine_link("public import Foundation"),
                   ["AgentPane/AgentPaneMachineLink.swift"], "public-uses-internal-import")

    def test_74919_observable_macro_on_public_class_needs_public_observation(self):
        def marks(imp):
            return {"Bridge/CloudTerminalMarks.swift": f"""
                {imp}
                @MainActor
                @Observable
                public final class CloudTerminalMarks {{
                    public init() {{}}
                }}
            """}
        self.check(marks("import Observation"), marks("public import Observation"),
                   ["Bridge/CloudTerminalMarks.swift"], "public-uses-internal-import")

    def test_72807_base_drops_nonisolated_deinit(self):
        # The culprit changed only the base class; the subclass that stops compiling is unchanged.
        self.check(live_resize(""), live_resize("nonisolated deinit {}"),
                   ["Design/LiveResizeHoldingView.swift"], "deinit-isolation")

    def test_74123_run_animation_group_in_async_code(self):
        self.check(
            preview("NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.2 }"),
            preview("NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.2 }, completionHandler: nil)"),
            ["Terminal/TerminalComputerUsePreview.swift"], "async-overload-in-async")


class PrecisionTests(unittest.TestCase):
    def test_generic_parameters_and_shift_operators_are_not_types(self):
        t = Tree({
            "Core/Ledger.swift": """
                import Foundation
                public final class Ledger<Record: Hashable & Sendable> {
                    public func put(_ r: Record) {}
                    public func saveFold<Failure: Sendable>(_ f: Failure?) {}
                    public var max: Int = 4 << 20
                    public static func < (a: Ledger, b: Ledger) -> Bool { true }
                }
            """,
        })
        try:
            self.assertEqual(t.lint(["Core/Ledger.swift"]), [])
        finally:
            t.close()

    def test_internal_declarations_may_use_internal_imports(self):
        t = Tree({"Actions/ActionWork.swift": ACTIONS, "Daemon/Use.swift": """
            import Actions
            struct Local { var work: ActionWork }
            public struct Shown { var work: ActionWork; public init() { work = ActionWork() } }
        """})
        try:
            self.assertEqual(t.lint(["Daemon/Use.swift"]), [])
        finally:
            t.close()

    def test_observable_class_is_fine_when_foundation_is_public(self):
        t = Tree({"Accounts/Conns.swift": """
            public import Foundation
            import Observation
            @MainActor @Observable
            public final class Conns { public init() {} }
        """})
        try:
            self.assertEqual(t.lint(["Accounts/Conns.swift"]), [])
        finally:
            t.close()

    def test_appkit_public_import_reexports_foundation_and_observation(self):
        t = Tree({"UI/Source.swift": """
            public import AppKit
            import Observation
            public protocol Source: AnyObject, Observable { var at: Date { get } }
        """})
        try:
            self.assertEqual(t.lint(["UI/Source.swift"]), [])
        finally:
            t.close()


if __name__ == "__main__":
    unittest.main()
