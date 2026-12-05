import CmuxNextSettings
import Testing
@testable import CmuxNextAgentPane

@Suite struct ComposerMarkLogTests {
    private func mark(_ ms: Double, kind: String = "send") -> ComposerMarkLog.Mark {
        .init(kind: kind, milliseconds: ms, drawn: true, count: 0, bytes: 0, via: "other", sendEnabled: false)
    }

    @Test func keepsTheNewestMarksOldestFirst() {
        let log = ComposerMarkLog()
        for index in 0..<(ComposerMarkLog.capacity + 5) { log.record(mark(Double(index))) }
        let kept = log.recent(limit: 1_000)
        #expect(kept.count == ComposerMarkLog.capacity)
        #expect(kept.first?.milliseconds == 5)
        #expect(log.recent(limit: 2).map(\.milliseconds) == [Double(ComposerMarkLog.capacity + 3), Double(ComposerMarkLog.capacity + 4)])
    }

    @Test func aMarkReadsBackWithNoTextOrNames() {
        let log = ComposerMarkLog()
        log.record(.init(kind: "attach", milliseconds: 21.5, drawn: true, count: 2, bytes: 4_096, via: "drop", sendEnabled: true))
        guard case .object(let report) = log.report(limit: 10), case .array(let list)? = report["recent"],
              case .object(let first)? = list.first else { return #expect(Bool(false), "no recent list") }
        #expect(Set(first.keys) == ["kind", "ms", "drawn", "count", "bytes", "via", "send_enabled", "at_epoch_ms"])
        #expect(first["send_enabled"] == .bool(true))
        #expect(first["bytes"] == .number(4_096))
    }
}
