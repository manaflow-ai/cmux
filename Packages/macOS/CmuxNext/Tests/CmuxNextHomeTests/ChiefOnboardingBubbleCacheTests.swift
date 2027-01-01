import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct ChiefOnboardingBubbleCacheTests {
    @Test func bubbleReusesAttributedStringWhenColorMatchesAndRebuildsOnAppearanceChange() {
        let bubble = HomeChiefOnboardingBubble(outgoing: false)
        bubble.appearance = NSAppearance(named: .darkAqua)
        bubble.text = "Hello Chief"
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        let firstAttributed = bubble.attributed
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        #expect(bubble.attributed === firstAttributed)

        bubble.appearance = NSAppearance(named: .aqua)
        bubble.viewDidChangeEffectiveAppearance()
        #expect(bubble.attributed !== firstAttributed)
    }
}
