import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenSharingBarCacheTests {
    @Test func cachesTitleLayoutAcrossRepeatedUpdatesWithSameTitle() {
        let bar = MacScreenSharingBar()
        var titleLayouts = 0
        bar.onLayoutTitle = { titleLayouts += 1 }

        bar.update(title: "iPhone 16 Pro is viewing") {}
        #expect(titleLayouts == 1)

        // Repeated updates with the same title skip redundant layoutSubtreeIfNeeded passes.
        bar.update(title: "iPhone 16 Pro is viewing") {}
        bar.update(title: "iPhone 16 Pro is viewing") {}
        #expect(titleLayouts == 1)

        // Changing the title invalidates the cache and lays out once.
        bar.update(title: "iPad Pro is controlling") {}
        #expect(titleLayouts == 2)

        bar.update(title: "iPad Pro is controlling") {}
        #expect(titleLayouts == 2)
    }
}
