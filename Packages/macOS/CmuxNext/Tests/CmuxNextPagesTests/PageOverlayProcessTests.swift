@testable import CmuxNextPages
import Testing
import WebKit

/// `AppServices` makes the app's one ``PageOverlayProcess`` at launch on the main thread. Making its
/// WebKit data store there asked LaunchServices for the apps that open web URLs and stalled launch
/// 250 ms to 1 s (Sentry, NEXT nightly, issue 74458); the store waits for the first overlay page.
@MainActor
struct PageOverlayProcessTests {
    @Test func makingTheProcessMakesNoDataStore() {
        let process = PageOverlayProcess()
        #expect(!process.hasDataStore, "the overlay process made its WebKit data store in init, at launch")
    }

    @Test func everyOverlayPageGetsTheOneStore() {
        let process = PageOverlayProcess()
        let first = process.dataStore
        #expect(process.hasDataStore)
        #expect(process.dataStore === first, "a second overlay page got another store, so another process")
        #expect(!first.isPersistent)
    }
}
