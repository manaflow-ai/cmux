@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
@Suite struct CEFChatRendererRecycleTests {
    private let mb = 1 << 20

    @Test func onUnlessZero() {
        #expect(CEFChatRendererRecycle.isEnabled([CEFChatRendererRecycle.environmentKey: "1"]))
        #expect(!CEFChatRendererRecycle.isEnabled([CEFChatRendererRecycle.environmentKey: "0"]))
        #expect(CEFChatRendererRecycle.isEnabled([CEFChatRendererRecycle.environmentKey: "true"]))
        #expect(CEFChatRendererRecycle.isEnabled([:]))
    }

    @Test func boundIsTwiceTheBaselineClampedBetweenFloorAndCeiling() {
        #expect(CEFChatRendererRecycle.bound(baseline: 100 * mb) == 228 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: 128 * mb) == 256 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: 150 * mb) == 300 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: 256 * mb) == 512 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: 300 * mb) == 556 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: 739 * mb) == 995 * mb)
        #expect(CEFChatRendererRecycle.bound(baseline: -1) == 128 * mb)
    }

    @Test func thePersonIsAwayAfterThirtyQuietSecondsOrWithTheAppInactive() {
        #expect(!CEFChatRendererRecycle.personIdle(secondsSinceInput: 29.9, appActive: true))
        #expect(CEFChatRendererRecycle.personIdle(secondsSinceInput: 30, appActive: true))
        #expect(CEFChatRendererRecycle.personIdle(secondsSinceInput: 0, appActive: false))
    }

    @Test func firstSightRecordsABaselineAtMostAFreshRenderer() {
        var state = CEFChatRendererRecycle()
        let now = ContinuousClock.now
        // Seen first at 675 MB: its baseline is a fresh renderer's 128 MB, so 675 >= 256 is due at once.
        do { let due = state.isDue(renderer: 7, resident: 675 * mb, now: now, live: [7]); #expect(due) }
        // Seen first small: the baseline is what it holds.
        do { let due = state.isDue(renderer: 8, resident: 120 * mb, now: now, live: [7, 8]); #expect(!due) }
        do { let due = state.isDue(renderer: 8, resident: 247 * mb, now: now, live: [7, 8]); #expect(!due) }
        do { let due = state.isDue(renderer: 8, resident: 248 * mb, now: now, live: [7, 8]); #expect(due) }
    }

    @Test func oneRecycleInTenMinutesForEveryRenderer() {
        var state = CEFChatRendererRecycle()
        let start = ContinuousClock.now
        do { let due = state.isDue(renderer: 7, resident: 700 * mb, now: start, live: [7]); #expect(due) }
        state.recycled(at: start)
        // The fresh renderer comes back under a new client id: the cooldown still holds.
        do { let due = state.isDue(renderer: 9, resident: 700 * mb, now: start + .seconds(599), live: [9]); #expect(!due) }
        do { let due = state.isDue(renderer: 9, resident: 700 * mb, now: start + .seconds(600), live: [9]); #expect(due) }
    }

    @Test func anAbortedTryWaitsTwoMinutes() {
        var state = CEFChatRendererRecycle()
        let start = ContinuousClock.now
        state.aborted(at: start)
        do { let due = state.isDue(renderer: 7, resident: 700 * mb, now: start + .seconds(119), live: [7]); #expect(!due) }
        do { let due = state.isDue(renderer: 7, resident: 700 * mb, now: start + .seconds(120), live: [7]); #expect(due) }
    }

    @Test func settledSizeIsTheNextBaselineAndDeadRenderersAreForgotten() {
        var state = CEFChatRendererRecycle()
        let now = ContinuousClock.now
        state.settled(renderer: 9, resident: 160 * mb)
        do { let due = state.isDue(renderer: 9, resident: 319 * mb, now: now, live: [9]); #expect(!due) }
        do { let due = state.isDue(renderer: 9, resident: 320 * mb, now: now, live: [9]); #expect(due) }
        // Gone from the live set, then seen again: a new first sight.
        _ = state.isDue(renderer: 10, resident: 100 * mb, now: now, live: [10])
        do { let due = state.isDue(renderer: 9, resident: 256 * mb, now: now, live: [9, 10]); #expect(due) }
    }

    @Test func recyclesWhenEveryPageIsASpareOrAnIdleChat() {
        let pages: [CEFChatRendererRecycle.Page] = [.spare, .idleChat(key: "a", shown: true), .idleChat(key: "b", shown: false), .spare]
        #expect(CEFChatRendererRecycle.decide(pages, personIdle: true, shuttingDown: false) == .recycle(release: ["a", "b"], show: ["a"]))
    }

    @Test func onePageThatKeepsItLeavesTheRenderer() {
        let pages: [CEFChatRendererRecycle.Page] = [.idleChat(key: "a", shown: true), .keeps("agentBusy"), .spare]
        #expect(CEFChatRendererRecycle.decide(pages, personIdle: true, shuttingDown: false) == .skip("agentBusy"))
    }

    @Test func noRecycleWhileThePersonIsHereOrTheAppQuits() {
        let pages: [CEFChatRendererRecycle.Page] = [.idleChat(key: "a", shown: true)]
        #expect(CEFChatRendererRecycle.decide(pages, personIdle: false, shuttingDown: false) == .skip("the person is using the app"))
        #expect(CEFChatRendererRecycle.decide(pages, personIdle: true, shuttingDown: true) == .skip("shutting down"))
    }

    @Test func onlySparesStillRecycles() {
        // Only spares left (the New Tab spare, the reserved Cmd-N page): the released chats' memory is still there.
        #expect(CEFChatRendererRecycle.decide([.spare, .spare], personIdle: true, shuttingDown: false) == .recycle(release: [], show: []))
        #expect(CEFChatRendererRecycle.decide([.spare, .spare], personIdle: false, shuttingDown: false) == .skip("the person is using the app"))
        #expect(CEFChatRendererRecycle.decide([], personIdle: true, shuttingDown: false) == .skip("no page"))
    }

    @Test func tabPagesFollowTheHiddenPagePolicy() {
        #expect(CEFChatRendererRecycle.tabPage(key: "n", newTab: true, reservedUntouched: true, exemption: nil, shown: false) == .spare)
        #expect(CEFChatRendererRecycle.tabPage(key: "n", newTab: true, reservedUntouched: false, exemption: nil, shown: false) == .keeps("a New Tab page"))
        #expect(CEFChatRendererRecycle.tabPage(key: "c", newTab: false, reservedUntouched: false, exemption: "agentTurnsUnknown", shown: true) == .keeps("agentTurnsUnknown"))
        #expect(CEFChatRendererRecycle.tabPage(key: "c", newTab: false, reservedUntouched: false, exemption: nil, shown: true) == .idleChat(key: "c", shown: true))
    }

    /// Leo, 2026-11-29: "every now and then the entire chat re-renders". A chat he only reads (no input for 30 s)
    /// is in sight: it keeps the renderer, so the recycle waits until it is out of sight and never rebuilds it.
    @Test func aChatInSightDefersTheRecycle() {
        let reading = CEFChatRendererRecycle.tabPage(key: "c", newTab: false, reservedUntouched: false, exemption: nil, shown: true, inSight: true)
        #expect(reading == .keeps(CEFChatRendererRecycle.inSightReason))
        let idleAway = CEFChatRendererRecycle.personIdle(secondsSinceInput: 120, appActive: false)
        #expect(CEFChatRendererRecycle.decide([reading, .idleChat(key: "b", shown: false)], personIdle: idleAway, shuttingDown: false)
            == .skip(CEFChatRendererRecycle.inSightReason))
        // Out of sight (an occluded or miniaturized window): still recycled, and built again after.
        let covered = CEFChatRendererRecycle.tabPage(key: "c", newTab: false, reservedUntouched: false, exemption: nil, shown: true, inSight: false)
        #expect(CEFChatRendererRecycle.decide([covered], personIdle: true, shuttingDown: false) == .recycle(release: ["c"], show: ["c"]))
    }

    @Test func compressedRendererFootprintCountsTowardRecycleBound() {
        // Hidden renderer on macOS with compressed pages: 95 MB RSS, 1516 MB physical footprint.
        let measured = ChromiumHelperProcess.memoryBytes(resident: UInt64(95 * mb), footprint: UInt64(1516 * mb))
        #expect(measured == 1516 * mb)
        var state = CEFChatRendererRecycle()
        let due = state.isDue(renderer: 81, resident: measured, now: .now, live: [81])
        #expect(due)
        // When resident exceeds footprint, the larger value is still used.
        #expect(ChromiumHelperProcess.memoryBytes(resident: UInt64(600 * mb), footprint: UInt64(400 * mb)) == 600 * mb)
    }

    @Test func perRendererSkipsAllowCheckingOtherChatRenderersAndSettledPicksFreshRenderer() {
        #expect(CEFChatRendererRecycle.isPerRendererSkip(CEFChatRendererRecycle.inSightReason))
        #expect(CEFChatRendererRecycle.isPerRendererSkip("agentBusy"))
        #expect(CEFChatRendererRecycle.isPerRendererSkip("a New Tab page"))
        #expect(!CEFChatRendererRecycle.isPerRendererSkip("shutting down"))
        #expect(!CEFChatRendererRecycle.isPerRendererSkip("the person is using the app"))
        // Recycling renderer 32 while renderer 6 stays alive: fresh renderer 99 is selected, never 6.
        #expect(CEFChatRendererRecycle.settledRenderer(live: [6, 99], before: [6, 32]) == 99)
        // If no fresh renderer spawned yet and another old renderer still lives, do not corrupt its baseline.
        #expect(CEFChatRendererRecycle.settledRenderer(live: [6], before: [6, 32]) == nil)
        // Single-renderer fallback still settles when only one renderer exists.
        #expect(CEFChatRendererRecycle.settledRenderer(live: [6], before: [6]) == 6)
    }

    @Test func highSettledBaselineTracksLowWaterMarkAndCapsAllowedGrowth() {
        var state = CEFChatRendererRecycle()
        let now = ContinuousClock.now
        // Cold-hydration spike settles high (739 MB): growth is capped at +256 MB (995 MB), not 2x (1478 MB).
        state.settled(renderer: 15, resident: 739 * mb)
        do { let due = state.isDue(renderer: 15, resident: 994 * mb, now: now, live: [15]); #expect(!due) }
        do { let due = state.isDue(renderer: 15, resident: 995 * mb, now: now, live: [15]); #expect(due) }
        // Once GC or hidden-tab release lowers the renderer to 350 MB, the baseline lowers to 350 MB (bound 606 MB).
        do { let due = state.isDue(renderer: 15, resident: 350 * mb, now: now, live: [15]); #expect(!due) }
        do { let due = state.isDue(renderer: 15, resident: 605 * mb, now: now, live: [15]); #expect(!due) }
        do { let due = state.isDue(renderer: 15, resident: 606 * mb, now: now, live: [15]); #expect(due) }
    }
}
