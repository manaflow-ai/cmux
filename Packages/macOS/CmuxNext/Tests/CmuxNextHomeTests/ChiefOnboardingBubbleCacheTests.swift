import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct ChiefOnboardingBubbleCacheTests {
    @Test func bubbleCachesStyleMeasurementAndPathAcrossRepeatedPasses() {
        let bubble = HomeChiefOnboardingBubble(outgoing: false)
        bubble.appearance = NSAppearance(named: .darkAqua)
        bubble.text = "Hello Chief"
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        let afterFirst = bubble.restyleBuildCount
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        #expect(bubble.restyleBuildCount == afterFirst)

        let sizeA = bubble.size(maxWidth: 240)
        let sizeB = bubble.size(maxWidth: 240)
        #expect(sizeA == sizeB)
        #expect(bubble.textMeasureCount == 1)

        bubble.frame = NSRect(origin: .zero, size: sizeA)
        bubble.layout()
        let pathsAfterFirst = bubble.pathBuildCount
        bubble.layout()
        #expect(bubble.pathBuildCount == pathsAfterFirst)

        bubble.appearance = NSAppearance(named: .aqua)
        bubble.viewDidChangeEffectiveAppearance()
        #expect(bubble.restyleBuildCount == afterFirst + 1)
    }
}
