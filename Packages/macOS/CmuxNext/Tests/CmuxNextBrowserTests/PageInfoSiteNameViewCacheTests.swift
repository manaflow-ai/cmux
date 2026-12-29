import AppKit
@testable import CmuxNextBrowser
import Testing

/// Verifies ``PageInfoSiteNameView`` fits long host names consistently across repeated layout passes.
@MainActor @Suite struct PageInfoSiteNameViewCacheTests {
    @Test func fitsLongSiteNameAcrossWidthChanges() {
        let longHost = "very-long-subdomain-name.staging.internal.example.com:8443"
        let view = PageInfoSiteNameView(name: longHost, font: NSFont.systemFont(ofSize: 13), color: NSColor.labelColor)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 20)
        view.layout()
        let narrow = view.shownName
        #expect(narrow.count < longHost.count)
        #expect(narrow.hasSuffix("example.com:8443"))

        view.frame = NSRect(x: 0, y: 0, width: 600, height: 20)
        view.layout()
        #expect(view.shownName == longHost)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 20)
        view.layout()
        #expect(view.shownName == narrow)
    }
}
