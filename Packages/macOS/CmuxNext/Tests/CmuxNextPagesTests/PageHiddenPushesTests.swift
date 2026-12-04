import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// A page nobody sees costs nothing (plans/cmux-next/PATTERNS.md P10). Each settings write ran a script in every
/// page, hidden ones too, and the router sent every whole-state event to every page. Now a hidden page (in no
/// window, or hidden) gets none of the held pushes: when it shows, it gets each one once, with the newest value,
/// before it tells its owner that it shows. A push that is not whole state (a command) still goes at once.
/// And a page that leaves and joins a window again with nothing changed sends, encodes and scans no theme again,
/// builds it once per return, and tells Chromium only the real change of its visibility.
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

    /// Lets main-actor work posted for later turns run.
    private func turns() async {
        for _ in 0..<100 { await Task.yield() }
    }

    /// The values in `told` after index `start` that differ from the one before them.
    private func changes(_ told: [Bool], from start: Int) -> [Bool] {
        var last = start > 0 ? told[start - 1] : nil
        return told.dropFirst(start).filter { value in
            defer { last = value }
            return value != last
        }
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
                page.router.heldSubscriptions == [sub] && Set(page.shownPushes.owedNames) == ["uiScale", "theme"]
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

    @Test(.timeLimit(.minutes(1))) func aPageThatJoinsAWindowAgainUnchangedSendsAndEncodesNoThemeAgain() async throws {
        _ = NSApplication.shared
        let document = Document()
        let page = makePage(document)
        defer { page.close() }
        let window = makeWindow()
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)
        #expect(await settles { Set(page.shownPushes.owedNames) == ["uiScale", "theme"] })
        content.addSubview(page)
        #expect(!page.shownPushes.hidden && page.shownPushes.owedNames.isEmpty)
        let encodes = page.themeScripts.encodes
        let (themes, scales, envelopes) = (document.themeScripts().count, document.scaleScripts().count, document.envelopes().count)
        #expect(themes > 0 && scales == 1)
        let userScripts = page.webView.configuration.userContentController.userScripts.map(\.source)
        #if DEBUG
        // One line per theme build through `applyTheme`: who asked, then the calls under it. A step whose count
        // passes its lines had a build outside `applyTheme` (the document-start theme, a navigation).
        page.themePlacement.onBuild = { caller in
            print("THEME-BUILD \(caller) <- " + Thread.callStackSymbols.dropFirst(3).prefix(3).joined(separator: " <- "))
        }
        defer { page.themePlacement.onBuild = nil }
        #endif

        for trip in 0..<2 {
            let builds = page.themeScripts.builds
            print("THEME-BUILD-STEP trip \(trip) leave")
            page.removeFromSuperview()
            print("THEME-BUILD-STEP trip \(trip) leave built \(page.themeScripts.builds - builds)")
            #expect(page.shownPushes.hidden && page.router.holdsPushes)
            #expect(page.themeScripts.builds == builds, "a page leaving its window built its theme")
            print("THEME-BUILD-STEP trip \(trip) join")
            content.addSubview(page)
            print("THEME-BUILD-STEP trip \(trip) join built \(page.themeScripts.builds - builds)")
            #expect(!page.shownPushes.hidden && !page.router.holdsPushes)
            // Once, where the move ran it twice (the window move and the superview move); an appearance change may add one.
            #expect(page.themeScripts.builds - builds <= 1, "one move built the theme \(page.themeScripts.builds - builds) times")
        }
        #expect(page.themeScripts.encodes == encodes, "the theme was encoded again with nothing changed")
        #expect(document.themeScripts().count == themes, "the theme went to the page again")
        #expect(document.scaleScripts().count == scales, "the scale went to the page again")
        #expect(document.envelopes().count == envelopes)
        #expect(page.webView.configuration.userContentController.userScripts.map(\.source) == userScripts)
    }

    @Test(.timeLimit(.minutes(1))) func aThemeChangeWhileThePageWasOutGoesOnceOnTheWayBack() async throws {
        _ = NSApplication.shared
        let document = Document()
        let page = makePage(document)
        defer { page.close() }
        let window = makeWindow()
        defer { window.closeAfterTest() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let workspace = ThemeScope(level: .workspace)
        workspace.root(host)
        try #require(window.contentView).addSubview(host)
        host.addSubview(page)
        #expect(!page.shownPushes.hidden)
        let themes = document.themeScripts().count
        #expect(themes > 0)

        page.removeFromSuperview()
        workspace.setOverride(ThemeSpec("hidden-pushes-custom"),
                              input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE)))
        await turns() // the scope tells its responders after its repaint hooks
        #expect(document.themeScripts().count == themes, "a page in no window got a theme")
        host.addSubview(page)
        #expect(await settles { document.themeScripts().count > themes })
        await turns()
        #expect(document.themeScripts().count == themes + 1, "the changed theme went \(document.themeScripts().count - themes) times")
        #expect(document.themeScripts().last == page.currentTheme().applyScript, "the page did not get the scope's new theme")
    }

    /// Chromium hears each real change of the page's visibility once: a page that leaves its window is told it is
    /// hidden, and that it shows when it comes back. A repeat of the same value is a placement sync that the
    /// Chromium tab needs (a parked page taken back) and turns into no change; this test reads the changes.
    @Test(.timeLimit(.minutes(1))) func chromiumIsToldOnlyTheRealVisibilityChanges() async throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
        let hosting = FakeChromiumHosting()
        let view = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], chromium: hosting))
        defer { view.close() }
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let chromium = try #require(hosting.made.first)
        let window = makeWindow()
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)
        view.frame = content.bounds
        content.addSubview(view)
        #expect(chromium.visibility.last == true)
        for _ in 0..<2 {
            let told = chromium.visibility.count
            view.removeFromSuperview()
            #expect(changes(chromium.visibility, from: told) == [false])
            content.addSubview(view)
            #expect(changes(chromium.visibility, from: told) == [false, true])
        }
    }

    /// A page can come into sight with no callback of its own: the view that holds it moves from a hidden container into
    /// a shown one in the same window (a tab taken back from a hidden workspace), and AppKit may tell the page nothing.
    /// What the page holds must not wait for a callback that may never come: the next whole-state event and the next
    /// scale change each find the page shown, and the router holds nothing. Two pages, so that each defense is seen
    /// alone: page 0 gets only a connection event (``PageRouter`` reads the page's sight again before it holds), page 1
    /// only a scale change (``PageShownPushes`` reads it again before it owes).
    @Test(.timeLimit(.minutes(1))) func aPageMovedIntoSightInsideItsWindowGetsWhatItHeld() async throws {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let scale = design.uiScale
        defer { design.uiScale = scale }
        let documents = [Document(), Document()]
        let pages = documents.map { makePage($0) }
        defer { pages.forEach { $0.close() } }
        let connection = await pages[0].router.handle(["t": "sub", "id": 1, "stream": .string(PageNativeOp.pageConnection)])
        let sub = UInt64(try #require(connection["value"]?["sub"]?.doubleValue))
        let window = makeWindow()
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)
        let hiddenTabs = NSView(frame: content.bounds), shownTabs = NSView(frame: content.bounds)
        hiddenTabs.isHidden = true
        for view in [hiddenTabs, shownTabs] { content.addSubview(view) }
        let containers = pages.map { page in
            let container = NSView(frame: content.bounds)
            hiddenTabs.addSubview(container)
            container.addSubview(page)
            return container
        }
        #expect(await settles {
            pages.allSatisfy { $0.shownPushes.hidden && $0.router.holdsPushes && Set($0.shownPushes.owedNames) == ["uiScale", "theme"] }
                && pages[0].router.heldSubscriptions == [sub]
        }, "fixture: the pages under a hidden ancestor hold their pushes")

        // The containers move into the shown one: the pages themselves do not move, and nothing is unhidden.
        for container in containers { shownTabs.addSubview(container) }
        #expect(pages.allSatisfy { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }, "fixture: the pages show")
        let told = pages.map { !$0.shownPushes.hidden }
        print("PageHiddenPushes: AppKit told each page of its container's move into sight: \(told)")

        let envelopes = documents[0].envelopes().count
        pages[0].setConnected(false)
        #expect(pages[0].router.heldSubscriptions.isEmpty && !pages[0].router.holdsPushes,
                "the router held a connection event for a page that shows: PageRouter.holds did not read the page's sight again")
        let delivered = documents[0].envelopes().dropFirst(envelopes).compactMap { $0["data"] as? [String: Any] }
        #expect(delivered.last?["connected"] as? Bool == false, "the page that shows did not get the newest connection event")

        design.uiScale = scale + 0.15
        let newest = design.interfaceScaleScript(pageZoom: pages[1].pageZoom)
        #expect(await settles { documents[1].scaleScripts().last == newest },
                "the scale change waited on a page that shows: PageShownPushes.push did not read the page's sight again")
        #expect(!pages[1].router.holdsPushes && pages[1].shownPushes.owedNames.isEmpty, "the page that shows still holds")
    }
}
