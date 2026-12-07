import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
import Foundation
import Observation
import Testing

/// The chat header's watch (``AgentChatHeaderWatch``) observes only the state its own chat reads, with one
/// registration armed at a time (``SingleArmedTracking``): page reads while armed arm no extra watchers, and
/// one chat's change wakes that chat's header only at any session size.
@MainActor @Suite(.serialized)
struct ChatHeaderWakesDoNotGrowWithSessionTests {
    @Observable @MainActor
    final class Cell {
        var place: Data?
    }

    @MainActor final class Counts {
        var reads: [String: Int] = [:]
        var pushes = 0
        var total: Int { reads.values.reduce(0, +) }
    }

    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// One chat's observed header state change wakes that chat's header only.
    @Test(arguments: [200, 2_000])
    func oneChangeWakesOneHeader(chats: Int) async {
        let cells = (0..<chats).map { _ in Cell() }
        let counts = Counts()
        let watches = (0..<chats).map { index in
            let session = "s\(index)"
            let cell = cells[index]
            return AgentChatHeaderWatch(state: {
                counts.reads[session, default: 0] += 1
                var state = AgentPaneHeaderState()
                state.placeData = cell.place
                return state
            }, push: { _ in counts.pushes += 1 })
        }
        for watch in watches { watch.read() }
        await Self.drainMain()
        counts.reads = [:]
        counts.pushes = 0

        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) {
            cells[7].place = Data(#"{"state":"moving","n":1}"#.utf8)
        }
        await Self.drainMain()
        #expect(counts.reads.keys.sorted() == ["s7"])
        #expect(counts.total == 1)
        #expect(wakes.count == 1)
        #expect(counts.pushes == 1)
    }

    /// A page read while the header's registration is armed arms no other: reads never add watchers.
    @Test func pageReadsArmNoWatchers() async {
        let cell = Cell()
        let watch = AgentChatHeaderWatch(state: {
            var state = AgentPaneHeaderState()
            state.placeData = cell.place
            return state
        }, push: { _ in })
        watch.read()
        let before = watch.armings
        for _ in 0..<50 { watch.read() }
        #expect(watch.armings == before)
        cell.place = Data(#"{"state":"moving","n":1}"#.utf8)
        await Self.drainMain()
        #expect(watch.armings == before + 1, "a change re-arms once")
    }
}
