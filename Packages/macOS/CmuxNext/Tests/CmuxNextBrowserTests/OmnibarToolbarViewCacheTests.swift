import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor
@Suite
struct OmnibarToolbarViewCacheTests {
    @Test func setNavigationAndBackingPropertiesSkipRedundantWork() {
        let toolbar = OmnibarToolbarView(suggestionEngine: OmniboxSuggestionEngine(), navigation: true)
        #expect(toolbar.navigationApplyCount == 1)

        toolbar.setNavigation(canGoBack: false, canGoForward: false, canReload: false)
        #expect(toolbar.navigationApplyCount == 1)

        toolbar.setNavigation(canGoBack: true, canGoForward: false, canReload: true)
        #expect(toolbar.navigationApplyCount == 2)

        toolbar.setNavigation(canGoBack: true, canGoForward: false, canReload: true)
        #expect(toolbar.navigationApplyCount == 2)

        toolbar.viewDidChangeBackingProperties()
        #expect(toolbar.backingReapplyCount == 1)

        toolbar.viewDidChangeBackingProperties()
        #expect(toolbar.backingReapplyCount == 1)
    }
}
