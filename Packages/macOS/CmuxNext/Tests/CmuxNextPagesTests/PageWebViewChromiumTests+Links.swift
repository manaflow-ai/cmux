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

    /// Temporary: what each pasteboard call of a link copy answers.
    @Test func copyLinkPasteboardDiagnostic() throws {
        let link = try #require(URL(string: "https://github.com/manaflow-ai/cmux/commit/50a4e17d"))
        for round in 0..<40 {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("cmux.test.copyLink.\(UUID().uuidString)"))
            let cleared = pasteboard.clearContents()
            let wrote = pasteboard.writeObjects([link as NSURL])
            let set = pasteboard.setString(link.absoluteString, forType: .string)
            let read = pasteboard.string(forType: .string)
            if read != link.absoluteString || round == 0 {
                let types = pasteboard.types?.map(\.rawValue).joined(separator: ",") ?? "nil"
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                print("PBDIAG round \(round) cleared \(cleared) wrote \(wrote) set \(set) read \(read ?? "nil") types \(types) count \(pasteboard.changeCount) access \(pasteboard.accessBehavior.rawValue) read again \(pasteboard.string(forType: .string) ?? "nil")")
            }
            pasteboard.releaseGlobally()
        }
        print("PBDIAG done")
    }
}
