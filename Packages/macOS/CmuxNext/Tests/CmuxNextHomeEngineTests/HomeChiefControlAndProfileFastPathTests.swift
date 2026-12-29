import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct HomeChiefControlAndProfileFastPathTests {
    @Test func controlBarCachesFillStateAndRedrawKey() throws {
        let bar = HomeChiefComputerControlBar()
        bar.viewDidChangeEffectiveAppearance()
        let fill = try #require(bar.appliedFillKey)
        bar.viewDidChangeEffectiveAppearance()
        #expect(bar.appliedFillKey == fill)

        bar.redraw()
        let key1 = try #require(bar.appliedRedrawInputKey)
        #expect(!key1.hasSource)
        bar.redraw()
        #expect(bar.appliedRedrawInputKey == key1)
    }

    @Test func profileViewUsesZeroAllocShapeKeyAndControlKey() throws {
        let profile = HomeChiefProfileView()
        profile.name = { "Chief" }
        profile.place = { "This Mac" }
        let shape1 = try #require(profile.shownShape)

        var resizes = 0
        profile.onResize = { resizes += 1 }
        profile.refresh()
        #expect(profile.shownShape == shape1)
        #expect(resizes == 0)

        var makeCalls = 0
        profile.follow(agent: nil, machine: nil) { _, _ in
            makeCalls += 1
            return nil
        }
        #expect(profile.controlKey == nil)
        #expect(makeCalls == 0)
    }
}
