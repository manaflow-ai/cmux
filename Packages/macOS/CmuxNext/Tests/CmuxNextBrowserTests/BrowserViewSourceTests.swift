import Foundation
import Testing
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore

@Suite struct BrowserViewSourceTests {
    nonisolated static let page = URL(string: "https://github.com/manaflow-ai/cmux/issues/77112")!
    nonisolated static let frame = URL(string: "https://example.com/embed/frame?id=1")!

    @Test func chromiumParamsDecodeFrameURL() {
        let json = """
        {"page_url": "https://github.com/manaflow-ai/cmux/issues/77112",
         "frame_url": "https://example.com/embed/frame?id=1",
         "link_url": "", "source_url": "", "selection": "", "editable": false, "media_type": 0}
        """
        let target = BrowserContextMenuTarget.chromium(json)
        #expect(target.pageURL == Self.page)
        #expect(target.frameURL == Self.frame)
    }

    @Test func chromiumParamsWithoutFrameURLKeepNil() {
        let json = #"{"page_url": "https://github.com/manaflow-ai/cmux/issues/77112"}"#
        let target = BrowserContextMenuTarget.chromium(json)
        #expect(target.pageURL == Self.page)
        #expect(target.frameURL == nil)
    }

    @Test func viewSourceURLDoesNotDoublePrefix() throws {
        let wrapped = try #require(BrowserViewSource.url(for: Self.page))
        #expect(wrapped.absoluteString == "view-source:https://github.com/manaflow-ai/cmux/issues/77112")
        #expect(BrowserViewSource.url(for: wrapped) == wrapped)

        let upper = try #require(URL(string: "VIEW-SOURCE:https://example.com/a"))
        #expect(BrowserViewSource.url(for: upper)?.absoluteString == "view-source:https://example.com/a")
    }

    @Test func viewPageSourceInterceptsAndOpensForegroundTab() {
        let target = BrowserContextMenuTarget(pageURL: Self.page, frameURL: Self.frame)
        let action = BrowserViewSource.contextMenuAction(
            for: BrowserViewSource.viewPageSourceCommandID,
            target: target,
            pageURL: nil,
            canOpenInHost: true
        )
        #expect(action == .openViewSource(URL(string: "view-source:https://github.com/manaflow-ai/cmux/issues/77112")!))
    }

    @Test func viewPageSourceFallsBackToTabURLWhenTargetPageURLMissing() {
        let action = BrowserViewSource.contextMenuAction(
            for: BrowserViewSource.viewPageSourceCommandID,
            target: BrowserContextMenuTarget(),
            pageURL: Self.page,
            canOpenInHost: true
        )
        #expect(action == .openViewSource(URL(string: "view-source:https://github.com/manaflow-ai/cmux/issues/77112")!))
    }

    @Test func viewFrameSourcePrefersFrameURLAndFallsBackToPageURL() {
        let subframeTarget = BrowserContextMenuTarget(pageURL: Self.page, frameURL: Self.frame)
        #expect(
            BrowserViewSource.contextMenuAction(
                for: BrowserViewSource.viewFrameSourceCommandID,
                target: subframeTarget,
                pageURL: Self.page,
                canOpenInHost: true
            ) == .openViewSource(URL(string: "view-source:https://example.com/embed/frame?id=1")!)
        )

        let mainFrameTarget = BrowserContextMenuTarget(pageURL: Self.page)
        #expect(
            BrowserViewSource.contextMenuAction(
                for: BrowserViewSource.viewFrameSourceCommandID,
                target: mainFrameTarget,
                pageURL: nil,
                canOpenInHost: true
            ) == .openViewSource(URL(string: "view-source:https://github.com/manaflow-ai/cmux/issues/77112")!)
        )
    }

    @Test func otherCommandsDismissalAndHostlessTabsForwardToChromium() {
        let target = BrowserContextMenuTarget(pageURL: Self.page, frameURL: Self.frame)
        #expect(BrowserViewSource.contextMenuAction(for: 33000, target: target, pageURL: Self.page, canOpenInHost: true) == .forwardToChromium(33000))
        #expect(BrowserViewSource.contextMenuAction(for: 50162, target: target, pageURL: Self.page, canOpenInHost: true) == .forwardToChromium(50162))
        #expect(BrowserViewSource.contextMenuAction(for: nil, target: target, pageURL: Self.page, canOpenInHost: true) == .forwardToChromium(nil))
        #expect(
            BrowserViewSource.contextMenuAction(
                for: BrowserViewSource.viewPageSourceCommandID,
                target: target,
                pageURL: Self.page,
                canOpenInHost: false
            ) == .forwardToChromium(BrowserViewSource.viewPageSourceCommandID)
        )
        #expect(
            BrowserViewSource.contextMenuAction(
                for: BrowserViewSource.viewPageSourceCommandID,
                target: BrowserContextMenuTarget(),
                pageURL: nil,
                canOpenInHost: true
            ) == .forwardToChromium(BrowserViewSource.viewPageSourceCommandID)
        )
    }

    @Test(arguments: [
        ("view-source:https://example.com/a?b=1#c", "view-source:https://example.com/a?b=1#c"),
        ("VIEW-SOURCE:https://example.com/page", "view-source:https://example.com/page"),
        ("view-source:example.com", "view-source:https://example.com"),
        ("view-source:localhost:3000/status", "view-source:http://localhost:3000/status"),
        ("view-source:file:///tmp/index.html", "view-source:file:///tmp/index.html"),
        ("view-source:about:blank", "view-source:about:blank"),
        ("view-source:chrome-extension://abcdefghijklmnop/popup.html", "view-source:chrome-extension://abcdefghijklmnop/popup.html"),
    ])
    func chromiumOmnibarResolvesViewSourceURLs(_ input: String, _ expected: String) throws {
        let chromium = BrowserURLResolver(allowsChromiumSchemes: true)
        let resolved = try #require(chromium.url(for: input))
        #expect(resolved.absoluteString == expected)
        #expect(AgentURLPolicy.refuses(resolved))
    }

    @Test(arguments: [
        "view-source:",
        "view-source:   ",
        "view-source: https://example.com",
        "view-source:view-source:https://example.com",
        "view-source:javascript:alert(1)",
        "view-source:data:text/html,<p>hi</p>",
        "view-source:cmux://stashed",
        "view-source:cmux-vnc://pair?room=aa&secret=bb",
        "view-source:two words",
    ])
    func chromiumOmnibarRejectsUnsafeOrMalformedViewSourceURLs(_ input: String) {
        let chromium = BrowserURLResolver(allowsChromiumSchemes: true)
        #expect(chromium.url(for: input) == nil)
    }

    @Test func webKitOmnibarDoesNotResolveViewSourceURLs() {
        let webKit = BrowserURLResolver(allowsChromiumSchemes: false)
        #expect(webKit.url(for: "view-source:https://example.com") == nil)
    }
}
