import CmuxNextBrowserCore
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextRemoteLocalhost
@testable import CmuxNextRemoteLocalhostService
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextApp

/// ``RemoteLocalhostService/configuration(for:url:base:)`` for a tab opened for a sign-in callback, over every
/// machine such a tab can be bound to: each takes another way through the function.
@MainActor @Suite(.serialized)
struct SignInCallbackConfigurationTests {
    /// What the tab is bound to.
    enum Bound: String, CaseIterable, Sendable {
        case thisMac, cloudAutomatic, cloudLocal, cloudEverySite, cloudOwnPorts, cloudNotRegistered
        case sshMachine, sshMachineWithEgress, machineGone

        /// Whether the machine is there, so the callback itself has a page.
        var isThere: Bool { self != .cloudNotRegistered && self != .machineGone }
        /// A Cloud machine that is not there answers nothing at all; any other tab still has the provider's page.
        var showsTheProvider: Bool { self != .cloudNotRegistered }
    }

    struct Fixture {
        let service: RemoteLocalhostService
        let tab: TabModel
        let machine: String?
    }

    static func fixture(_ bound: Bound) async throws -> Fixture {
        let machines = MachineRegistry(local: DaemonService())
        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: ChatMachineSignInBindingTests.defaults())
        let cloud = RemoteLocalhostService.proxyMachinePrefix + "m_" + bound.rawValue
        let loose = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 7), kind: .browser))
        func register(everyHost: Bool) {
            service.setProxyMachine(cloud, name: "Cloud", port: 41_020, username: "v2-cb", password: String(repeating: "s", count: 40),
                                    everyHost: everyHost)
        }
        switch bound {
        case .thisMac: return Fixture(service: service, tab: loose, machine: nil)
        case .machineGone: return Fixture(service: service, tab: loose, machine: "gone")
        case .cloudNotRegistered: return Fixture(service: service, tab: loose, machine: cloud)
        case .cloudOwnPorts:
            register(everyHost: false)
            return Fixture(service: service, tab: loose, machine: cloud)
        case .cloudAutomatic, .cloudLocal, .cloudEverySite:
            register(everyHost: true)
            let egress: CloudBrowserEgress = bound == .cloudLocal ? .local : bound == .cloudEverySite ? .cloud : .automatic
            await service.setCloudBrowserEgress(egress, machine: cloud)
            try #require(service.cloudBrowserEgress(machine: cloud) == egress)
            return Fixture(service: service, tab: loose, machine: cloud)
        case .sshMachine, .sshMachineWithEgress:
            let ssh = try TabMachineColorTests.sshMachine(machines)
            var capabilities = [DaemonCapability.loopbackForward.rawValue]
            if bound == .sshMachineWithEgress { capabilities.append(DaemonCapability.remoteEgress.rawValue) }
            ssh.daemon.store.noteHandshake(DaemonIdentity(capabilities: capabilities, registryID: "reg-callback", generation: "callback"))
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [
                PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 43), kind: .browser)]),
            ])
            // The store takes the registry's id from the tree, not from the handshake; without one there is no route.
            ssh.daemon.store.apply(snapshot: DaemonTree(registryID: "reg-callback", workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "dev", screens: [screen])]))
            let tab = try #require(ssh.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)
            return Fixture(service: service, tab: tab, machine: ssh.machineID)
        }
    }

    static let others = ["http://localhost:8101/callback", "http://localhost:8100/other", "http://127.0.0.1:8100/callback",
                         "http://m-1.cloud-desktop.localhost/"]

    @Test(arguments: Bound.allCases)
    func aCallbackTabHasNoOtherLocalhostPage(_ bound: Bound) async throws {
        let f = try await Self.fixture(bound), base = BrowserTabConfiguration()
        defer { f.service.proxy.stop() }
        let page = NSObject()
        var current = true
        f.service.expectCallbackPage(page, machine: f.machine, port: 8100, owner: "approval", current: { current })
        f.service.adoptPage(page, key: f.tab.id)
        try #require(f.service.isSignInApprovalTab(f.tab.id))

        for other in Self.others {
            let url = try #require(URL(string: other))
            let configuration = await f.service.configuration(for: f.tab, url: url, base: base)
            #expect(configuration == nil, "\(bound): \(other)")
            #expect(f.service.storePlan(for: f.tab, url: url) == .blank, "\(bound): \(other)")
        }
        let callback = try #require(URL(string: "http://localhost:8100/callback?code=ok"))
        let shown = await f.service.configuration(for: f.tab, url: callback, base: base)
        #expect((shown != nil) == bound.isThere, "\(bound): the callback")
        let provider = try #require(URL(string: "https://provider.example/authorize"))
        let asked = await f.service.configuration(for: f.tab, url: provider, base: base)
        #expect((asked != nil) == bound.showsTheProvider, "\(bound): the provider's page")

        current = false
        let late = await f.service.configuration(for: f.tab, url: callback, base: base)
        #expect(late == nil, "\(bound): the callback after its sign-in ended")
    }

    /// The sign-in ends while the machine's route starts: the callback asked for before has no page any more.
    @Test func aSignInThatEndsInTheWaitHasNoPage() async throws {
        let f = try await Self.fixture(.cloudAutomatic)
        defer { f.service.proxy.stop() }
        let page = NSObject()
        var asked = 0
        f.service.expectCallbackPage(page, machine: f.machine, port: 8100, owner: "approval", current: { asked += 1; return asked == 1 })
        f.service.adoptPage(page, key: f.tab.id)
        let callback = try #require(URL(string: "http://localhost:8100/callback?code=ok"))
        let shown = await f.service.configuration(for: f.tab, url: callback, base: BrowserTabConfiguration())
        #expect(shown == nil)
        #expect(asked == 2)
    }

    /// A Cloud browser tab that is no callback tab (#79904): what loads from this Mac is in the person's own profile,
    /// what loads from the machine is in the machine's store.
    @Test(arguments: [(Bound.cloudAutomatic, true, false), (.cloudLocal, false, false), (.cloudEverySite, true, true)])
    func aPlainCloudTabKeepsItsStores(_ bound: Bound, localhostIsTheMachines: Bool, sitesAreTheMachines: Bool) async throws {
        let f = try await Self.fixture(bound), base = BrowserTabConfiguration()
        defer { f.service.proxy.stop() }
        let page = NSObject()
        f.service.expectPage(page, machine: try #require(f.machine))
        f.service.adoptPage(page, key: f.tab.id)
        for (address, machines) in [("http://localhost:3000/", localhostIsTheMachines), ("https://github.com/", sitesAreTheMachines)] {
            let url = try #require(URL(string: address))
            let configuration = try #require(await f.service.configuration(for: f.tab, url: url, base: base), "\(bound): \(address)")
            #expect((configuration.machineStore != nil) == machines, "\(bound): \(address)")
            #expect(configuration.initialURL == url, "\(bound): \(address)")
        }
    }
}
