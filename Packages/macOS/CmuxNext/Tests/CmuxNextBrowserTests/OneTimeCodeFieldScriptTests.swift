import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing
import WebKit

/// macOS's code list (codes from Messages and Mail) under a page's code field (CMUX-1254), on the
/// test page `Pages/one-time-code.html` in a real WebKit page: the focus watcher
/// (`OneTimeCodeFieldScript`) reports a focused code field with its place and reports leaving it;
/// it never reports a promo, email, search or name field. The list (`SystemOneTimeCodeList`) shows
/// at that place over the tab's page through the system service, and a picked code is typed into
/// the page's field.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(2))) struct OneTimeCodeFieldScriptTests {
    /// The test page, read from the source tree.
    static let testPage: String = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Pages/one-time-code.html")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()

    /// The watcher's reports, as the WebKit handler receives them.
    final class Reports: NSObject, WKScriptMessageHandler {
        var bodies: [Any] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.frameInfo.isMainFrame { bodies.append(message.body) }
        }
    }

    /// The test page in a window, with the watcher in its own world, as `WebKitVerificationHandler` installs it.
    final class Page {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        let view: WKWebView
        let reports = Reports()

        /// - Parameter ready: The watcher's channel check (`"true"`: ready from the start, as in WebKit).
        init(ready: String = "true") async throws {
            _ = NSApplication.shared
            let configuration = WKWebViewConfiguration()
            let world = WKContentWorld.world(name: VerificationPageScripts.world)
            let post = "window.webkit.messageHandlers.\(VerificationPageScripts.channel).postMessage(report)"
            configuration.userContentController.addUserScript(WKUserScript(
                source: OneTimeCodeFieldScript.watcherScript(post: post, ready: ready), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
            configuration.userContentController.add(reports, contentWorld: world, name: VerificationPageScripts.channel)
            view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 900), configuration: configuration)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFrontRegardless()
            window.makeFirstResponder(view)
            try #require(!OneTimeCodeFieldScriptTests.testPage.isEmpty, "the test page is missing")
            view.loadHTMLString(OneTimeCodeFieldScriptTests.testPage, baseURL: URL(string: "https://example.com/"))
            try await until("the page loads") {
                (try? await view.evaluateJavaScript("!!document.getElementById('promo')") as? Bool) == true
            }
        }

        /// Closes the page's window (each test, in its own teardown).
        func close() { window.close() }

        /// Focuses the field with `id` (nil: blurs the focused one) and waits for the page's events to run.
        func focus(_ id: String?) async throws {
            let script = id.map { "document.getElementById('\($0)').focus(); true" } ?? "document.activeElement && document.activeElement.blur(); true"
            _ = try await view.evaluateJavaScript(script)
            // A round trip after the focus events: their posts were sent before it.
            _ = try await view.callAsyncJavaScript("return true", contentWorld: WKContentWorld.world(name: VerificationPageScripts.world))
        }

        /// Runs `script` in the watcher's world and waits for its posts.
        func inWorld(_ script: String) async throws -> Any? {
            try await view.callAsyncJavaScript(script, contentWorld: WKContentWorld.world(name: VerificationPageScripts.world))
        }

        /// The reports since the last call, parsed as the handler parses them.
        func takeReports() -> [OneTimeCodeFieldReport?] {
            defer { reports.bodies = [] }
            return reports.bodies.map { OneTimeCodeFieldReport(body: $0) }
        }

        /// The CSS rect of the element `id` as viewport fractions.
        func viewportRect(of id: String) async throws -> CGRect {
            let values = try #require(try await view.evaluateJavaScript(
                "(() => { const r = document.getElementById('\(id)').getBoundingClientRect(); return [r.left / innerWidth, r.top / innerHeight, r.width / innerWidth, r.height / innerHeight]; })()"
            ) as? [Double])
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }

        func until(_ what: String, _ condition: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(await condition(), "\(what) never happened")
        }
    }

    @Test func aOneTimeCodeFieldReportsItsPlaceAndLeavingIt() async throws {
        let page = try await Page()
        defer { page.close() }
        try await page.focus("annotated")
        let reports = page.takeReports()
        #expect(reports.count == 1)
        guard case .focused(let anchor)? = reports.first else {
            Issue.record("no focus report: \(reports)")
            return
        }
        let expected = try await page.viewportRect(of: "annotated")
        #expect(abs(anchor.rect.minX - expected.minX) < 0.001 && abs(anchor.rect.minY - expected.minY) < 0.001)
        #expect(abs(anchor.rect.width - expected.width) < 0.001 && abs(anchor.rect.height - expected.height) < 0.001)
        try await page.focus("email")
        #expect(page.takeReports() == [.left])
    }

    /// Most sign-in pages set no `autocomplete`: a labelled code field and a row of boxes are code fields too.
    @Test func aLabelledFieldAndARowOfBoxesAreCodeFields() async throws {
        let page = try await Page()
        defer { page.close() }
        try await page.focus("labelled")
        #expect(page.takeReports().count == 1)
        try await page.focus("box0")
        let row = page.takeReports()
        guard case .focused(let anchor)? = row.last, row.count == 2, row.first == .left else {
            Issue.record("the row of boxes did not report once: \(row)")
            return
        }
        // The anchor spans the first box to the last.
        let first = try await page.viewportRect(of: "box0"), last = try await page.viewportRect(of: "box5")
        #expect(abs(anchor.rect.minX - first.minX) < 0.001 && abs(anchor.rect.maxX - last.maxX) < 0.001)
        // Moving along the row keeps the list: no new report.
        try await page.focus("box1")
        #expect(page.takeReports().isEmpty)
        // Typing a digit ends it, as in Safari, and the page moving on to the next box does not
        // bring it back.
        _ = try await page.view.evaluateJavaScript("(() => { const b = document.getElementById('box1'); b.value = '4'; b.dispatchEvent(new Event('input', { bubbles: true })); return true; })()")
        try await page.focus(nil)
        #expect(page.takeReports() == [.left])
        try await page.focus("box1")
        #expect(page.takeReports().count == 1, "leaving the row ends the typing, so the row shows again")
        _ = try await page.view.evaluateJavaScript("(() => { const c = document.getElementById('box1'); c.value = '5'; c.dispatchEvent(new Event('input', { bubbles: true })); return true; })()")
        try await page.focus("box2")
        #expect(page.takeReports() == [.left], "the next box of a row being typed in shows no list")
    }

    /// Names that join words: `otpCode`, `mfa_code`, `twoFactorCode`.
    @Test func aCamelCaseNameIsACodeField() async throws {
        let page = try await Page()
        defer { page.close() }
        try await page.focus("camel")
        #expect(page.takeReports().count == 1)
    }

    /// A picked code fills the focused box's own row, even with another one-character field on the
    /// page (a middle initial), and never all of it into one box.
    @Test func aCodeFillsTheFocusedRowOnly() async throws {
        let page = try await Page()
        defer { page.close() }
        try await page.focus("box2")
        let filled = try await page.view.evaluateJavaScript(VerificationPageScripts.fillScript(code: "482913"), in: nil,
                                                            contentWorld: WKContentWorld.world(name: VerificationPageScripts.world))
        #expect(filled as? Bool == true)
        let values = try await page.view.evaluateJavaScript(
            "['box0','box1','box2','box3','box4','box5','initial'].map((id) => document.getElementById(id).value).join(',')") as? String
        #expect(values == "4,8,2,9,1,3,")
    }

    /// CEF adds the channel after the page's world exists: a field focused before then reports at
    /// the ready hook, and only once.
    @Test func aFieldFocusedBeforeTheChannelReportsWhenItIsReady() async throws {
        let page = try await Page(ready: "window.__testReady === true")
        defer { page.close() }
        try await page.focus("annotated")
        #expect(page.takeReports().isEmpty)
        _ = try await page.inWorld("window.__testReady = true; window.\(OneTimeCodeFieldScript.readyHook)(); return true")
        let reports = page.takeReports()
        guard case .focused? = reports.first, reports.count == 1 else {
            Issue.record("the ready hook did not report the focused field once: \(reports)")
            return
        }
        _ = try await page.inWorld("window.\(OneTimeCodeFieldScript.readyHook)(); return true")
        #expect(page.takeReports().isEmpty)
    }

    @Test(arguments: ["promo", "email", "search", "name", "initial"])
    func otherFieldsNeverReport(id: String) async throws {
        let page = try await Page()
        defer { page.close() }
        try await page.focus(id)
        try await page.focus(nil)
        #expect(page.takeReports().isEmpty)
    }

    @Test func theEmailDetectorsReportIsNoWatcherReport() {
        #expect(OneTimeCodeFieldReport(body: ["waiting": true]) == nil)
        #expect(OneTimeCodeFieldReport(body: #"{"waiting":true}"#) == nil)
        #expect(OneTimeCodeFieldReport(body: #"{"codeField":null}"#) == .left)
        #expect(OneTimeCodeFieldReport(body: #"{"codeField":{"x":1,"y":2,"width":0,"height":4,"viewportWidth":10,"viewportHeight":10}}"#) == nil)
    }

    // MARK: The list

    /// A fake system service: where the list was asked to show, and a way to pick a code.
    final class FakeService {
        var shown: [(rect: CGRect, view: NSView)] = []
        var dismissals = 0
        var pick: (@MainActor @Sendable (String) -> Void)?
        var service: SystemOneTimeCodeService {
            SystemOneTimeCodeService(
                show: { [unowned self] rect, view, picked in self.shown.append((rect, view)); self.pick = picked },
                dismiss: { [unowned self] in self.dismissals += 1 }
            )
        }
    }

    @Test func theListShowsUnderTheFieldAndTypesThePickedCode() async throws {
        let fake = FakeService()
        let list = SystemOneTimeCodeList(service: fake.service, appIsActive: { true })
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = tab.contentView
        page.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.close() }

        list.update(.focused(VerificationFieldAnchor(rect: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.1))), in: tab, page: page)
        let shown = try #require(fake.shown.first)
        #expect(shown.view === page)
        // Top-left viewport fractions become the window's coordinates (origin at the bottom left):
        // the system service places its list under a rect in the window's coordinates.
        #expect(shown.rect == CGRect(x: 100, y: 120, width: 200, height: 30))
        #expect(list.isShown)

        fake.pick?("482913")
        #expect(!list.isShown)
        let filled = try await until { tab.commands.contains(.evaluate(VerificationPageScripts.fillScript(code: "482913"))) }
        #expect(filled, "the picked code was not typed into the page")
    }

    /// A page that does not fill its window: the rect is the field's place in the window, not in the page.
    @Test func theListIsPlacedInTheWindowsCoordinates() throws {
        let fake = FakeService()
        let list = SystemOneTimeCodeList(service: fake.service, appIsActive: { true })
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        tab.contentView.frame = NSRect(x: 200, y: 100, width: 400, height: 300)
        root.addSubview(tab.contentView)
        window.contentView = root
        window.orderFrontRegardless()
        defer { window.close() }

        list.update(.focused(VerificationFieldAnchor(rect: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.1))), in: tab, page: tab.contentView)
        let shown = try #require(fake.shown.first)
        #expect(shown.rect == CGRect(x: 300, y: 220, width: 200, height: 30))
    }

    /// The system has one list for the app: a page that left its field hides it only while it is
    /// that page's. Two panes: the person moves from A's code field to B's, and A's "left" arrives
    /// after B's list showed (another web content process).
    @Test func aPageThatLeftNeverHidesAnotherPagesList() throws {
        let fake = FakeService()
        let list = SystemOneTimeCodeList(service: fake.service, appIsActive: { true })
        let engine = MockBrowserEngine()
        let a = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let b = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.org/")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let panes = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        a.contentView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        b.contentView.frame = NSRect(x: 400, y: 0, width: 400, height: 300)
        panes.addSubview(a.contentView)
        panes.addSubview(b.contentView)
        window.contentView = panes
        window.orderFrontRegardless()
        defer { window.close() }

        let anchor = VerificationFieldAnchor(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.1))
        list.update(.focused(anchor), in: a, page: a.contentView)
        list.update(.focused(anchor), in: b, page: b.contentView)
        list.update(.left, in: a, page: a.contentView)
        #expect(fake.dismissals == 0)
        #expect(fake.shown.last?.view === b.contentView)
        list.update(.left, in: b, page: b.contentView)
        #expect(fake.dismissals == 1)
        #expect(!list.isShown)
    }

    /// An agent's tab, a hidden page or an inactive app never shows the person a code list.
    @Test func noListForAnAgentsTabOrAPageNotOnScreen() throws {
        let fake = FakeService()
        let anchor = VerificationFieldAnchor(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.1))
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        // Not in a window.
        SystemOneTimeCodeList(service: fake.service, appIsActive: { true }).update(.focused(anchor), in: tab, page: tab.contentView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = tab.contentView
        window.orderFrontRegardless()
        defer { window.close() }
        // Another app is active.
        SystemOneTimeCodeList(service: fake.service, appIsActive: { false }).update(.focused(anchor), in: tab, page: tab.contentView)
        // An agent drives the tab.
        tab.markAgentDriven()
        SystemOneTimeCodeList(service: fake.service, appIsActive: { true }).update(.focused(anchor), in: tab, page: tab.contentView)
        #expect(fake.shown.isEmpty)
    }

    /// The terminal and cmux's own fields never show codes: the app keeps asking AppKit for
    /// annotated fields only, so the page's code field is the one place the list appears.
    @Test func theAppStillOptsItsOwnFieldsOutOfCodes() throws {
        var url = URL(fileURLWithPath: #filePath)
        while url.path != "/", !FileManager.default.fileExists(atPath: url.appendingPathComponent("Resources/Info.plist").path) {
            url.deleteLastPathComponent()
        }
        let data = try Data(contentsOf: url.appendingPathComponent("Resources/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac"] as? Bool == true)
    }

    private func until(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
