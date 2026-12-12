import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
import Foundation
import Testing

/// The pool's journal (`debug.new_tab state`, "events") says why a Cmd-T found no ready page: a bench reads it after
/// the press, instead of guessing from timings. Besides what the queue did (made, taken, dry, recycled, refused,
/// dropped: `AgentPaneSpareJournalTests`), the pool notes how long each make held the main thread, why a warm that
/// wanted a page made none, and a page that was handed out before it had painted.
///
/// The rig is `NewTabSparePressureTests`' (a pool of a window's own, inert pages standing in for WebKit's).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct NewTabSpareJournalNotesTests {
    private static func lines(_ pool: NewTabSparePool, _ prefix: String) -> [String] {
        pool.slot.journal.lines.filter { $0.hasPrefix(prefix) }
    }

    @Test func aMakeIsNotedWithItsMainThreadTimeBeforeThePageItParked() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let lines = rig.pool.slot.journal.lines
            let make = try #require(lines.firstIndex { $0.hasPrefix("make ms ") }, "no make in the journal: \(lines)")
            let made = try #require(lines.firstIndex { $0.hasPrefix("made@") }, "no parked page in the journal: \(lines)")
            #expect(make < made, "the make's time is noted after its page: \(lines)")
            #expect(Self.lines(rig.pool, "no make").isEmpty, "a warm that made its page noted a reason for none: \(lines)")
            #expect(Self.lines(rig.pool, "slow make").isEmpty, "an inert page's make was noted as slow: \(lines)")
        }
    }

    @Test func aWarmThatMakesNoPageUnderMemoryPressureSaysSo() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let (pool, source) = (rig.pool, rig.source)
            source.level = .warning
            source.send(.warning)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure did not drop the spare")
            #expect(Self.lines(pool, "dropped@").count == 1, "the drop is not in the journal: \(pool.slot.journal.lines)")

            #expect(rig.cmdT() == nil, "a Cmd-T under memory pressure found a spare")
            #expect(Self.lines(pool, "dry@").count == 1, "the Cmd-T that found none is not in the journal: \(pool.slot.journal.lines)")
            // Its warm reads the level again, which is still a warning: no page, and the reason.
            await NewTabSparePressureTests.until { !Self.lines(pool, "no make: memory pressure").isEmpty }
            #expect(Self.lines(pool, "no make: memory pressure").count == 1, "the journal does not say why no page was made: \(pool.slot.journal.lines)")
        }
    }

    @Test func aPageHandedOutBeforeItPaintedIsNoted() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let pool = rig.pool
            // The parked page had painted: its handout is one line.
            let painted = try #require(rig.cmdT(), "fixture: no spare for the first Cmd-T")
            #expect(painted.model.hasPainted)
            #expect(Self.lines(pool, "taken unpainted").isEmpty, "a painted page's handout was noted as unpainted: \(pool.slot.journal.lines)")

            // The next one is taken while it still loads: an inert page that never reports a paint.
            let html = FileManager.default.temporaryDirectory.appending(path: "spare-journal-\(UUID().uuidString.prefix(8)).html")
            try Data("<html><body>New Tab spare fixture, loading</body></html>".utf8).write(to: html)
            defer { try? FileManager.default.removeItem(at: html) }
            let made = rig.record.made.count
            pool.makeSpare = { page in
                let model = AgentPaneModel(host: pool.services.agentTabs.host, newTab: page)
                guard let view = AgentPaneView(model: model, source: .bundled(html)) else { return nil }
                rig.record.made.append(view)
                return view
            }
            await NewTabSparePressureTests.until { rig.record.made.count > made && pool.spare != nil }
            let loading = try #require(rig.cmdT(), "fixture: no spare for the second Cmd-T (\(rig.record.made.count - made) made)")
            #expect(!loading.model.hasPainted, "fixture: the second page had painted")
            #expect(Self.lines(pool, "taken unpainted").count == 1, "the handout of a page that had not painted is not noted: \(pool.slot.journal.lines)")
        }
    }
}
