import AppKit
import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextRemoteLocalhost
@testable import CmuxNextRemoteLocalhostService
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextApp

/// The egress switch's choice is its Cloud machine's (https://github.com/manaflow-ai/cmux/issues/76303): every
/// Cloud browser tab of that machine shows and takes it, it outlives a relaunch, and only a Cloud browser tab (a
/// tab bound to a proxy machine that carries every host) has one.
@MainActor
struct CloudBrowserEgressServiceTests {
    private static let secret = String(repeating: "s", count: 40)

    private static func service(_ defaults: UserDefaults) -> RemoteLocalhostService {
        RemoteLocalhostService(machines: MachineRegistry(local: DaemonService()), environment: [:], defaults: defaults)
    }

    private static func bind(_ service: RemoteLocalhostService, tab: String, machine: String) {
        let page = NSObject()
        service.expectPage(page, machine: machine)
        service.adoptPage(page, key: tab)
    }

    @Test func aCloudBrowserTabStartsAutomaticAndFollowsItsMachinesChoice() async {
        let defaults = ChatMachineSignInBindingTests.defaults()
        let service = Self.service(defaults)
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_1"
        #expect(service.setProxyMachine(machine, name: "Cloud", port: 41_000, username: "v2-ab", password: Self.secret, everyHost: true))
        Self.bind(service, tab: "tab-a", machine: machine)
        Self.bind(service, tab: "tab-b", machine: machine)
        #expect(service.cloudBrowser(ofTab: "tab-a")?.egress == .automatic)
        #expect(service.cloudBrowser(ofTab: "tab-a")?.name == "Cloud")
        #expect(service.tabs(boundTo: machine) == ["tab-a", "tab-b"])

        // Localhost changes sides: the tabs move to the other store, never sharing this Mac's localhost data.
        #expect(await service.setCloudBrowserEgress(.local, machine: machine) == .recreate)
        #expect(await service.setCloudBrowserEgress(.local, machine: machine) == RemoteLocalhostService.EgressChange.none)
        #expect(service.cloudBrowser(ofTab: "tab-b")?.egress == .local)
        #expect(service.cloudBrowserEgress(machine: machine) == .local)

        // A relaunch keeps it.
        let relaunched = Self.service(defaults)
        #expect(relaunched.cloudBrowserEgress(machine: machine) == .local)

        // Back to automatic: nothing is kept.
        #expect(await service.setCloudBrowserEgress(.automatic, machine: machine) == .recreate)
        #expect(Self.service(defaults).cloudBrowserEgress(machine: machine) == .automatic)
    }

    @Test func onlyACloudBrowserTabHasASwitch() async {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let ownPorts = RemoteLocalhostService.proxyMachinePrefix + "m_2"
        #expect(service.setProxyMachine(ownPorts, name: "Old", port: 41_001, username: "v2-cd", password: Self.secret))
        Self.bind(service, tab: "tab-old", machine: ownPorts)
        #expect(service.cloudBrowser(ofTab: "tab-old") == nil)
        #expect(await service.setCloudBrowserEgress(.cloud, machine: ownPorts) == RemoteLocalhostService.EgressChange.none)
        #expect(service.cloudBrowser(ofTab: "tab-unbound") == nil)
    }

    @Test func theAppShowsWhereEachPageLoadsFrom() async {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_3"
        service.setProxyMachine(machine, name: "Cloud", port: 41_002, username: "v2-ef", password: Self.secret, everyHost: true)
        Self.bind(service, tab: "tab", machine: machine)
        let localhost = URL(string: "http://localhost:5173/"), github = URL(string: "https://github.com/")
        #expect(service.egressSwitch(ofTab: "tab", url: localhost)?.leavesFromCloud == true)
        #expect(service.egressSwitch(ofTab: "tab", url: github)?.leavesFromCloud == false)
        await service.setCloudBrowserEgress(.cloud, machine: machine)
        #expect(service.egressSwitch(ofTab: "tab", url: github)
            == BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud"))
        #expect(service.egressSwitch(ofTab: "other", url: github) == nil)
    }

    @Test func onlyThisMacsLocalhostGetsAStoreOfItsOwn() async {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_4"
        service.setProxyMachine(machine, name: "Cloud", port: 41_003, username: "v2-gh", password: Self.secret, everyHost: true)
        let cloudKey = service.cloudStoreKey(machine: machine, egress: .automatic)
        #expect(service.cloudStoreKey(machine: machine, egress: .cloud) == cloudKey)
        #expect(cloudKey == RemoteLocalhostService.machineKey(registryID: machine))
        #expect(service.cloudStoreKey(machine: machine, egress: .local) != cloudKey)
        // Between automatic and every site from the machine, localhost stays the machine's: same store, a reload.
        #expect(await service.setCloudBrowserEgress(.cloud, machine: machine) == .reload)
    }

    @Test func switchingEgressRecreatesBlankAndLoadedTabsWhenLocalhostChangesSides() async {
        _ = NSApplication.shared
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_5"
        service.setProxyMachine(machine, name: "Cloud", port: 41_004, username: "v2-ij", password: Self.secret, everyHost: true)
        Self.bind(service, tab: "tab-blank", machine: machine)
        Self.bind(service, tab: "tab-loaded", machine: machine)

        let engine = MockBrowserEngine(kind: .cef)
        let loadedURL = URL(string: "http://localhost:3000/")!
        let blankTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let loadedTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: loadedURL))
        let entries = ["tab-blank": BrowserEntry(tab: blankTab), "tab-loaded": BrowserEntry(tab: loadedTab)]
        var recreated: [(String, URL?)] = []

        // Automatic -> local: localhost changes sides, so both loaded and blank tabs recreate in the other store.
        await service.chooseEgress(.local, fromTab: "tab-loaded", browser: { entries[$0] }, recreate: { recreated.append(($0, $1)) })?.value
        #expect(recreated.map(\.0) == ["tab-blank", "tab-loaded"])
        #expect(recreated.map(\.1) == [nil, loadedURL])
        #expect(blankTab.commands.isEmpty)
        #expect(loadedTab.commands == [.load(loadedURL)])

        // Local -> cloud: localhost changes back to the Cloud machine, recreating both tabs again.
        recreated.removeAll()
        await service.chooseEgress(.cloud, fromTab: "tab-blank", browser: { entries[$0] }, recreate: { recreated.append(($0, $1)) })?.value
        #expect(recreated.map(\.0) == ["tab-blank", "tab-loaded"])

        // Cloud -> automatic: same store, so only the loaded tab reloads and nothing recreates.
        recreated.removeAll()
        await service.chooseEgress(.automatic, fromTab: "tab-loaded", browser: { entries[$0] }, recreate: { recreated.append(($0, $1)) })?.value
        #expect(recreated.isEmpty)
        #expect(blankTab.commands.isEmpty)
        #expect(loadedTab.commands == [.load(loadedURL), .reload])
    }

    @Test func switchingStoresClosesOldStoreListener() async throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_close"
        service.setProxyMachine(machine, name: "Cloud", port: 41_005, username: "v2-kl", password: Self.secret, everyHost: true)
        await service.setCloudBrowserEgress(.local, machine: machine)
        let localKey = service.cloudStoreKey(machine: machine, egress: .local)
        let config = try #require(await service.boundConfiguration(forProxyMachine: machine, url: URL(string: "http://localhost:3000/"), base: BrowserTabConfiguration()))
        let localPort = try #require(config.machineStore?.proxyPort)
        #expect(service.proxy.machinePorts[localKey] == localPort)

        // Switching back to cloud closes the old `#this-mac` listener so lingering workers cannot reuse it.
        #expect(await service.setCloudBrowserEgress(.cloud, machine: machine) == .recreate)
        #expect(service.proxy.machinePorts[localKey] == nil)
        #expect(service.proxy.route(forListenerPort: localPort) == nil)
    }

    @Test func restoredCloudBrowserTabFailsClosedBeforeProxyMachineRegisters() async throws {
        let defaults = ChatMachineSignInBindingTests.defaults()
        let first = Self.service(defaults)
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_restore"
        first.setProxyMachine(machine, name: "Cloud", port: 41_006, username: "v2-mn", password: Self.secret, everyHost: true)
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 99), kind: .browser))
        Self.bind(first, tab: tab.id, machine: machine)
        await first.setCloudBrowserEgress(.cloud, machine: machine)

        // After relaunch, before setProxyMachine runs, neither public nor loopback URLs fall back into the Mac profile store.
        let relaunched = Self.service(defaults)
        let github = try #require(URL(string: "https://github.com/"))
        let localhost = try #require(URL(string: "http://localhost:3000/"))
        #expect(relaunched.storePlan(for: tab, url: github) == .blank)
        #expect(relaunched.storePlan(for: tab, url: localhost) == .blank)
        #expect(await relaunched.configuration(for: tab, url: github, base: BrowserTabConfiguration()) == nil)
        #expect(await relaunched.configuration(for: tab, url: localhost, base: BrowserTabConfiguration()) == nil)
    }

    @Test func togglingEgressWhileTabIsWakingPreservesHeldURL() async throws {
        _ = NSApplication.shared
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_waking"
        service.setProxyMachine(machine, name: "Cloud", port: 41_007, username: "v2-op", password: Self.secret, everyHost: true)
        Self.bind(service, tab: "tab-waking", machine: machine)
        await service.setCloudBrowserEgress(.cloud, machine: machine)

        let loadedURL = try #require(URL(string: "https://example.com/"))
        let wakingTab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let entry = BrowserEntry(tab: wakingTab)
        entry.state.holdAddress(whileWaking: BrowserTabState(url: loadedURL, title: "Example"))
        var recreated: [(String, URL?)] = []

        // Live URL is still nil while the recreated Chromium page boots; toggling egress again must keep the held URL.
        await service.chooseEgress(.local, fromTab: "tab-waking", browser: { $0 == "tab-waking" ? entry : nil },
                                   recreate: { recreated.append(($0, $1)) })?.value
        #expect(recreated.count == 1)
        #expect(recreated.first?.0 == "tab-waking")
        #expect(recreated.first?.1 == loadedURL)

        // Switching back to .cloud then .automatic (same store) still reloads the waking tab.
        await service.setCloudBrowserEgress(.cloud, machine: machine)
        await service.chooseEgress(.automatic, fromTab: "tab-waking", browser: { $0 == "tab-waking" ? entry : nil },
                                   recreate: { recreated.append(($0, $1)) })?.value
        #expect(wakingTab.commands == [.reload])
    }

    @Test func queuedReroutesPreserveLatestTargetIncludingBlankTab() throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        let routing = SignInBrowserRouting(localhost: service, offTheRecord: OffTheRecordProfiles())
        let first = try #require(URL(string: "https://first.example/"))
        let second = try #require(URL(string: "https://second.example/"))

        #expect(routing.takeQueuedReroute(for: "tab-q") == nil)
        routing.queueReroute(for: "tab-q", url: first)
        routing.queueReroute(for: "tab-q", url: second)
        #expect(routing.takeQueuedReroute(for: "tab-q") == .some(second))
        #expect(routing.takeQueuedReroute(for: "tab-q") == nil)

        // A queued nil target (blank New Tab) is distinct from no queued reroute.
        routing.queueReroute(for: "tab-q", url: nil)
        let blank = routing.takeQueuedReroute(for: "tab-q")
        #expect(blank != nil)
        #expect(blank == .some(nil))
    }
}
