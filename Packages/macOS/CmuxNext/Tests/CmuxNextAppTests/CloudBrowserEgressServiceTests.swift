import AppKit
import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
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

    @Test func sshWorkspaceBrowserTabsReuseCloudEgressSwitchAndProxy() async throws {
        _ = NSApplication.shared
        let defaults = ChatMachineSignInBindingTests.defaults()
        let appServices = AppServices(environment: AppEnvironment.current([:]))
        let machines = MachineRegistry(local: DaemonService())
        let host = try SSHHost(destination: SSHDestination(parsing: "dev@devbox.example")).named("devbox")
        let ssh = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                    paths: SSHPaths(root: URL(fileURLWithPath: "/private/tmp/cn-ssh-egress-unused")),
                                    environment: { [:] }, mainWork: appServices.mainWork)
        machines.add(ssh)
        ssh.daemon.store.noteHandshake(DaemonIdentity(
            capabilities: [DaemonCapability.loopbackForward.rawValue, DaemonCapability.remoteEgress.rawValue],
            registryID: "reg-ssh-devbox",
            generation: "ssh-egress"
        ))
        let browserSnap = TabSnapshot(surface: SurfaceID(rawValue: 42), kind: .browser)
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [browserSnap])])
        ssh.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "dev", screens: [screen])]))
        let tab = try #require(ssh.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)

        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults)
        defer { service.proxy.stop() }

        let localhost = try #require(URL(string: "http://localhost:3000/"))
        let internalDev = try #require(URL(string: "http://internal-dev.corp:8080/"))

        // Starts in automatic mode: egress switch is available for the SSH workspace tab.
        #expect(service.cloudBrowser(ofTab: tab.id)?.machine == ssh.machineID)
        #expect(service.cloudBrowser(ofTab: tab.id)?.egress == .automatic)
        #expect(service.egressSwitch(ofTab: tab.id, url: localhost)?.leavesFromCloud == true)
        #expect(service.egressSwitch(ofTab: tab.id, url: internalDev)?.leavesFromCloud == false)

        // In automatic mode, localhost uses the SSH host's derived proxy store.
        let autoLocal = try #require(await service.configuration(for: tab, url: localhost, base: BrowserTabConfiguration()))
        #expect(autoLocal.machineStore?.machineName == "devbox")
        #expect(autoLocal.navigationGuard == .loopbackOnly)

        // Switching egress to `.cloud` routes remote-only URLs through the SSH host's proxy with tunnelsEveryHost.
        #expect(await service.setCloudBrowserEgress(.cloud, machine: ssh.machineID) == .recreate)
        #expect(service.egressSwitch(ofTab: tab.id, url: internalDev)?.leavesFromCloud == true)
        let proxiedInternal = try #require(await service.configuration(for: tab, url: internalDev, base: BrowserTabConfiguration()))
        let proxyPort = try #require(proxiedInternal.machineStore?.proxyPort)
        #expect(proxiedInternal.navigationGuard == .none)
        #expect(service.proxy.route(forListenerPort: proxyPort)?.tunnelsEveryHost == true)
        #expect(service.proxy.route(forListenerPort: proxyPort)?.destination(host: "internal-dev.corp") == .machine)

        // Switching to `.local` uses a separate store and closes the old listener.
        #expect(await service.setCloudBrowserEgress(.local, machine: ssh.machineID) == .recreate)
        #expect(service.proxy.route(forListenerPort: proxyPort) == nil)
    }

    @Test func remoteDaemonWithoutRemoteEgressCapabilityHidesEgressSwitch() throws {
        _ = NSApplication.shared
        let defaults = ChatMachineSignInBindingTests.defaults()
        let appServices = AppServices(environment: AppEnvironment.current([:]))
        let machines = MachineRegistry(local: DaemonService())
        let host = try SSHHost(destination: SSHDestination(parsing: "dev@oldbox.example")).named("oldbox")
        let ssh = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                    paths: SSHPaths(root: URL(fileURLWithPath: "/private/tmp/cn-ssh-oldbox-unused")),
                                    environment: { [:] }, mainWork: appServices.mainWork)
        machines.add(ssh)
        ssh.daemon.store.noteHandshake(DaemonIdentity(
            capabilities: [DaemonCapability.loopbackForward.rawValue],
            registryID: "reg-ssh-oldbox",
            generation: "ssh-old"
        ))
        let browserSnap = TabSnapshot(surface: SurfaceID(rawValue: 43), kind: .browser)
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [browserSnap])])
        ssh.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "old", screens: [screen])]))
        let tab = try #require(ssh.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)

        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults)
        #expect(service.cloudBrowser(ofTab: tab.id) == nil)
    }
}
