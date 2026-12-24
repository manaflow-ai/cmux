@testable import CmuxNextPages
import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// Links that a page in Chromium mode asks the host to open.
extension PageWebViewChromiumTests {
    @Test func aLinkToAnotherOriginOpensOutsideThePage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let opened: URL? = await PageTestWait.value("open") { done in
            view.onOpenExternal = { done($0) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler,
                "body": ["url": "https://example.com/a", "command": true, "shift": true],
            ])))
        }
        #expect(opened == URL(string: "https://example.com/a"))
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.command, .shift])
        #expect(page.loaded.count == 1)
        view.close()
    }

    @Test func aShiftMiddleClickDoesNotSynthesizeCommand() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let opened: URL? = await PageTestWait.value("open") { done in
            view.onOpenExternal = { done($0) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler,
                "body": ["url": "https://example.com/shift-middle", "command": false, "shift": true],
            ])))
        }
        #expect(opened == URL(string: "https://example.com/shift-middle"))
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.shift])
        view.close()
    }

    @Test func aShiftMiddleClickOnChromiumUsesTheSelectedBrowserInFront() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let router = LinkRouter.shared
        let oldRouting = router.routing
        let oldOpenInCmux = router.openInCmux
        let oldSourceTab = router.sourceTab
        defer {
            router.routing = oldRouting
            router.openInCmux = oldOpenInCmux
            router.sourceTab = oldSourceTab
        }
        router.routing = { .fallback }
        router.sourceTab = { _ in "source-tab" }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        // The host checks the message's sender with the page before it opens the link, so the open comes later.
        let opened: (URL, Bool, String?)? = await PageTestWait.value("open") { done in
            router.openInCmux = { url, background, source in done((url, background, source)) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler,
                "body": ["url": "https://example.com/shift-middle-router", "command": false, "shift": true],
            ])))
        }

        #expect(opened?.0 == URL(string: "https://example.com/shift-middle-router"))
        #expect(opened?.1 == false, "Shift-middle opens the new tab in front")
        #expect(opened?.2 == "source-tab", "Chromium preserves the clicked page as the source tab")
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.shift])
        view.close()
    }

    /// Leo, 2026-11-09: "feel like this should have a copy link button". A right-click on a link in
    /// the Chromium page offers Copy Link, as WebKit's page menu keeps it, and it copies the href.
    @Test func aRightClickOnALinkInTheChromiumPageOffersCopyLink() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        var shown: NSMenu?
        view.chromiumMenuPresenter = { menu, _, _ in shown = menu }
        let link = try #require(URL(string: "https://github.com/manaflow-ai/cmux/commit/50a4e17d"))
        page.onEvent?(.contextMenu(PageChromiumContextMenu(location: .zero, selection: "", isEditable: false, link: link) {}))
        await PageMenuCallout.drain { shown != nil }
        #expect(shown?.items.map(\.title) == [PageWebView.copyLinkTitle])
        #expect(shown?.items.first?.identifier?.rawValue == PageSelectionMenu.copyLinkItem)

        // The write itself, with no pasteboard server: the old contents go first, then the link as a URL and as text.
        let written = RecordedPasteboard()
        PageWebView.copyLink(link, to: written)
        #expect(written.calls == ["clear", "url \(link.absoluteString)", "text \(link.absoluteString)"])
        view.close()
    }

    /// Whether this process reaches a pasteboard server: a fleet test step has none, and there every write fails.
    nonisolated private static let hasPasteboard: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux.test.copyLink.probe.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        return board.setString("probe", forType: .string) && board.string(forType: .string) == "probe"
    }()

    @Test(.enabled(if: hasPasteboard, "needs a pasteboard server")) func aCopiedLinkReadsBackFromThePasteboard() throws {
        let link = try #require(URL(string: "https://github.com/manaflow-ai/cmux/commit/50a4e17d"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("cmux.test.copyLink.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        PageWebView.copyLink(link, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == link.absoluteString)
        #expect(NSURL(from: pasteboard) as URL? == link)
    }
}

/// The calls of a link copy, in their order.
@MainActor
private final class RecordedPasteboard: PageLinkPasteboard {
    private(set) var calls: [String] = []

    func clearContents() -> Int {
        calls.append("clear")
        return calls.count
    }

    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool {
        calls += objects.map { "url \(($0 as? NSURL)?.absoluteString ?? "not a URL")" }
        return true
    }

    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        calls.append(dataType == .string ? "text \(string)" : "\(dataType.rawValue) \(string)")
        return true
    }
}
