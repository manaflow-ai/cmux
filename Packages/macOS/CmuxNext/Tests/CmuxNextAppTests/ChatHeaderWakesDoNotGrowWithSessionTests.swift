import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
import Foundation
import Observation
import Testing

/// A chat header's watch (``AgentChatHeaderWatch``) observes only what its own chat's header state reads. One chat's
/// change must wake that chat's header only, never every open chat's: whole-store reads woke every header on each change,
/// and each woken header's own reads woke the others again, up to N² header reads per change in a 1,451-chat session.
/// Counted, never timed: the header reads one change costs at 200 chats and at 2,000 must be the same small number.
///
/// The Cloud v1 place and evacuate reads this suite first drove (`CmuxNextCloudPlace`) went with Cloud v1 (#76577); each
/// chat here is a plain observable model, which is what the watch sees of any per-chat store.
@MainActor @Suite(.serialized)
struct ChatHeaderWakesDoNotGrowWithSessionTests {
    /// The chat whose state changes; every other chat must stay asleep.
    nonisolated static let target = 7

    /// One chat's header inputs, as the app's per-chat stores hold them.
    @MainActor @Observable final class Chat {
        var pinned = false
        var lit: [String] = []
    }

    /// Each header's state reads and pushes, counted.
    @MainActor final class Counts {
        var reads: [Int: Int] = [:]
        var pushes = 0
        var total: Int { reads.values.reduce(0, +) }
    }

    @MainActor struct Rig {
        let chats: [Chat]
        let counts: Counts
        let watches: [AgentChatHeaderWatch]
    }

    /// `count` open chats, each with its header's watch armed as the app wires it (AgentTabs+Header.swift).
    private static func rig(chats count: Int) async -> Rig {
        let chats = (0..<count).map { _ in Chat() }
        let counts = Counts()
        let watches = chats.enumerated().map { index, chat in
            AgentChatHeaderWatch(state: {
                counts.reads[index, default: 0] += 1
                var state = AgentPaneHeaderState()
                state.pinned = chat.pinned
                state.lit = chat.lit
                return state
            }, push: { _ in counts.pushes += 1 })
        }
        for watch in watches { watch.read() }
        await drainMain()
        counts.reads = [:]
        counts.pushes = 0
        return Rig(chats: chats, counts: counts, watches: watches)
    }

    /// Lets the main actor run what is queued: a fixed number of yields.
    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// One chat's change wakes that chat's header only, once, and pushes once.
    @Test(arguments: [200, 2_000])
    func oneChangeWakesOneHeader(chats: Int) async {
        let rig = await Self.rig(chats: chats)
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { rig.chats[Self.target].pinned = true }
        await Self.drainMain()
        #expect(rig.counts.reads.keys.sorted() == [Self.target])
        #expect(rig.counts.total == 1)
        #expect(wakes.count == 1)
        #expect(rig.counts.pushes == 1)
    }

    /// Changes to two chats wake those two headers, each once: the cost follows the changes, not the session's size.
    @Test(arguments: [200, 2_000])
    func twoChangesWakeTwoHeaders(chats: Int) async {
        let rig = await Self.rig(chats: chats)
        rig.chats[Self.target].lit = ["build"]
        rig.chats[Self.target + 1].pinned = true
        await Self.drainMain()
        #expect(rig.counts.reads.keys.sorted() == [Self.target, Self.target + 1])
        #expect(rig.counts.total == 2)
        #expect(rig.counts.pushes == 2)
    }

    /// A page read while the header's registration is armed arms no other: reads never add watchers.
    @Test func pageReadsArmNoWatchers() async {
        let rig = await Self.rig(chats: 20)
        let watch = rig.watches[Self.target]
        let before = watch.armings
        for _ in 0..<50 { watch.read() }
        #expect(watch.armings == before)
        rig.chats[Self.target].lit = ["build"]
        await Self.drainMain()
        #expect(watch.armings == before + 1, "a change re-arms once")
    }
}
