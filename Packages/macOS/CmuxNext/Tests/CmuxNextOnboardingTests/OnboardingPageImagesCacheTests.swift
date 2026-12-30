import AppKit
import CmuxNextBrowserImport
@testable import CmuxNextOnboarding
import Foundation
import Testing

@MainActor @Suite struct OnboardingPageImagesCacheTests {
    @Test func cachesInstalledBrowserLookupAndReusesItInBrowserIconResolution() {
        _ = NSApplication.shared
        let images = OnboardingPageImages()
        let nonexistent = ImportBrowser(rawValue: "cmux-nonexistent-browser-test")

        let first = images.installedBrowserURL(nonexistent, appURL: nil)
        #expect(first == nil)
        #expect(images.installedBrowserLookupCount == 1)

        // Repeated installedBrowserURL queries reuse the cached nil without re-scanning disk/LaunchServices.
        #expect(images.installedBrowserURL(nonexistent, appURL: nil) == nil)
        #expect(images.installedBrowserLookupCount == 1)

        // browser(_:appURL:) reuses the already-cached installedBrowserCache entry.
        _ = images.browser(nonexistent, appURL: nil)
        #expect(images.cachedBrowserURLReuseCount == 1)
    }
}
