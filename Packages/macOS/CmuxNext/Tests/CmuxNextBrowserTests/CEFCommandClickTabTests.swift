import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Lawrence, 2026-12-01: "cmd click on links behavior in chrome views is bad, rn it opens new tab and immediately
/// switches to it, ideally it just opens it and doens't focus to it (we need to match chrome's behavior)".
/// The order a Command-click on a link in a Chromium page takes (measured on cmux-lawrence-2, 2026-12-02):
/// `OpenURLFromTab` with NEW_BACKGROUND_TAB and a gesture, then Chromium makes the tab with no opener and no URL yet
/// (AFTER_CREATED: opener 0, disposition 0), then the fork inserts it into the page's window. The shim matches the
/// link at the insertion and says so first (`CMUX_SHIM_POPUP`, request -1); the page then asks its host for a
/// background tab, as Chrome opens it. Events go through `CEFShimEvent(kind:...)`, the shim's wire format.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFCommandClickTabTests {
    static let child: Int32 = 12
    static let link = "https://mail.example/2"

    @MainActor final class Intents: BrowserTabDelegate {
        var adopted: [BrowserNewTabDisposition] = []
        func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
            if case .adoptTab(_, let disposition) = intent { adopted.append(disposition) }
        }
    }

    /// The page's tab is adopted as the click asked: a background tab.
    @Test func aCommandClicksTabOpensInTheBackground() async throws {
        let (runtime, root) = try CEFAdoptedTabLoadingTests.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try CEFAdoptedTabLoadingTests.liveHost(runtime)
        let intents = Intents()
        try #require(host.visibleTab).delegate = intents

        runtime.handle(.afterCreated(browser: Self.child, request: 0, window: 0, created: CEFCreatedBy(opener: 0, disposition: .unknown, features: nil)))
        let packed = Int64(CEFAdoptedTabLoadingTests.opener) << 32 | 1 << 16 | Int64(CEFDisposition.newBackgroundTab.rawValue)
        runtime.handle(CEFShimEvent(kind: 17, browser: Self.child, request: -1, a: 1, b: packed, s1: Self.link, s2: ""))
        runtime.handle(CEFShimEvent(kind: 16, browser: Self.child, request: CEFForkTabEvent.inserted.rawValue, a: 1, b: 0, s1: "", s2: ""))
        _ = try await CEFAdoptedTabLoadingTests.adopted(Self.child, runtime)

        #expect(intents.adopted == [.backgroundTab], "a Command-click's tab opened as \(intents.adopted), not as Chrome's background tab")
    }

    /// A Command-click on an element whose handler calls window.open (Gmail's rows): the tab has its opener but no
    /// popup yet at its creation; the shim's match at the insertion makes it a background tab too.
    @Test func aCommandClicksWindowOpenTabOpensInTheBackground() async throws {
        let (runtime, root) = try CEFAdoptedTabLoadingTests.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try CEFAdoptedTabLoadingTests.liveHost(runtime)
        let intents = Intents()
        try #require(host.visibleTab).delegate = intents

        runtime.handle(.afterCreated(browser: Self.child, request: 0, window: 0,
                                     created: CEFCreatedBy(opener: CEFAdoptedTabLoadingTests.opener, disposition: .unknown, features: nil)))
        let packed = Int64(CEFAdoptedTabLoadingTests.opener) << 32 | 1 << 16 | Int64(CEFDisposition.newBackgroundTab.rawValue)
        runtime.handle(CEFShimEvent(kind: 17, browser: Self.child, request: -1, a: 1, b: packed, s1: Self.link, s2: ""))
        runtime.handle(CEFShimEvent(kind: 16, browser: Self.child, request: CEFForkTabEvent.inserted.rawValue, a: 1, b: 0, s1: "", s2: ""))
        _ = try await CEFAdoptedTabLoadingTests.adopted(Self.child, runtime)

        #expect(intents.adopted == [.backgroundTab], "a Command-click's window.open tab opened as \(intents.adopted)")
    }

    /// A tab with no opener that no link open matched (an extension's `chrome.tabs.create`) opens as before.
    @Test func aTabNoLinkMadeOpensAsBefore() async throws {
        let (runtime, root) = try CEFAdoptedTabLoadingTests.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try CEFAdoptedTabLoadingTests.liveHost(runtime)
        let intents = Intents()
        try #require(host.visibleTab).delegate = intents

        runtime.handle(.afterCreated(browser: Self.child, request: 0, window: 0, created: CEFCreatedBy(opener: 0, disposition: .unknown, features: nil)))
        runtime.handle(CEFShimEvent(kind: 16, browser: Self.child, request: CEFForkTabEvent.inserted.rawValue, a: 1, b: 0, s1: "", s2: ""))
        _ = try await CEFAdoptedTabLoadingTests.adopted(Self.child, runtime)

        #expect(intents.adopted == [.foregroundTab])
    }

    /// The link-open event decodes to the page, the disposition, the gesture and the link.
    @Test func theLinkOpenEventDecodes() {
        let packed = Int64(7) << 32 | 1 << 16 | 4
        guard case .linkTabCreatedBy(let browser, let created) = CEFShimEvent(kind: 17, browser: 9, request: -1, a: 1, b: packed, s1: Self.link, s2: "") else {
            Issue.record("kind 17 with request -1 is not a link tab's origin")
            return
        }
        #expect(browser == 9 && created.opener == 7 && created.disposition == .newBackgroundTab && created.userGesture && created.url == Self.link)
        guard case .popup = CEFShimEvent(kind: 17, browser: 9, request: 0, a: 4, b: 1, s1: Self.link, s2: "") else {
            Issue.record("an OnBeforePopup event is still a popup")
            return
        }
    }
}
