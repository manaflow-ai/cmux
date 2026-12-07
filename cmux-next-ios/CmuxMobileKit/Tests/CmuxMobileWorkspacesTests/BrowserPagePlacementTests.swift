#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileTransport
import Darwin
import Foundation
import Testing
import UIKit
import WebKit
@testable import CmuxMobileWorkspaces

/// Settings → Browser → Open New Pages: each choice against each kind of page, and the
/// rule placing a tab once (the person's Open on iPhone / Mirror from Mac wins after).
@MainActor @Suite(.serialized) struct BrowserPagePlacementTests {
    typealias Placement = BrowserPagePlacement

    func defaults() -> UserDefaults {
        let name = "browser-placement-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func native(_ preference: BrowserOpenDefault, readsFiles: Bool = true, saved: UserDefaults? = nil) -> NativeBrowserTabs {
        let native = NativeBrowserTabs(defaults: saved ?? defaults())
        native.preference = { preference }
        native.seedWindow = .zero
        if readsFiles { native.readMacHTML = { _, _ in "<html><title>Report</title><h1>Report</h1></html>" } }
        return native
    }

    func until(_ check: () -> Bool) async {
        for _ in 0..<400 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: The rule, every choice × every page kind

    @Test(arguments: [
        // Automatic
        ("https://example.com/docs", BrowserOpenDefault.automatic, true, Placement.Target.phone, Placement.Reason.publicPage),
        ("file:///Users/me/artifacts/report.html", .automatic, true, .phone, .htmlFile),
        ("https://github.com/manaflow-ai/cmux/pull/1", .automatic, true, .stream, .signInSite),
        ("https://app.example.com/login", .automatic, true, .stream, .signInSite),
        ("https://accounts.example.com/", .automatic, true, .stream, .signInSite),
        ("http://localhost:3000/", .automatic, true, .phone, .forwardedLocalhost),
        ("http://localhost:3000/", .automatic, false, .stream, .localhostNotForwarded),
        ("http://studio.local:5000", .automatic, true, .stream, .privateNetwork),
        ("http://mac-mini.tail137216.ts.net:3000", .automatic, true, .stream, .privateNetwork),
        ("file:///Users/me/shot.png", .automatic, true, .stream, .macOnly),
        ("view-source:https://example.com", .automatic, true, .stream, .macOnly),
        ("about:blank", .automatic, true, .stream, .blank),
        // Always on iPhone
        ("https://example.com/docs", .phone, true, .phone, .alwaysPhone),
        ("file:///Users/me/artifacts/report.html", .phone, true, .phone, .htmlFile),
        ("https://github.com/manaflow-ai/cmux/pull/1", .phone, true, .phone, .alwaysPhone),
        ("http://localhost:3000/", .phone, true, .phone, .forwardedLocalhost),
        ("http://localhost:3000/", .phone, false, .stream, .localhostNotForwarded),
        ("http://studio.local:5000", .phone, true, .phone, .alwaysPhone),
        ("file:///Users/me/shot.png", .phone, true, .stream, .macOnly),
        ("about:blank", .phone, true, .phone, .alwaysPhone),
        // Always stream
        ("https://example.com/docs", .stream, true, .stream, .alwaysStream),
        ("file:///Users/me/artifacts/report.html", .stream, true, .stream, .alwaysStream),
        ("http://localhost:3000/", .stream, true, .stream, .alwaysStream),
        ("about:blank", .stream, true, .stream, .alwaysStream),
    ])
    func eachChoiceForEachKindOfPage(_ address: String, _ preference: BrowserOpenDefault, _ forwards: Bool,
                                     _ target: Placement.Target, _ reason: Placement.Reason) {
        let decision = Placement.decide(URL(string: address), preference: preference, forwardsLocalhost: forwards)
        #expect(decision == Placement(target, reason), "\(address) with \(preference)")
    }

    @Test func noAddressIsABlankTab() {
        #expect(Placement.decide(nil, preference: .automatic, forwardsLocalhost: true) == Placement(.stream, .blank))
        #expect(Placement.kind(of: nil) == .blank)
    }

    @Test(arguments: [
        ("https://www.github.com/x", true), ("https://gist.github.com/x", true), ("https://linear.app/cmux/issue/CMUX-1", true),
        ("https://docs.google.com/document/d/1", true), ("https://example.com/oauth/authorize", true),
        ("https://example.com/auth/callback", true), ("https://example.com/signin", true),
        ("https://example.com/", false), ("https://developer.mozilla.org/en-US/", false), ("https://example.com/author", false),
        ("https://notgithub.com/", false), ("https://example.com/logins-are-fun", false),
    ])
    func signInSites(_ address: String, _ needs: Bool) throws {
        #expect(Placement.needsMacSignIn(try #require(URL(string: address))) == needs, "\(address)")
    }

    @Test func htmlFilesByExtension() throws {
        for (address, html) in [("file:///a/report.html", true), ("file:///a/REPORT.HTM", true), ("file:///a/x.xhtml", true),
                                ("file:///a/notes.md", false), ("https://example.com/a.html", false)] {
            #expect(Placement.isMacHTMLFile(try #require(URL(string: address))) == html, "\(address)")
        }
    }

    @Test func theSettingIsReadFromItsKey() {
        let saved = defaults()
        // On iPhone by default (Aziz, 2026-12-04): the Mac's sign-in comes when the person allows it.
        #expect(BrowserOpenDefault.current(saved) == .phone, "an install that never chose")
        #expect(BrowserOpenDefault.fallback == .phone)
        saved.set("stream", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .stream)
        saved.set("automatic", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .automatic, "an install that picked Automatic keeps it")
        saved.set("bogus", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .phone)
        let store = SettingsStore(defaults: saved)
        store.browserOpenDefault = .phone
        #expect(BrowserOpenDefault.current(saved) == .phone, "Settings writes the key the tabs read")
    }

    @Test func theDefaultStillStreamsWhatOnlyTheMacCanOpen() {
        let native = native(BrowserOpenDefault.fallback)
        #expect(native.placement(for: URL(string: "https://github.com/manaflow-ai/cmux/pull/1"), macID: "mac") == Placement(.phone, .alwaysPhone))
        #expect(native.placement(for: URL(string: "file:///Users/me/shot.png"), macID: "mac") == Placement(.stream, .macOnly))
        #expect(native.placement(for: URL(string: "http://localhost:3000/"), macID: "mac") == Placement(.stream, .localhostNotForwarded))
    }

    @Test func aWebPageOnThePhoneSaysNothingAndAnHTMLFileSaysWhereItCameFrom() {
        // A page that opens signed out stays as it is: no line about the Mac's sign-ins (Aziz, 2026-12-04).
        #expect(Placement(.phone, .alwaysPhone).notice(macName: "Studio") == nil)
        #expect(Placement(.phone, .publicPage).notice(macName: "Studio") == nil)
        #expect(Placement(.phone, .forwardedLocalhost).notice(macName: "Studio") == nil)
        #expect(Placement(.phone, .htmlFile).notice(macName: "Studio") == "Opened on this iPhone from Studio.")
        #expect(Placement(.stream, .signInSite).notice(macName: "Studio") == nil)
    }

    // MARK: Placing tabs once

    @Test func tabsOpenBeforeTheFirstListStayAsTheyWere() {
        let native = native(.automatic)
        let first = native.listed(macID: "mac", browserTabs: [("t1", URL(string: "https://example.com")), ("t2", URL(string: "file:///r/report.html"))])
        #expect(first.isEmpty)
        #expect(!native.isNative(tab: "t1", macID: "mac") && !native.isNative(tab: "t2", macID: "mac"))
        #expect(native.isPlaced(tab: "t1", macID: "mac"))
    }

    @Test func aNewTabOpensWhereTheRuleSays() {
        let native = native(.automatic)
        native.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com"))])
        let onPhone = native.listed(macID: "mac", browserTabs: [
            ("old", URL(string: "https://example.com")),
            ("report", URL(string: "file:///Users/me/artifacts/report.html")),
            ("pr", URL(string: "https://github.com/manaflow-ai/cmux/pull/1")),
            ("docs", URL(string: "https://example.org/docs")),
            ("dev", URL(string: "http://localhost:3000")),
        ])
        #expect(onPhone == ["report", "docs"])
        #expect(native.isNative(tab: "report", macID: "mac"))
        #expect(!native.isNative(tab: "pr", macID: "mac"), "a signed-in site streams")
        #expect(!native.isNative(tab: "dev", macID: "mac"), "this Mac doesn't forward localhost")
        #expect(native.lastPlacement[NativeBrowserTabs.key(tab: "pr", macID: "mac")] == Placement(.stream, .signInSite))
    }

    @Test func alwaysStreamLeavesEveryNewTabOnTheMac() {
        let native = native(.stream)
        native.listed(macID: "mac", browserTabs: [])
        let onPhone = native.listed(macID: "mac", browserTabs: [("a", URL(string: "https://example.com")), ("b", URL(string: "file:///r.html"))])
        #expect(onPhone.isEmpty)
    }

    @Test func alwaysOnIPhoneOpensSignedInSitesHereToo() {
        let native = native(.phone)
        native.listed(macID: "mac", browserTabs: [])
        let onPhone = native.listed(macID: "mac", browserTabs: [("pr", URL(string: "https://github.com/x")), ("img", URL(string: "file:///a.png"))])
        #expect(onPhone == ["pr"], "a Mac-only file still streams")
    }

    @Test func anHTMLFileStaysMirroredWhenNoLinkReadsFiles() {
        let native = native(.automatic, readsFiles: false)
        native.listed(macID: "mac", browserTabs: [])
        #expect(native.listed(macID: "mac", browserTabs: [("r", URL(string: "file:///r/report.html"))]).isEmpty)
    }

    @Test func thePersonsChoiceWinsOverTheRule() {
        let native = native(.automatic)
        native.listed(macID: "mac", browserTabs: [])
        native.listed(macID: "mac", browserTabs: [("docs", URL(string: "https://example.org"))])
        #expect(native.isNative(tab: "docs", macID: "mac"))
        // Mirror from Mac: the tab stays mirrored on the next lists.
        _ = native.close(tab: "docs", macID: "mac")
        native.listed(macID: "mac", browserTabs: [("docs", URL(string: "https://example.org"))])
        #expect(!native.isNative(tab: "docs", macID: "mac"))
        #expect(native.place(tab: "docs", macID: "mac", url: URL(string: "https://example.org")) == nil, "placed once")
    }

    @Test func aTabSentToTheMacOnPurposeStaysThere() {
        let native = native(.phone)
        native.listed(macID: "mac", browserTabs: [])
        native.keepWhereItIs(tab: "link", macID: "mac")
        #expect(native.listed(macID: "mac", browserTabs: [("link", URL(string: "https://example.com"))]).isEmpty)
    }

    @Test func aPlaceholderTabKeepsItsPlacementWhenItBecomesReal() {
        let native = native(.automatic)
        native.listed(macID: "mac", browserTabs: [])
        native.place(tab: "pending-1", macID: "mac", url: URL(string: "https://example.org"))
        native.rename(tab: "pending-1", to: "s12")
        #expect(native.isPlaced(tab: "s12", macID: "mac") && native.isNative(tab: "s12", macID: "mac"))
        #expect(native.listed(macID: "mac", browserTabs: [("s12", URL(string: "https://example.org"))]).isEmpty)
    }

    @Test func placementsAreRememberedAcrossLaunches() {
        let saved = defaults()
        let first = native(.automatic, saved: saved)
        first.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com"))])
        first.listed(macID: "mac", browserTabs: [("old", nil), ("new", URL(string: "https://example.org"))])
        _ = first.close(tab: "new", macID: "mac")
        let relaunched = native(.automatic, saved: saved)
        // Not a first list any more, and both tabs were placed: nothing moves.
        #expect(relaunched.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com")), ("new", URL(string: "https://example.org"))]).isEmpty)
        #expect(relaunched.listed(macID: "mac", browserTabs: [("later", URL(string: "https://example.net"))]) == ["later"])
    }

    // MARK: A Mac with thousands of browser tabs (iPhone 17 Pro Max, 2026-12-07)

    /// A store on a file of its own, as the app's is, written no more often than `pace`.
    func onFile(_ url: URL, older: UserDefaults? = nil, pace: Duration = .milliseconds(20)) -> NativeBrowserTabs {
        let native = NativeBrowserTabs(disk: .file(url, olderIn: older ?? defaults(), pace: pace))
        native.preference = { .phone }
        native.seedWindow = .zero
        return native
    }

    func file() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "browser-tabs-\(UUID().uuidString)", directoryHint: .isDirectory).appending(path: "tabs.plist")
    }

    /// The Mac's 3,000 browser tabs, fifty at a time, as the Workspaces list reads them while it scrolls.
    func pieces(of count: Int = 3_000) -> [(tabs: [(id: String, url: URL?)], resources: [String: String])] {
        stride(from: 0, to: count, by: 50).map { start in
            let ids = (start..<min(start + 50, count)).map { "s\(40_000 + $0)" }
            return (ids.map { (id: $0, url: URL(string: "https://example.org/\($0)")) },
                    Dictionary(uniqueKeysWithValues: ids.map { ($0, "tab_\($0)") }))
        }
    }

    /// The placed list held 1,000 tabs, oldest out first. Over that, a tab still open was dropped
    /// and placed again the next time it was listed, which dropped another: a scroll down and up
    /// the Workspaces list placed tabs without end, and each one wrote the whole list (1,291
    /// writes in 21 s on the phone). Each tab is placed once now, and a list that changes nothing
    /// writes nothing.
    @Test func aMacWithThousandsOfTabsPlacesEachOnce() async {
        let url = file()
        let native = onFile(url)
        native.listed(macID: "mac", browserTabs: [])
        var placed = 0
        for piece in pieces() { placed += native.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).count }
        #expect(placed == 3_000)
        await native.saved()
        let writes = native.writes
        #expect(writes <= 3, "3,000 tabs new to this iPhone are a few writes, not one a tab: \(writes)")
        // Down and up the list twice more.
        for piece in pieces() + pieces().reversed() + pieces() {
            #expect(native.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).isEmpty)
        }
        await native.saved()
        #expect(native.writes == writes, "a list that changes nothing writes nothing")
        // The next launch reads the file: every tab is still placed, under its tab id and its resource id.
        let relaunched = onFile(url)
        for piece in pieces() {
            #expect(relaunched.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).isEmpty)
        }
        let restored = pieces().map { piece in
            (piece.tabs.map { (id: "r" + $0.id, url: $0.url) }, Dictionary(uniqueKeysWithValues: piece.resources.map { ("r" + $0.key, $0.value) }))
        }
        for piece in restored {
            #expect(relaunched.listed(macID: "mac", browserTabs: piece.0, resources: piece.1).isEmpty, "the Mac restarted: the same tabs under new ids")
        }
    }

    /// Past the cap the tabs not seen for longest go. A tab its Mac still lists is seen at each
    /// list, so it stays however many tabs open and close after it.
    @Test func aTabStillListedIsTheLastToGo() {
        let native = NativeBrowserTabs(disk: .defaults(defaults()), placedCap: 10)
        native.preference = { .phone }
        native.seedWindow = .zero
        let keep = (id: "keep", url: URL(string: "https://example.com"))
        native.listed(macID: "mac", browserTabs: [keep])
        for turn in 1...40 {
            let new = (id: "new-\(turn)", url: URL(string: "https://example.org/\(turn)"))
            #expect(native.listed(macID: "mac", browserTabs: [keep, new]) == [new.id], "only the new tab is placed")
        }
        #expect(native.isPlaced(tab: "keep", macID: "mac"))
        #expect(native.isPlaced(tab: "new-40", macID: "mac"))
        #expect(!native.isPlaced(tab: "new-1", macID: "mac"), "a tab not listed since goes")
    }

    /// The first launch with the file takes the three values an older build kept in the
    /// preferences, and removes them from there once the file holds them.
    @Test func theFileTakesWhatAnOlderBuildKept() async {
        let older = defaults()
        let before = native(.phone, saved: older)
        before.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com"))], resources: ["old": "tab_old"])
        #expect(before.listed(macID: "mac", browserTabs: [("page", URL(string: "https://example.org"))], resources: ["page": "tab_page"]) == ["page"])
        #expect(older.stringArray(forKey: NativeBrowserTabsDisk.placedKey)?.count == 4)

        let url = file()
        let updated = onFile(url, older: older)
        #expect(updated.isNative(tab: "page", macID: "mac") && updated.isPlaced(tab: "old", macID: "mac"))
        await updated.saved()
        #expect(FileManager.default.fileExists(atPath: url.path))
        for key in [NativeBrowserTabsDisk.entriesKey, NativeBrowserTabsDisk.placedKey, NativeBrowserTabsDisk.seededKey] {
            #expect(older.object(forKey: key) == nil, "\(key) left the preferences")
        }
        // The launch after: the file alone.
        let next = onFile(url)
        #expect(next.isNative(tab: "page", macID: "mac"))
        #expect(next.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com")), ("page", URL(string: "https://example.org"))]).isEmpty)
        #expect(next.listed(macID: "mac", browserTabs: [("later", URL(string: "https://example.net"))]) == ["later"], "not a first list: a new tab is placed")
    }

    /// I61: the Mac restarts (an update) and restores its tabs under new surface ids. A tab
    /// listed before is the same tab (its `tab_` resource id): never placed again, so a tab on
    /// a dev server that isn't running stays mirrored instead of opening on the phone.
    @Test func aTabTheMacRestoredAfterARestartIsNotANewTab() {
        let native = native(.automatic)
        native.macForwardsLocalhost = { _ in true }
        native.forwarder = LocalhostForwarder { _, _ in throw CancellationError() }
        let dev = URL(string: "http://127.0.0.1:8791/")
        native.listed(macID: "mac", browserTabs: [("s4", dev)], resources: ["s4": "tab-heavy"])
        // After the restart: the same tab, a new surface id, and a tab that is really new.
        let onPhone = native.listed(macID: "mac", browserTabs: [("s31", dev), ("s32", URL(string: "https://example.org"))],
                                    resources: ["s31": "tab-heavy", "s32": "tab-docs"])
        #expect(onPhone == ["s32"], "only the new tab is placed")
        #expect(!native.isNative(tab: "s31", macID: "mac"), "the restored localhost tab stays mirrored")
        #expect(native.isPlaced(tab: "s31", macID: "mac"))
    }

    /// Placements saved before resource ids were kept: the next list notes them, so a restart
    /// after that still finds the tab.
    @Test func aTabPlacedBeforeResourceIDsAreKeptLearnsItsResourceID() {
        let saved = defaults()
        let first = native(.automatic, saved: saved)
        first.listed(macID: "mac", browserTabs: [("s4", URL(string: "https://example.com"))])
        let relaunched = native(.automatic, saved: saved)
        relaunched.listed(macID: "mac", browserTabs: [("s4", URL(string: "https://example.com"))], resources: ["s4": "tab-a"])
        #expect(relaunched.listed(macID: "mac", browserTabs: [("s9", URL(string: "https://example.com"))],
                                  resources: ["s9": "tab-a"]).isEmpty)
    }

    /// A page Automatic put on the phone that can't load here (the Mac's dev server isn't
    /// running) goes back to the Mac's page, which shows what the Mac's tab shows.
    @Test func aPageTheRulePutOnThePhoneThatCantLoadGoesBackToTheMirror() async throws {
        let native = native(.automatic)
        native.macForwardsLocalhost = { _ in true }
        native.mirrorAvailable = { _ in true }
        native.forwarder = LocalhostForwarder { _, port in
            throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
        }
        native.listed(macID: "mac", browserTabs: [])
        let port = try freePort()
        #expect(native.listed(macID: "mac", browserTabs: [("dev", URL(string: "http://127.0.0.1:\(port)/"))]) == ["dev"])
        let model = try #require(native.model(tab: "dev", macID: "mac"))
        let window = UIWindow(frame: model.webView.frame)
        window.addSubview(model.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<2000 where native.isNative(tab: "dev", macID: "mac") { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!native.isNative(tab: "dev", macID: "mac"), "the tab shows the Mac's page: \(String(describing: model.problem))")
        #expect(model.problem == nil, "no card about the phone")
        #expect(native.forwarder?.ports.isEmpty == true, "nothing on the phone shows the port")
    }

    /// The person put it there (Always on iPhone): the page stays, and says the server isn't running.
    @Test func aPageThePersonPutOnThePhoneSaysTheServerIsNotRunning() async throws {
        let native = native(.phone)
        native.macForwardsLocalhost = { _ in true }
        native.mirrorAvailable = { _ in true }
        native.forwarder = LocalhostForwarder { _, port in
            throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
        }
        native.listed(macID: "mac", browserTabs: [])
        let port = try freePort()
        #expect(native.listed(macID: "mac", browserTabs: [("dev", URL(string: "http://127.0.0.1:\(port)/"))]) == ["dev"])
        let model = try #require(native.model(tab: "dev", macID: "mac"))
        let window = UIWindow(frame: model.webView.frame)
        window.addSubview(model.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<2000 where model.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        let problem = try #require(model.problem)
        #expect(native.isNative(tab: "dev", macID: "mac"))
        #expect(problem.macRefused)
        #expect(NativeBrowserPage.title(problem, label: "127.0.0.1:\(port)", macName: "Studio") == "Server Not Running")
        #expect(NativeBrowserPage.detail(problem, macName: "Studio")
                == "Nothing is listening on port \(port) on Studio. Start the server on Studio, then try again.")
        native.drop(tab: "dev", macID: "mac")
    }

    /// Before the Mac's link answers this launch, its capabilities are unknown: a restored
    /// localhost page tries (the Mac answers for itself) instead of saying "Update cmux".
    @Test func unknownCapabilitiesDoNotSayTheMacIsOld() {
        let native = native(.automatic)
        native.forwarder = LocalhostForwarder { _, _ in throw CancellationError() }
        native.macForwardsLocalhost = { _ in nil }
        let model = native.open(tab: "dev", macID: "mac", at: URL(string: "http://127.0.0.1:8791/"))
        #expect(model.problem == nil)
        native.drop(tab: "dev", macID: "mac")
    }

    /// A port nothing listens on (bound, never listening, closed at once).
    func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(UInt32(0x7f00_0001).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard bound else { throw POSIXError(.EIO) }
        return UInt16(bigEndian: address.sin_port)
    }

    @Test func aPlacedTabMakesNoWebViewUntilShown() {
        let native = native(.automatic)
        native.listed(macID: "mac", browserTabs: [])
        native.listed(macID: "mac", browserTabs: [("docs", URL(string: "https://example.org/a"))])
        let model = native.model(tab: "docs", macID: "mac")
        #expect(model?.url?.absoluteString == "https://example.org/a", "made on first show, at the Mac's address")
    }

    // MARK: An HTML file on the Mac, shown on the phone

    @Test func anHTMLFileFromTheMacLoadsInThePhonesWebView() async throws {
        let native = native(.automatic)
        let file = try #require(URL(string: "file:///Users/me/artifacts/report.html"))
        let model = native.open(tab: "report", macID: "mac", at: file)
        await until { model.title == "Report" }
        #expect(model.title == "Report")
        #expect(model.url == file, "the bar shows the Mac's file, not about:blank")
        #expect(model.problem == nil)
    }

    @Test func aFileTheMacWontReadSaysWhyAndOffersTheMirror() async throws {
        let native = native(.automatic)
        native.readMacHTML = { _, _ in throw ProbeError() }
        let file = try #require(URL(string: "file:///private/tmp/report.html"))
        let model = native.open(tab: "report", macID: "mac", at: file)
        await until { model.problem != nil }
        #expect(model.problem?.isMacOnly == true)
        #expect(model.problem?.detail?.contains("couldn't read report.html") == true)
    }

    struct ProbeError: LocalizedError { var errorDescription: String? { "/private/tmp isn't inside a workspace folder." } }
}
#endif
