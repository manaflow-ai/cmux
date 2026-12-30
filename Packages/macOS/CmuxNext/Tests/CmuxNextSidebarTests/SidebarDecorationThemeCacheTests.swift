import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarDecorationThemeCacheTests {
    @Test func setGapPreservesCachedThemeKeyAcrossDragFrames() throws {
        let view = SidebarDecorationView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        let initialTheme = try #require(view.appliedThemeKey)

        view.setGap(CGRect(x: 8, y: 40, width: 224, height: 28), animated: false)
        #expect(view.appliedThemeKey == initialTheme)

        view.setGap(CGRect(x: 8, y: 72, width: 224, height: 28), animated: false)
        #expect(view.appliedThemeKey == initialTheme)

        view.setGap(nil, animated: false)
        #expect(view.appliedThemeKey == initialTheme)
    }
}
