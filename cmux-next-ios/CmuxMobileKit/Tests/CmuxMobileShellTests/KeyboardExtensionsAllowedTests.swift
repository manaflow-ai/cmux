#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileShell

/// An app delegate that answers `shouldAllowExtensionPointIdentifier` can turn every third-party
/// keyboard away, app-wide. cmux's does not answer it, so iOS allows them.
@MainActor
@Suite struct KeyboardExtensionsAllowedTests {
    @Test func theAppNeverTurnsKeyboardExtensionsAway() {
        let selector = #selector(UIApplicationDelegate.application(_:shouldAllowExtensionPointIdentifier:))
        #expect(!CmuxMobileAppDelegate.instancesRespond(to: selector))
    }
}
#endif
