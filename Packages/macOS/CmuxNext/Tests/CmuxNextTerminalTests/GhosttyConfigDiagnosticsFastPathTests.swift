@testable import CmuxNextTerminal
import Foundation
import Testing

struct GhosttyConfigDiagnosticsFastPathTests {
    @Test func snapshotInitPartitionsDiagnosticsInSinglePass() {
        let k1 = GhosttyConfigDiagnostic(kind: .key, name: "window-theme", file: "/a", line: 3)
        let inv1 = GhosttyConfigDiagnostic(kind: .invalid, name: "bad line 1")
        let a1 = GhosttyConfigDiagnostic(kind: .keybindAction, name: "new_split", file: "/a", line: 7)
        let inv2 = GhosttyConfigDiagnostic(kind: .invalid, name: "bad line 2")

        let snapshot = GhosttyConfigDiagnosticsSnapshot(diagnostics: [k1, inv1, a1, inv2])
        #expect(snapshot.keys.map(\.diagnostic) == [k1, a1])
        #expect(snapshot.keys.map(\.line) == [0, 1])
        #expect(snapshot.invalid == [inv1, inv2])
    }

    @Test func resolvedPathMemoizesRepeatedLookupsWithinSnapshot() {
        var cache: [String: String] = [:]
        var calls = 0
        let resolver: (String) -> String = { path in
            calls += 1
            return "/resolved" + path
        }

        let first = GhosttyConfigDiagnosticsSnapshot.resolvedPath("/etc/ghostty/config", cache: &cache, resolve: resolver)
        let second = GhosttyConfigDiagnosticsSnapshot.resolvedPath("/etc/ghostty/config", cache: &cache, resolve: resolver)
        let other = GhosttyConfigDiagnosticsSnapshot.resolvedPath("/etc/ghostty/extra", cache: &cache, resolve: resolver)

        #expect(first == "/resolved/etc/ghostty/config")
        #expect(second == first)
        #expect(other == "/resolved/etc/ghostty/extra")
        #expect(calls == 2)
    }
}
