import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ThemeEdgeViewCacheTests {
    @Test func cachesStrokeColorAcrossRepeatedIdenticalWritesAndAppearancePasses() {
        _ = NSApplication.shared
        let edge = ThemeEdgeView(cornerRadius: 10)
        var applies = 0
        edge.onApplyStrokeColor = { applies += 1 }

        let lightInk = NSColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.3)
        let darkInk = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 0.3)

        edge.color = lightInk
        #expect(applies == 1)
        edge.color = NSColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.3)
        edge.viewDidChangeEffectiveAppearance()
        #expect(applies == 1)

        edge.color = darkInk
        #expect(applies == 2)
        edge.color = darkInk
        edge.viewDidChangeEffectiveAppearance()
        #expect(applies == 2)
    }
}
