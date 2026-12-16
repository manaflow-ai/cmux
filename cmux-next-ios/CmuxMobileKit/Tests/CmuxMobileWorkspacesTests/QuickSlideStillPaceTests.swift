// The dock's stills are iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxTabsKit

/// Aziz, 2026-12-05 (a screen recording of a streaming chat): the page stood for 3 to 5 frames and
/// jumped, again and again, for as long as the agent streamed. The dock drew the streaming tab's
/// still (a layout and a drawing of the whole page on the main thread, 80 to 110 ms) every 0.6 s.
/// A card that keeps changing is now drawn less and less often, and a tab the person leaves is
/// still drawn at once. The tab on screen, where its page can be copied from the screen (a chat),
/// is not drawn for its card's changes at all.
@MainActor @Suite(.serialized) struct QuickSlideStillPaceTests {
    @Observable final class Counter { var value = 0 }

    struct Card: View {
        let counter: Counter
        var body: some View {
            ZStack {
                Color.black
                Text("\(counter.value)").font(.largeTitle).foregroundStyle(.white)
            }
        }
    }

    private static let layout = QuickSlidePreviewStore.Layout(page: CGSize(width: 200, height: 300), card: CGSize(width: 100, height: 150),
                                                              scale: 1, dark: true, typeSize: .large)

    private func until(_ seconds: Double, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// The time a store made with it (`clock:`) keeps its pace on: moved only by ``frames(_:_:seconds:each:until:)``.
    final class FrameClock { var now: CFTimeInterval = 1000 }

    /// `seconds` of frames, 60 a second, on `clock`'s time: the clock moves a frame, `each` runs (a
    /// card's change), and the store takes the frame its display link would have had. Between two
    /// frames the main actor runs what waits on it (the card's watch). It stops early once `done`.
    private func frames(_ store: QuickSlidePreviewStore, _ clock: FrameClock, seconds: Double,
                        each: () -> Void = {}, until done: () -> Bool = { false }) async throws {
        for _ in 0 ..< Int(seconds * 60) where !done() {
            clock.now += 1.0 / 60
            each()
            store.frame()
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// It counts drawings over 4 s of wall clock and waits 1.5 s for the left tab's drawing, so it runs alone
    /// (`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py): in the main pass of a whole kit, beside the
    /// other `@MainActor` suites of CmuxMobileWorkspacesTests, the left tab was not drawn within 1.5 s ("renders 2,
    /// before 2"), and alone it passed at the tip (T54).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "times drawings on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func aCardThatKeepsChangingIsDrawnLessAndLessOften() async throws {
        let counter = Counter()
        let store = QuickSlidePreviewStore(notifications: NotificationCenter())
        let tab = TabsKitTab(id: "streaming", kind: "agent", title: "Chat", address: .placeholder("Chat"))
        store.sync([tab], active: tab.id, layout: Self.layout) { _ in AnyView(Card(counter: counter)) }
        try await until(10) { store.renders >= 1 }
        try #require(store.renders >= 1, "the still is drawn when its tab joins the pane")
        let first = store.renders
        // A streaming chat: its card changes every frame or two for four seconds.
        let end = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < end {
            counter.value += 1
            try await Task.sleep(for: .milliseconds(30))
        }
        let streamed = store.renders - first
        // Every 0.5 s was 7 or 8 drawings; doubling waits (1 s, 2 s, 4 s) is 2 or 3.
        #expect(streamed <= 4, "a card that changed for 4 s was drawn \(streamed) times")
        // The person leaves the tab: its still is drawn at once, not after the wait it had grown to.
        let before = store.renders
        store.refresh(tab.id)
        try await until(2) { store.renders > before }
        #expect(store.renders > before, "a tab that is left is drawn within 2 s (after the slide to the next one)")
    }

    /// A streaming chat in a tab beside the one on screen: its title changes with each turn of the
    /// answer, and each change was a new still at once (the wait was let go), every 0.5 s for as
    /// long as it streamed. The wait now grows as it does for the card's own changes, and leaving
    /// a tab still draws it at once. Wall clock, so it runs alone as the test above does.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "times drawings on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func aTabBesideTheOneOnScreenWhoseTitleKeepsChangingIsDrawnLessAndLessOften() async throws {
        // The kept wait is behind the developer switch `tabs.hiddenPause` (off by default).
        UserDefaults.standard.set(TabsKitDevSwitch.on, forKey: TabsKitDevSwitch.hiddenPauseKey)
        defer { UserDefaults.standard.removeObject(forKey: TabsKitDevSwitch.hiddenPauseKey) }
        let store = QuickSlidePreviewStore(notifications: NotificationCenter())
        let onScreen = TabsKitTab(id: "reading", kind: "agent", title: "Reading", address: .placeholder("Reading"))
        var streaming = TabsKitTab(id: "streaming", kind: "agent", title: "Chat", address: .placeholder("Chat"))
        let make: @MainActor (TabsKitTab) -> AnyView = { _ in AnyView(Card(counter: Counter())) }
        store.sync([onScreen, streaming], active: onScreen.id, layout: Self.layout, capturable: { _ in true }, make: make)
        try await until(10) { store.stills[streaming.id] != nil }
        try #require(store.stills[streaming.id] != nil, "the tab beside the one on screen is drawn when it joins the pane")
        #expect(store.stills[onScreen.id] == nil, "the tab on screen is never drawn while it is on screen")
        let first = store.renders
        // A turn every 0.3 s for four seconds, each with its own title.
        let end = ContinuousClock.now + .seconds(4)
        var turn = 0
        while ContinuousClock.now < end {
            turn += 1
            streaming.title = "Chat, turn \(turn)"
            store.sync([onScreen, streaming], active: onScreen.id, layout: Self.layout, capturable: { _ in true }, make: make)
            try await Task.sleep(for: .milliseconds(300))
        }
        let streamed = store.renders - first
        // Every 0.5 s was 7 or 8 drawings; doubling waits (1 s, 2 s, 4 s) is 2 or 3.
        #expect(streamed <= 4, "a tab whose title changed for 4 s was drawn \(streamed) times")
        let before = store.renders
        store.refresh(streaming.id)
        try await until(2) { store.renders > before }
        #expect(store.renders > before, "a tab that is left is drawn within 2 s (after the slide to the next one)")
    }

    /// The tab on screen, where its page can be copied from the screen (a chat): its card's changes
    /// draw nothing at all, the dock's picture comes from the screen, and the still is built again
    /// after the tab is left. Its frames and time are the test's (`FrameClock`): in a whole kit's run,
    /// beside the other `@MainActor` suites, the display link and a 10 s wall-clock wait drew no
    /// still of the other tab (`store.stills[other.id] != nil`, cmux#85266).
    @Test func theTabOnScreenIsNeverDrawnAgainBecauseItsCardChanged() async throws {
        let counter = Counter()
        let clock = FrameClock()
        let store = QuickSlidePreviewStore(notifications: NotificationCenter(), clock: { clock.now })
        let tab = TabsKitTab(id: "streaming", kind: "agent", title: "Chat", address: .placeholder("Chat"))
        let other = TabsKitTab(id: "other", kind: "agent", title: "Other", address: .placeholder("Other"))
        let make: @MainActor (TabsKitTab) -> AnyView = { tab in
            tab.id == "streaming" ? AnyView(Card(counter: counter)) : AnyView(Card(counter: Counter()))
        }
        store.sync([tab, other], active: tab.id, layout: Self.layout, capturable: { _ in true }, make: make)
        // PROBE: another suite holds the main run loop out of its default mode (a scroll's
        // tracking mode) for 11 s; main-actor work still runs, a default-mode display link does not.
        func holdTracking() {
            let end = Date().addingTimeInterval(11)
            let keep = Timer(timeInterval: 0.05, repeats: true) { _ in }
            RunLoop.main.add(keep, forMode: .tracking)
            while Date() < end { _ = RunLoop.main.run(mode: .tracking, before: end) }
            keep.invalidate()
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { holdTracking() } }
        try await frames(store, clock, seconds: 10, until: { store.stills[other.id] != nil })
        try #require(store.stills[other.id] != nil, "the other tab's still is drawn when it joins the pane (\(store.summary))")
        // Not the tab on screen, not even its first still: drawn as the chat opened, it stalled the open.
        #expect(store.stills[tab.id] == nil)
        let first = store.renders
        try await frames(store, clock, seconds: 3, each: { counter.value += 1 })
        #expect(store.renders == first, "the tab on screen was drawn \(store.renders - first) times while its card changed")

        // Its title changes with each turn of the answer (as its loading state does): no drawing
        // either. Each one was 70 to 90 ms of the frames the reader scrolled.
        var titled = tab
        for turn in 1...4 {
            titled.title = "Chat, turn \(turn)"
            store.sync([titled, other], active: tab.id, layout: Self.layout, capturable: { _ in true }, make: make)
            try await frames(store, clock, seconds: 0.7)
        }
        #expect(store.renders == first, "the tab on screen was drawn \(store.renders - first) times while its title changed")

        // The dock opens over it: one picture of the screen, no drawing of the card.
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: Self.layout.page)
            let page = UILabel(frame: window.bounds)
            page.text = "On screen"
            page.textColor = .white
            page.backgroundColor = .systemBlue
            window.addSubview(page)
            window.isHidden = false
            window.layoutIfNeeded()
            store.screen = page
            store.captureActive()
            #expect(store.captures == 1)
            #expect(store.renders == first, "a picture of the screen draws no card")
            window.isHidden = true
        }

        // The person moves to the other tab: the one left is built again, with what it shows now.
        store.sync([tab, other], active: other.id, layout: Self.layout, capturable: { _ in true }, make: make)
        store.refresh(tab.id)
        try await frames(store, clock, seconds: QuickSlidePreviewStore.afterCapture + 2, until: { store.renders > first })
        #expect(store.renders > first, "a tab that is left is drawn again")
    }

    @Test func theWaitDoublesWhileACardKeepsChangingAndEndsWhenItIsQuiet() {
        var wait = QuickSlidePreviewStore.minInterval
        var waits: [Double] = []
        for _ in 0 ..< 6 {
            wait = QuickSlidePreviewStore.interval(after: 0.01, current: wait)
            waits.append(wait)
        }
        #expect(waits == [1, 2, 4, 8, 8, 8])
        #expect(QuickSlidePreviewStore.interval(after: 20, current: 8) == QuickSlidePreviewStore.minInterval)
    }
}
#endif
