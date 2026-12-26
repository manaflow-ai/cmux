#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileTransport
import Darwin
import Foundation
import Testing
import UIKit
import WebKit
import CmuxMobileArtifacts
@testable import CmuxMobileWorkspaces

/// Settings → Browser → Open New Pages: each choice against each kind of page, and the
/// rule placing a tab once per choice (the person's Open on iPhone / Mirror from Mac wins).
@MainActor @Suite(.serialized) struct BrowserPagePlacementTests {
    typealias Placement = BrowserPagePlacement

    func defaults() -> UserDefaults {
        let name = "browser-placement-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// `saved`: a database of its own, as the app's is, each change written at once (a relaunch
    /// reads it); else a store kept for the test only.
    func native(_ preference: BrowserOpenDefault, readsFiles: Bool = true, saved: URL? = nil) -> NativeBrowserTabs {
        let native = saved.map { NativeBrowserTabs(disk: .database($0)) } ?? NativeBrowserTabs.unsaved()
        native.preference = { preference }
        if readsFiles { native.macFiles = ClosureMacFileReader { _ in Data("<html><title>Report</title><h1>Report</h1></html>".utf8) } }
        return native
    }

    /// Where a test's database of browser tabs goes.
    func file() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "browser-tabs-\(UUID().uuidString)", directoryHint: .isDirectory).appending(path: "tabs.sqlite")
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
        // A picture, movie or PDF on the Mac opens here with its page reader; a folder stays the Mac's.
        ("file:///Users/me/shot.png", .automatic, true, .phone, .htmlFile),
        ("file:///Users/me/clip.mov", .automatic, true, .phone, .htmlFile),
        ("file:///Users/me/Desktop/", .automatic, true, .stream, .macOnly),
        ("view-source:https://example.com", .automatic, true, .stream, .macOnly),
        ("about:blank", .automatic, true, .stream, .blank),
        // Always on iPhone
        ("https://example.com/docs", .phone, true, .phone, .alwaysPhone),
        ("file:///Users/me/artifacts/report.html", .phone, true, .phone, .htmlFile),
        ("https://github.com/manaflow-ai/cmux/pull/1", .phone, true, .phone, .alwaysPhone),
        ("http://localhost:3000/", .phone, true, .phone, .forwardedLocalhost),
        ("http://localhost:3000/", .phone, false, .stream, .localhostNotForwarded),
        ("http://studio.local:5000", .phone, true, .phone, .alwaysPhone),
        ("file:///Users/me/shot.png", .phone, true, .phone, .htmlFile),
        ("file:///Users/me/Desktop/", .phone, true, .stream, .macOnly),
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
        // Automatic by default (Aziz, 2026-12-17; On iPhone from 2026-12-04).
        #expect(BrowserOpenDefault.current(saved) == .automatic, "an install that never chose")
        #expect(BrowserOpenDefault.fallback == .automatic)
        saved.set("stream", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .stream)
        saved.set("phone", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .phone, "an install that picked Always on iPhone keeps it")
        saved.set("bogus", forKey: BrowserOpenDefault.defaultsKey)
        #expect(BrowserOpenDefault.current(saved) == .automatic)
        let store = SettingsStore(defaults: saved)
        store.browserOpenDefault = .phone
        #expect(BrowserOpenDefault.current(saved) == .phone, "Settings writes the key the tabs read")
    }

    /// A fresh install reads Automatic, in Settings and in the tabs, and opening Settings saves
    /// nothing: an install that never chose follows the default when it changes.
    @Test func aFreshInstallIsAutomaticAndOpeningSettingsSavesNoChoice() {
        let fresh = defaults()
        let store = SettingsStore(defaults: fresh)
        #expect(store.browserOpenDefault == .automatic)
        #expect(BrowserOpenDefault.current(fresh) == .automatic)
        #expect(fresh.object(forKey: BrowserOpenDefault.defaultsKey) == nil, "no choice written for the person")
    }

    /// A person who picked Always on iPhone (the default from 2026-12-04) keeps it after the
    /// default became Automatic, in Settings and in the tabs.
    @Test func anExplicitAlwaysOnIPhoneStaysOnIPhone() {
        let saved = defaults()
        saved.set(BrowserOpenDefault.phone.rawValue, forKey: BrowserOpenDefault.defaultsKey)
        let store = SettingsStore(defaults: saved)
        #expect(store.browserOpenDefault == .phone)
        #expect(BrowserOpenDefault.current(saved) == .phone)
        #expect(native(BrowserOpenDefault.current(saved)).placement(for: URL(string: "https://github.com/manaflow-ai/cmux/pull/1"), macID: "mac")
                == Placement(.phone, .alwaysPhone))
    }

    @Test func theDefaultStillStreamsWhatOnlyTheMacCanOpen() {
        let native = native(BrowserOpenDefault.fallback)
        #expect(native.placement(for: URL(string: "https://example.com/docs"), macID: "mac") == Placement(.phone, .publicPage))
        #expect(native.placement(for: URL(string: "https://github.com/manaflow-ai/cmux/pull/1"), macID: "mac") == Placement(.stream, .signInSite))
        #expect(native.placement(for: URL(string: "file:///Users/me/Desktop/"), macID: "mac") == Placement(.stream, .macOnly))
        #expect(native.placement(for: URL(string: "file:///Users/me/shot.png"), macID: "mac") == Placement(.phone, .htmlFile))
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

    /// T118: tabs open before this iPhone first listed their Mac follow the setting too (they
    /// stayed mirrored whatever it said).
    @Test func tabsOpenBeforeTheFirstListFollowTheSetting() {
        let native = native(.automatic)
        let first = native.listed(macID: "mac", browserTabs: [("t1", URL(string: "https://example.com")), ("t2", URL(string: "file:///r/report.html")),
                                                              ("t3", URL(string: "https://github.com/x"))])
        #expect(first == ["t1", "t2"])
        #expect(!native.isNative(tab: "t3", macID: "mac"))
        #expect(native.isPlaced(tab: "t3", macID: "mac"))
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
        let onPhone = native.listed(macID: "mac", browserTabs: [("pr", URL(string: "https://github.com/x")), ("dir", URL(string: "file:///a/"))])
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

    @Test func aTabMirroredOnPurposeStaysThere() {
        let native = native(.phone)
        native.listed(macID: "mac", browserTabs: [])
        _ = native.close(tab: "link", macID: "mac")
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
        let saved = file()
        let first = native(.automatic, saved: saved)
        first.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com"))])
        first.listed(macID: "mac", browserTabs: [("old", nil), ("new", URL(string: "https://example.org"))])
        _ = first.close(tab: "new", macID: "mac")
        let relaunched = native(.automatic, saved: saved)
        // Placed under this same choice: nothing moves.
        #expect(relaunched.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com")), ("new", URL(string: "https://example.org"))]).isEmpty)
        #expect(relaunched.listed(macID: "mac", browserTabs: [("later", URL(string: "https://example.net"))]) == ["later"])
    }

    /// The Mac restarts (an update) and restores its tabs under new surface ids: each is placed
    /// by the setting again, as it was before the restart (a restored `localhost` tab on a dev
    /// server that isn't running, I61, goes back to the mirror when its page can't load: see
    /// `aPageTheRulePutOnThePhoneThatCantLoadGoesBackToTheMirror`). A tab the person mirrored keeps
    /// that (its `tab_` resource id).
    @Test func aTabTheMacRestoredAfterARestartFollowsTheSettingAndThePersonsChoice() {
        let native = native(.automatic)
        native.listed(macID: "mac", browserTabs: [("s4", URL(string: "https://example.com")), ("s5", URL(string: "https://example.net"))],
                      resources: ["s4": "tab-heavy", "s5": "tab-mirrored"])
        _ = native.close(tab: "s5", macID: "mac")
        let onPhone = native.listed(macID: "mac", browserTabs: [("s31", URL(string: "https://example.com")), ("s32", URL(string: "https://example.net"))],
                                    resources: ["s31": "tab-heavy", "s32": "tab-mirrored"])
        #expect(onPhone == ["s31"])
        #expect(!native.isNative(tab: "s32", macID: "mac"), "mirrored by the person: still mirrored")
    }

    /// A choice made before resource ids were kept: the next list notes the tab's resource id, so a
    /// restart after that still finds the person's choice.
    @Test func aChoiceMadeBeforeResourceIDsAreKeptLearnsItsResourceID() {
        let saved = file()
        let first = native(.automatic, saved: saved)
        first.listed(macID: "mac", browserTabs: [("s4", URL(string: "https://example.com"))])
        _ = first.close(tab: "s4", macID: "mac")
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

    /// Automatic put a localhost page here, and the person picks Always on iPhone before it
    /// fails: the page follows the choice of now, it stays and says why.
    @Test func aPageThatFailsAfterTheSettingChangedFollowsTheNewSetting() async throws {
        var choice = BrowserOpenDefault.automatic
        let native = native(.automatic)
        native.preference = { choice }
        native.macForwardsLocalhost = { _ in true }
        native.mirrorAvailable = { _ in true }
        native.forwarder = LocalhostForwarder { _, port in
            throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
        }
        native.listed(macID: "mac", browserTabs: [])
        let port = try freePort()
        #expect(native.listed(macID: "mac", browserTabs: [("dev", URL(string: "http://127.0.0.1:\(port)/"))]) == ["dev"])
        choice = .phone
        native.preferenceChanged()
        let model = try #require(native.model(tab: "dev", macID: "mac"))
        let window = UIWindow(frame: model.webView.frame)
        window.addSubview(model.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<2000 where model.problem == nil && native.isNative(tab: "dev", macID: "mac") {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(native.isNative(tab: "dev", macID: "mac"), "Always on iPhone keeps the page here")
        #expect(model.problem?.macRefused == true)
        native.drop(tab: "dev", macID: "mac")
    }

    /// A change of the choice moves every tab, then cleans up the forwarded ports once (not once
    /// per tab: each cleanup reads every tab on the phone).
    @Test func aSettingChangeCleansUpPortsOnceForEveryTab() {
        var choice = BrowserOpenDefault.phone
        let native = native(.phone)
        native.preference = { choice }
        native.forwarder = LocalhostForwarder { _, _ in throw CancellationError() }
        let tabs: [(id: String, url: URL?)] = (0..<200).map { ("t\($0)", URL(string: "https://example.com/\($0)")) }
        #expect(native.listed(macID: "mac", browserTabs: tabs).count == 200)
        let before = native.portCleanups
        choice = .stream
        native.preferenceChanged()
        #expect(tabs.allSatisfy { !native.isNative(tab: $0.id, macID: "mac") })
        #expect(native.portCleanups - before == 1)
    }

    /// The rule takes a tab to the stream and later back: the phone's page opens at the Mac's
    /// address of then, never the old page it left.
    @Test func aTabTheRuleBringsBackOpensTheMacsPageOfThen() throws {
        var choice = BrowserOpenDefault.phone
        let native = native(.phone)
        native.preference = { choice }
        native.listed(macID: "mac", browserTabs: [("a", URL(string: "https://example.com/one"))])
        let first = try #require(native.model(tab: "a", macID: "mac"))
        choice = .stream
        native.preferenceChanged()
        #expect(!native.isNative(tab: "a", macID: "mac"))
        native.listed(macID: "mac", browserTabs: [("a", URL(string: "https://example.com/two"))])
        choice = .phone
        native.preferenceChanged()
        let again = try #require(native.model(tab: "a", macID: "mac"))
        #expect(again !== first, "a new page, not the old one paused")
        #expect(native.entries[NativeBrowserTabs.key(tab: "a", macID: "mac")]?.url == "https://example.com/two")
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
        native.macFiles = ClosureMacFileReader { _ in throw ProbeError() }
        let file = try #require(URL(string: "file:///private/tmp/report.html"))
        let model = native.open(tab: "report", macID: "mac", at: file)
        await until { model.problem != nil }
        #expect(model.problem?.isMacOnly == true)
        #expect(model.problem?.macFile == .other("/private/tmp isn't inside a workspace folder."), "\(String(describing: model.problem))")
    }

    struct ProbeError: LocalizedError { var errorDescription: String? { "/private/tmp isn't inside a workspace folder." } }
}
#endif
