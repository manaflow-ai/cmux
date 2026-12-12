import AppKit
@testable import CmuxNextImportCards
import CmuxNextBrowserImport
import Testing

struct InstalledImportBrowsersTests {
    @Test func chromeAppearsWhenBundleIDLookupFailsButNameLookupFindsTheApp() {
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app", directoryHint: .isDirectory)
        let installed = InstalledImportBrowsers(
            appURL: { _ in nil },
            appURLByName: { $0 == "Google Chrome" ? chrome : nil }
        ).locate()

        #expect(installed.first { $0.browser == .chrome }?.app == chrome)
    }
}
