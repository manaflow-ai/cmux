#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Settings → Browser → Open New Pages takes effect for every browser tab, whichever way it
/// came (T118, Aziz 2026-12-19: "the iPhone setting for mirroring browsers vs on iPhone vs
/// automatic isn't taking effect for all browser tabs"). Each path a tab comes by, under each
/// choice: a public page, a signed-in site and a blank tab land where the rule says. A tab the
/// person switched themselves keeps their choice, that tab only.
@MainActor @Suite(.serialized) struct BrowserOpenDefaultEveryTabTests {
    /// How a browser tab comes to this iPhone.
    enum Path: String, CaseIterable, CustomTestStringConvertible {
        /// The Mac's tab, open before this iPhone first listed the Mac (a fresh install, a newly
        /// paired Mac, a build that never listed it): a workspace opened from the list, the tab grid.
        case openBeforeTheFirstList
        /// The Mac's tab opened after the first list (on the Mac, by an agent, Duplicate Tab).
        case newOnTheMac
        /// The Mac restarted (an update) and restored the tab under a new surface id.
        case restoredByTheMac
        /// The tab was open when the person changed the setting (no new list).
        case openWhenTheSettingChanged
        /// The setting changed while the app was closed; the next launch lists the tab.
        case openAcrossARelaunch
        /// Open Link on a terminal's link (the Mac's Cmd-click).
        case terminalLink
        /// A page's link that opens a new tab.
        case pageLink
        /// Open Address in New Tab.
        case addressInNewTab
        /// New Browser Tab from the (+) menu (a blank tab).
        case newBrowserTab

        var testDescription: String { rawValue }
    }

    static let publicPage = URL(string: "https://example.com/docs")!
    static let signInSite = URL(string: "https://github.com/manaflow-ai/cmux/pull/1")!

    /// Where each page goes under each choice (`BrowserPagePlacement`'s table).
    static func expected(_ url: URL?, _ choice: BrowserOpenDefault) -> BrowserPagePlacement.Target {
        switch (choice, url) {
        case (.stream, _): .stream
        case (.phone, _): .phone
        case (.automatic, publicPage): .phone
        case (.automatic, _): .stream
        }
    }

    /// The choice that isn't `choice` and puts `url` somewhere else (else any other).
    static func other(than choice: BrowserOpenDefault, for url: URL?) -> BrowserOpenDefault {
        BrowserOpenDefault.allCases.first { $0 != choice && expected(url, $0) != expected(url, choice) }
            ?? BrowserOpenDefault.allCases.first { $0 != choice }!
    }

    /// Preferences of the test's own, with the choice saved as Settings → Browser saves it.
    func defaults(_ choice: BrowserOpenDefault) -> (UserDefaults, SettingsStore) {
        let name = "open-default-every-tab-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = SettingsStore(defaults: defaults)
        settings.browserOpenDefault = choice
        return (defaults, settings)
    }

    func native(_ defaults: UserDefaults, file: UserDefaults? = nil) -> NativeBrowserTabs {
        let native = NativeBrowserTabs(defaults: file ?? self.file())
        native.preference = { BrowserOpenDefault.current(defaults) }
        native.readMacHTML = { _, _ in "<html></html>" }
        return native
    }

    /// Where the tabs keep what they keep between launches (this build: preferences of their own).
    func file() -> UserDefaults {
        let name = "open-default-tabs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func until(_ check: () -> Bool) async {
        for _ in 0..<400 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// `ws-cmux` (on `mac-studio`) linked to a Mac that streams its browser tabs, with a Mac that
    /// opens tabs.
    func linkedSource(_ native: NativeBrowserTabs) -> (AppStore, WorkspaceTabsSource, MockWorkspaceCreationBackend) {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let directory = StreamedBrowserDirectory()
        let mac = MacBrowser()
        directory.opener = { mac }
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend),
                                         native: native, streamed: directory)
        return (store, source, backend)
    }

    /// Opens a tab at `url` by `path` under `choice`; returns where it shows (and the tab's id).
    func open(_ url: URL, by path: Path, under choice: BrowserOpenDefault) async throws -> (target: BrowserPagePlacement.Target, tab: String) {
        let mac = "mac-studio"
        switch path {
        case .openBeforeTheFirstList:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            native.listed(macID: mac, browserTabs: [(id: "s1", url: url)], resources: ["s1": "tab_a"])
            return (native.isNative(tab: "s1", macID: mac) ? .phone : .stream, "s1")
        case .newOnTheMac:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            native.listed(macID: mac, browserTabs: [])
            native.listed(macID: mac, browserTabs: [(id: "s2", url: url)])
            return (native.isNative(tab: "s2", macID: mac) ? .phone : .stream, "s2")
        case .restoredByTheMac:
            // Listed under the other choice, then the setting changed, then the Mac restarted.
            let (saved, settings) = defaults(Self.other(than: choice, for: url))
            let native = native(saved)
            native.listed(macID: mac, browserTabs: [(id: "s4", url: url)], resources: ["s4": "tab_heavy"])
            settings.browserOpenDefault = choice
            native.listed(macID: mac, browserTabs: [(id: "s31", url: url)], resources: ["s31": "tab_heavy"])
            return (native.isNative(tab: "s31", macID: mac) ? .phone : .stream, "s31")
        case .openWhenTheSettingChanged:
            let (saved, settings) = defaults(Self.other(than: choice, for: url))
            let native = native(saved)
            native.listed(macID: mac, browserTabs: [])
            native.listed(macID: mac, browserTabs: [(id: "s5", url: url)])
            // Settings → Browser: no new list comes; the open tab moves.
            settings.browserOpenDefault = choice
            await until { native.isNative(tab: "s5", macID: mac) == (Self.expected(url, choice) == .phone) }
            return (native.isNative(tab: "s5", macID: mac) ? .phone : .stream, "s5")
        case .openAcrossARelaunch:
            let saved = file()
            let (before, _) = defaults(Self.other(than: choice, for: url))
            let first = native(before, file: saved)
            first.listed(macID: mac, browserTabs: [])
            first.listed(macID: mac, browserTabs: [(id: "s6", url: url)])
            let (after, _) = defaults(choice)
            let relaunched = native(after, file: saved)
            relaunched.listed(macID: mac, browserTabs: [(id: "s6", url: url)])
            return (relaunched.isNative(tab: "s6", macID: mac) ? .phone : .stream, "s6")
        case .terminalLink:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            let (store, source, _) = linkedSource(native)
            await source.openLink(url, fromTab: "t-zsh")
            let opened = try #require(store.workspace(id: "ws-cmux")?.tabs.last)
            #expect(opened.url == url && opened.kind == .browser)
            return (native.isNative(tab: opened.id, macID: mac) ? .phone : .stream, opened.id)
        case .pageLink:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            let (_, source, _) = linkedSource(native)
            let request = RemoteBrowserOpenTab(request: 1, url: url.absoluteString, disposition: .foregroundTab, userGesture: true)
            let id = try #require(await source.openLinkTab(request, from: "t-docs"))
            return (native.isNative(tab: id, macID: mac) ? .phone : .stream, id)
        case .addressInNewTab:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            let (_, source, _) = linkedSource(native)
            let id = try #require(await source.openAddressInNewTab(url.absoluteString, besides: "t-docs"))
            return (native.isNative(tab: id, macID: mac) ? .phone : .stream, id)
        case .newBrowserTab:
            let (saved, _) = defaults(choice)
            let native = native(saved)
            let (_, source, _) = linkedSource(native)
            let id = try #require(await source.requestTab(WorkspaceTabsSource.option(.browser)))
            return (native.isNative(tab: id, macID: mac) ? .phone : .stream, id)
        }
    }

    // MARK: Every path, every choice

    @Test(arguments: Path.allCases, BrowserOpenDefault.allCases)
    func aPublicPageLandsWhereTheSettingSays(_ path: Path, _ choice: BrowserOpenDefault) async throws {
        // New Browser Tab has no address: a blank tab.
        let url: URL? = path == .newBrowserTab ? nil : Self.publicPage
        let placed = try await open(url ?? Self.publicPage, by: path, under: choice)
        #expect(placed.target == Self.expected(url, choice), "\(path.rawValue) under \(choice.rawValue)")
    }

    @Test(arguments: Path.allCases.filter { $0 != .newBrowserTab }, BrowserOpenDefault.allCases)
    func aSignedInSiteLandsWhereTheSettingSays(_ path: Path, _ choice: BrowserOpenDefault) async throws {
        let placed = try await open(Self.signInSite, by: path, under: choice)
        #expect(placed.target == Self.expected(Self.signInSite, choice), "\(path.rawValue) under \(choice.rawValue)")
    }

    /// What the phone can never load streams under every choice, by every path.
    @Test(arguments: [Path.openBeforeTheFirstList, .openWhenTheSettingChanged, .restoredByTheMac, .terminalLink])
    func aMacOnlyPageAlwaysStreams(_ path: Path) async throws {
        for choice in BrowserOpenDefault.allCases {
            let placed = try await open(URL(string: "file:///Users/me/Desktop/shot.png")!, by: path, under: choice)
            #expect(placed.target == .stream, "\(path.rawValue) under \(choice.rawValue)")
        }
    }

    // MARK: The person's choice, per tab

    /// Open on iPhone and Mirror from Mac are the person's, for that tab only: a change of the
    /// setting moves the other tabs and never those.
    @Test func thePersonsChoiceWinsForThatTabOnly() async {
        let (saved, settings) = defaults(.stream)
        let native = native(saved)
        let mac = "mac-studio"
        let tabs: [(id: String, url: URL?)] = [("opened", Self.signInSite), ("mirrored", Self.publicPage), ("rule", Self.publicPage)]
        native.listed(macID: mac, browserTabs: tabs)
        #expect(tabs.allSatisfy { !native.isNative(tab: $0.id, macID: mac) })
        // Open on iPhone on one tab, then Always on iPhone, then Mirror from Mac on another.
        native.open(tab: "opened", macID: mac, at: Self.signInSite)
        settings.browserOpenDefault = .phone
        await until { native.isNative(tab: "rule", macID: mac) }
        #expect(native.isNative(tab: "mirrored", macID: mac) && native.isNative(tab: "rule", macID: mac))
        _ = native.close(tab: "mirrored", macID: mac)

        settings.browserOpenDefault = .stream
        await until { !native.isNative(tab: "rule", macID: mac) }
        #expect(!native.isNative(tab: "rule", macID: mac), "the rule's tab follows the setting")
        #expect(native.isNative(tab: "opened", macID: mac), "Open on iPhone stays on the phone")

        settings.browserOpenDefault = .automatic
        await until { native.isNative(tab: "rule", macID: mac) }
        #expect(native.isNative(tab: "rule", macID: mac))
        #expect(!native.isNative(tab: "mirrored", macID: mac), "Mirror from Mac stays mirrored")
        #expect(native.isNative(tab: "opened", macID: mac), "a signed-in site the person opened here stays here")
    }

    /// A tab opened on this iPhone (a terminal's link) before its Mac lists it moves with the
    /// setting too.
    @Test func aTabOpenedHereFollowsASettingChange() async throws {
        let (saved, settings) = defaults(.stream)
        let native = native(saved)
        let (store, source, _) = linkedSource(native)
        await source.openLink(Self.publicPage, fromTab: "t-zsh")
        let opened = try #require(store.workspace(id: "ws-cmux")?.tabs.last)
        #expect(!native.isNative(tab: opened.id, macID: "mac-studio"))
        settings.browserOpenDefault = .automatic
        await until { native.isNative(tab: opened.id, macID: "mac-studio") }
        #expect(native.isNative(tab: opened.id, macID: "mac-studio"))
    }

    /// A page the person browsed on the phone (typed an address, followed a link) is theirs: a
    /// change of the setting doesn't take it from under them.
    @Test func aPageBrowsedOnThePhoneStaysThere() async throws {
        let (saved, settings) = defaults(.phone)
        let native = native(saved)
        native.listed(macID: "mac", browserTabs: [("a", Self.publicPage), ("b", Self.publicPage)])
        let model = try #require(native.model(tab: "a", macID: "mac"))
        model.personNavigated?()
        settings.browserOpenDefault = .stream
        await until { !native.isNative(tab: "b", macID: "mac") }
        #expect(!native.isNative(tab: "b", macID: "mac"))
        #expect(native.isNative(tab: "a", macID: "mac"))
    }

    /// The Mac restarts and lists its tabs under new surface ids: a tab the person mirrored keeps
    /// it (its resource id), the others follow the setting.
    @Test func aRestoredTabKeepsThePersonsChoice() {
        let (saved, _) = defaults(.phone)
        let native = native(saved)
        native.listed(macID: "mac", browserTabs: [("s4", Self.publicPage), ("s5", Self.publicPage)], resources: ["s4": "tab-a", "s5": "tab-b"])
        _ = native.close(tab: "s5", macID: "mac")
        let onPhone = native.listed(macID: "mac", browserTabs: [("s31", Self.publicPage), ("s32", Self.publicPage)],
                                    resources: ["s31": "tab-a", "s32": "tab-b"])
        #expect(onPhone == ["s31"])
        #expect(!native.isNative(tab: "s32", macID: "mac"), "mirrored before the restart, mirrored after")
    }

    /// Choices are kept across launches; the setting of the next launch places the other tabs.
    @Test func choicesOutliveARelaunch() {
        let saved = file()
        let (automatic, settings) = defaults(.automatic)
        let first = native(automatic, file: saved)
        first.listed(macID: "mac", browserTabs: [("a", Self.publicPage), ("b", Self.publicPage), ("c", Self.signInSite)])
        _ = first.close(tab: "b", macID: "mac")
        first.open(tab: "c", macID: "mac", at: Self.signInSite)
        settings.browserOpenDefault = .stream
        let relaunched = native(automatic, file: saved)
        relaunched.listed(macID: "mac", browserTabs: [("a", Self.publicPage), ("b", Self.publicPage), ("c", Self.signInSite)])
        #expect(!relaunched.isNative(tab: "a", macID: "mac"), "Always Stream")
        #expect(!relaunched.isNative(tab: "b", macID: "mac"))
        #expect(relaunched.isNative(tab: "c", macID: "mac"), "Open on iPhone outlives the relaunch")
    }

    /// The same list again, the same choice: nothing moves and nothing is written (a Mac's page
    /// that went to another kind of site keeps where it was placed).
    @Test func aListThatChangesNothingMovesNothing() async {
        let (saved, _) = defaults(.automatic)
        let native = native(saved)
        native.listed(macID: "mac", browserTabs: [("a", Self.publicPage)])
        #expect(native.isNative(tab: "a", macID: "mac"))
        #expect(native.listed(macID: "mac", browserTabs: [("a", Self.signInSite)]).isEmpty)
        #expect(native.isNative(tab: "a", macID: "mac"), "placed once per choice")
    }
}
#endif
