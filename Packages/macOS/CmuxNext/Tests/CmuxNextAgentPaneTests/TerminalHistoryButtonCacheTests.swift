import AppKit
@testable import CmuxNextAgentPane
import Testing

@Suite("TerminalHistoryButton cache")
@MainActor
struct TerminalHistoryButtonCacheTests {
    @Test func skipsIdenticalPlacementAndInvalidatesOnHostOrTrailingChange() {
        let source = TerminalHistorySource(key: "claude-code:test", cwd: nil)
        let button = TerminalHistoryButton(source: source, environment: nil) {}
        defer { button.discard() }

        var measures = 0
        button.onMeasurePlacement = { measures += 1 }

        let host = NSRect(x: 0, y: 0, width: 640, height: 300)
        let t1 = button.place(in: host, top: 0, trailing: 0)
        let t2 = button.place(in: host, top: 0, trailing: 0)
        #expect(t1 == t2)
        #expect(measures == 1)

        _ = button.place(in: NSRect(x: 0, y: 0, width: 320, height: 300), top: 0, trailing: 0)
        #expect(measures == 2)

        _ = button.place(in: NSRect(x: 0, y: 0, width: 320, height: 300), top: 0, trailing: 24)
        #expect(measures == 3)
    }
}
