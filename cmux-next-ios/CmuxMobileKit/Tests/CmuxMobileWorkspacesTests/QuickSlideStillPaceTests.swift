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
/// still drawn at once.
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

    @Test func aCardThatKeepsChangingIsDrawnLessAndLessOften() async throws {
        let counter = Counter()
        let store = QuickSlidePreviewStore()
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
        try await until(1.5) { store.renders > before }
        #expect(store.renders > before, "a tab that is left is drawn within 1.5 s")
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
