import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// A page nobody sees costs nothing (plans/cmux-next/PATTERNS.md P10). Each settings write ran a script in every
/// page, hidden ones too, and the router sent every whole-state event to every page. Now a hidden page (in no
/// window, or hidden) gets none of the held pushes: when it shows, it gets each one once, with the newest value,
/// before it tells its owner that it shows. A push that is not whole state (a command) still goes at once.
/// And a page that leaves and joins a window again with nothing changed builds and scans no theme again.
@MainActor @Suite(.serialized, .closesItsWindows)
struct PageHiddenPushesTests {
    private let descriptor = PageDescriptor(id: "test.hidden-pushes", resource: "hidden-pushes", namespaces: [])
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("page-hidden-pushes-\(UUID().uuidString)", isDirectory: true)

    /// What reached one page's document, in order, and when the page said it shows.
    @MainActor final class Document: PageHostBridge {
        enum Entry: Equatable {
            case script(String)
            case envelope(String)
            case shown(Bool)
        }

        let engine = PageHostEngine.webKit
        var entries: [Entry] = []

        func install(_ handler: @escaping PageHostHandler) {}
        func evaluate(_ script: String) { entries.append(.script(script)) }
        func receive(_ envelopeText: String) { entries.append(.envelope(envelopeText)) }
        func uninstall() {}

        /// Scripts and envelopes, not the shown reports.
        var messages: [Entry] { entries.filter { $0 != .shown(true) && $0 != .shown(false) } }
        func scaleScripts(before end: Int? = nil) -> [String] { scripts(before: end) { Self.isScale($0) } }
        func themeScripts(before end: Int? = nil) -> [String] { scripts(before: end) { Self.isTheme($0) } }
        func envelopes(before end: Int? = nil) -> [[String: Any]] {
            entries.prefix(end ?? entries.count).compactMap { entry -> [String: Any]? in
                guard case .envelope(let text) = entry else { return nil }
                return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            }
        }

        static func isScale(_ script: String) -> Bool { script.contains("--cmux-interface-scale") }
        static func isTheme(_ script: String) -> Bool { script.hasPrefix("window.cmuxTheme && window.cmuxTheme.apply(") }

        private func scripts(before end: Int?, _ match: (String) -> Bool) -> [String] {
            entries.prefix(end ?? entries.count).compactMap { entry -> String? in
                guard case .script(let text) = entry, match(text) else { return nil }
                return text
            }
        }
    }

    /// A loaded page in no window whose document is `document`.
    private func makePage(_ document: Document) -> PageWebView {
        let handler = PageSchemeHandler(page: descriptor, root: root)
        let host = PageWebView.hostConfiguration(handler: handler, documentAttributes: [:], options: .standard)
        let page = PageWebView(descriptor: descriptor, configuration: host.configuration, inputReadiness: host.inputReadiness,
                               routes: [], route: nil, options: .standard, surface: nil, dynamicResources: nil,
                               pooled: false, load: false, chromium: nil)
        page.scriptTarget.bridge = document
        page.loaded = true
        page.onVisibilityChanged = { [weak document] in document?.entries.append(.shown($0)) }
        return page
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// True once `condition` holds: the settings observations and the connection's first event come on a
    /// later main-actor turn.
    private func settles(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2000 where !condition() { await Task.yield() }
        return condition()
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenPageGetsTheNewestHeldPushesOnceWhenItShows() async throws {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let scale = design.uiScale
        defer { design.uiScale = scale }
        let documents = (0..<10).map { _ in Document() }
        let pages = documents.map { makePage($0) }
        defer { pages.forEach { $0.close() } }
        var connectionSubs: [UInt64] = []
        for page in pages {
            let connection = await page.router.handle(["t": "sub", "id": 1, "stream": .string(PageNativeOp.pageConnection)])
            _ = await page.router.handle(["t": "sub", "id": 2, "stream": .string(PageNativeOp.pageCommand)])
            connectionSubs.append(UInt64(try #require(connection["value"]?["sub"]?.doubleValue)))
        }
        // Each page holds the connection's first event and owes its scale and status look.
        #expect(await settles {
            zip(pages, connectionSubs).allSatisfy { page, sub in
                page.router.heldSubscriptions == [sub] && Set(page.shownPushes.owedNames) == ["uiScale", "statusLook"]
            }
        }, "held \(pages[0].router.heldSubscriptions), owed \(pages[0].shownPushes.owedNames)")

        // A held channel changes 5 times on every page: the interface scale, and the owner link.
        for step in 1...5 {
            let before = pages.map { $0.shownPushes.heldCount }
            design.uiScale = 1 + 0.05 * Double(step)
            pages.forEach { $0.setConnected(step % 2 == 0) }
            #expect(await settles { zip(pages, before).allSatisfy { $0.shownPushes.heldCount > $1 } }, "scale change \(step) was not seen")
        }
        #expect(documents.allSatisfy { $0.messages.isEmpty }, "a hidden page got \(documents.map { $0.messages.count }) messages")

        // A command is not whole state: it reaches a hidden page at once.
        #expect(pages[1].send(command: "find"))
        #expect(documents[1].envelopes().count == 1)
        #expect((documents[1].envelopes().first?["data"] as? [String: Any])?["command"] as? String == "find")

        // Page 0 shows: one message per held channel, the newest value, all before it says it shows.
        let window = makeWindow()
        defer { window.closeAfterTest() }
        try #require(window.contentView).addSubview(pages[0])
        let shown = documents[0]
        let shownAt = try #require(shown.entries.firstIndex(of: .shown(true)), "page 0 never said it shows")
        let newestScale = design.interfaceScaleScript(pageZoom: pages[0].pageZoom)
        #expect(shown.scaleScripts(before: shownAt) == [newestScale], "scale: \(shown.scaleScripts().count) scripts")
        #expect(shown.scaleScripts() == [newestScale], "a second scale script came after the page showed")
        // The theme is pushed at once on a color change, which no step here makes: one theme script with the
        // status look before the page shows.
        #expect(shown.themeScripts(before: shownAt).count == 1, "status look: \(shown.themeScripts().count) theme scripts")
        let connection = shown.envelopes().filter { ($0["sub"] as? Double) == Double(connectionSubs[0]) }
        #expect(connection.count == 1)
        #expect(shown.envelopes(before: shownAt).count == 1, "the connection event came after the page showed")
        #expect((connection.first?["data"] as? [String: Any])?["connected"] as? Bool == false)
        #expect(pages[0].router.heldSubscriptions.isEmpty && pages[0].shownPushes.owedNames.isEmpty)

        // The other pages still got nothing but the command.
        #expect(documents.dropFirst().map { $0.messages.count } == [1] + Array(repeating: 0, count: 8))
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatJoinsAWindowAgainUnchangedBuildsNoThemeAgain() async throws {
        _ = NSApplication.shared
        let document = Document()
        let page = makePage(document)
        defer { page.close() }
        let window = makeWindow()
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)
        #expect(await settles { Set(page.shownPushes.owedNames) == ["uiScale", "statusLook"] })
        content.addSubview(page)
        #expect(!page.shownPushes.hidden && page.shownPushes.owedNames.isEmpty)
        let encodes = page.themeScripts.encodes
        let (themes, scales, envelopes) = (document.themeScripts().count, document.scaleScripts().count, document.envelopes().count)
        #expect(themes > 0 && scales == 1)
        let userScripts = page.webView.configuration.userContentController.userScripts.map(\.source)

        for _ in 0..<2 {
            page.removeFromSuperview()
            #expect(page.shownPushes.hidden && page.router.holdsPushes)
            content.addSubview(page)
            #expect(!page.shownPushes.hidden && !page.router.holdsPushes)
        }
        #expect(page.themeScripts.encodes == encodes, "the theme was encoded again with nothing changed")
        #expect(document.themeScripts().count == themes, "the theme went to the page again")
        #expect(document.scaleScripts().count == scales, "the scale went to the page again")
        #expect(document.envelopes().count == envelopes)
        #expect(page.webView.configuration.userContentController.userScripts.map(\.source) == userScripts)
    }
}
