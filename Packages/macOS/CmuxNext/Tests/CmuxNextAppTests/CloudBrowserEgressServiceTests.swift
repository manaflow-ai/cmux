import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextIcons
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
@MainActor @Suite(.serialized, .closesItsWindows)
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

    @Test func localEgressUsesLocalProfileStoreAndIsolatesCloudEgress() async throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_4"
        service.setProxyMachine(machine, name: "Cloud", port: 41_003, username: "v2-gh", password: Self.secret, everyHost: true)
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 40), kind: .browser))
        Self.bind(service, tab: tab.id, machine: machine)
        let profile = BrowserProfileID(rawValue: UUID())
        let base = BrowserTabConfiguration(profile: profile)
        let github = try #require(URL(string: "https://github.com/manaflow-ai/cmux"))
        let localhost = try #require(URL(string: "http://localhost:3000/"))
        let subLocalhost = try #require(URL(string: "http://app.localhost:5173/"))
        let ipv4Loopback = try #require(URL(string: "http://127.0.0.1:8080/"))
        let ipv6Loopback = try #require(URL(string: "http://[::1]:3000/"))
        let desktop = try #require(URL(string: "https://m4.cloud-desktop.localhost/"))
        let cloudKey = service.cloudStoreKey(machine: machine)
        #expect(cloudKey == RemoteLocalhostService.machineKey(registryID: machine))

        // Automatic (default): public/blank pages use the user's local cmux profile store (local cookies, no proxy);
        // loopback pages stay isolated in the Cloud machine's derived store behind RemoteLocalhostProxy.
        #expect(service.storePlan(for: tab, url: github) == .profile(.noLoopback))
        #expect(service.storePlan(for: tab, url: nil) == .profile(.noLoopback))
        let autoPublic = try #require(await service.configuration(for: tab, url: github, base: base))
        #expect(autoPublic.profile == profile)
        #expect(autoPublic.machineStore == nil)
        #expect(autoPublic.navigationGuard == .noLoopback)
        #expect(service.proxy.machinePorts[cloudKey] == nil)

        for loopback in [localhost, subLocalhost, ipv4Loopback, ipv6Loopback] {
            #expect(service.storePlan(for: tab, url: loopback) == .derived)
            let config = try #require(await service.configuration(for: tab, url: loopback, base: base))
            #expect(config.profile == profile)
            #expect(config.machineStore?.machineKey == cloudKey)
            #expect(config.navigationGuard == .loopbackOnly)
        }
        let autoPort = try #require(service.proxy.machinePorts[cloudKey])
        #expect(service.proxy.route(forListenerPort: autoPort)?.reachesPrivateNetworks == false)
        #expect(service.proxy.route(forListenerPort: autoPort)?.tunnelsEveryHost == false)

        // Cloud: every host (public, loopback, blank) stays in the isolated derived store — never local cookies.
        #expect(await service.setCloudBrowserEgress(.cloud, machine: machine) == .recreate)
        for url in [github, localhost, nil] as [URL?] {
            #expect(service.storePlan(for: tab, url: url) == .derived)
            let config = try #require(await service.configuration(for: tab, url: url, base: base))
            #expect(config.machineStore?.machineKey == cloudKey)
            #expect(config.navigationGuard == .none)
        }
        let cloudPort = try #require(service.proxy.machinePorts[cloudKey])
        #expect(service.proxy.route(forListenerPort: cloudPort)?.tunnelsEveryHost == true)
        #expect(service.proxy.route(forListenerPort: cloudPort)?.allowsDirectDestinations == false)

        // Local: every host (public and this Mac's loopback) uses the user's local profile store, separate from
        // the Cloud derived store, and closes the Cloud derived listener; Open Desktop URLs still fail closed.
        #expect(await service.setCloudBrowserEgress(.local, machine: machine) == .recreate)
        #expect(service.proxy.machinePorts[cloudKey] == nil)
        for url in [github, localhost, nil] as [URL?] {
            #expect(service.storePlan(for: tab, url: url) == .profile(.exceptCloudDesktop))
            let config = try #require(await service.configuration(for: tab, url: url, base: base))
            #expect(config.profile == profile)
            #expect(config.machineStore == nil)
            #expect(config.navigationGuard == .exceptCloudDesktop)
        }
        #expect(service.storePlan(for: tab, url: desktop) == .blank)
        #expect(await service.configuration(for: tab, url: desktop, base: base) == nil)
        #expect(service.proxy.machinePorts[cloudKey] == nil)
    }

    @Test func boundConfigurationMatchesStoreIsolationForEveryEgressMode() async throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_bound"
        service.setProxyMachine(machine, name: "Cloud", port: 41_010, username: "v2-st", password: Self.secret, everyHost: true)
        let incognito = BrowserProfileID(rawValue: UUID())
        let base = BrowserTabConfiguration(profile: incognito)
        let github = try #require(URL(string: "https://github.com/manaflow-ai/cmux"))
        let localhost = try #require(URL(string: "http://localhost:5173/"))
        let desktop = try #require(URL(string: "https://m1.cloud-desktop.localhost/"))
        let cloudKey = service.cloudStoreKey(machine: machine)

        // Automatic: public URL uses the caller's profile store (preserving incognito); loopback uses derived store.
        let autoPublic = try #require(await service.boundConfiguration(forProxyMachine: machine, url: github, base: base))
        #expect(autoPublic.profile == incognito)
        #expect(autoPublic.initialURL == github)
        #expect(autoPublic.machineStore == nil)
        #expect(autoPublic.navigationGuard == .noLoopback)

        let autoLoopback = try #require(await service.boundConfiguration(forProxyMachine: machine, url: localhost, base: base))
        #expect(autoLoopback.profile == incognito)
        #expect(autoLoopback.machineStore?.machineKey == cloudKey)
        #expect(autoLoopback.navigationGuard == .loopbackOnly)

        // Cloud: public URL also stays in the isolated derived store.
        await service.setCloudBrowserEgress(.cloud, machine: machine)
        let cloudPublic = try #require(await service.boundConfiguration(forProxyMachine: machine, url: github, base: base))
        #expect(cloudPublic.machineStore?.machineKey == cloudKey)
        #expect(cloudPublic.navigationGuard == .none)

        // Local: public and loopback both use the caller's profile store; Open Desktop fails closed.
        await service.setCloudBrowserEgress(.local, machine: machine)
        let localLoopback = try #require(await service.boundConfiguration(forProxyMachine: machine, url: localhost, base: base))
        #expect(localLoopback.profile == incognito)
        #expect(localLoopback.machineStore == nil)
        #expect(localLoopback.navigationGuard == .exceptCloudDesktop)
        #expect(await service.boundConfiguration(forProxyMachine: machine, url: desktop, base: base) == nil)
    }

    @Test func signInCallbackRestrictionStillFailsClosedOnCloudBrowserTab() async throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_cb"
        service.setProxyMachine(machine, name: "Cloud", port: 41_011, username: "v2-uv", password: Self.secret, everyHost: true)
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 41), kind: .browser))
        let page = NSObject()
        service.expectCallbackPage(page, machine: machine, port: 8100, owner: "approval", current: { true })
        service.adoptPage(page, key: tab.id)
        let wrongLoopback = try #require(URL(string: "http://localhost:9999/steal"))
        let allowedCallback = try #require(URL(string: "http://localhost:8100/callback?code=ok"))
        #expect(service.storePlan(for: tab, url: wrongLoopback) == .blank)
        #expect(await service.configuration(for: tab, url: wrongLoopback, base: BrowserTabConfiguration()) == nil)
        #expect(service.storePlan(for: tab, url: allowedCallback) == .derived)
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

        // Cloud -> automatic: public pages move back to the local profile store and loopback guards tighten to .loopbackOnly,
        // so both blank and loaded tabs recreate cleanly.
        recreated.removeAll()
        await service.chooseEgress(.automatic, fromTab: "tab-loaded", browser: { entries[$0] }, recreate: { recreated.append(($0, $1)) })?.value
        #expect(recreated.map(\.0) == ["tab-blank", "tab-loaded"])
        #expect(blankTab.commands.isEmpty)
        #expect(loadedTab.commands == [.load(loadedURL)])
    }

    @Test func switchingStoresClosesOldStoreListener() async throws {
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_close"
        service.setProxyMachine(machine, name: "Cloud", port: 41_005, username: "v2-kl", password: Self.secret, everyHost: true)
        await service.setCloudBrowserEgress(.cloud, machine: machine)
        let cloudKey = service.cloudStoreKey(machine: machine)
        let config = try #require(await service.boundConfiguration(forProxyMachine: machine, url: URL(string: "https://github.com/"), base: BrowserTabConfiguration()))
        let cloudPort = try #require(config.machineStore?.proxyPort)
        #expect(service.proxy.machinePorts[cloudKey] == cloudPort)

        // Switching to `.local` moves every site to the local profile store and closes the Cloud listener so
        // lingering Service Workers or unrecreated tabs cannot keep using the Cloud tunnel.
        #expect(await service.setCloudBrowserEgress(.local, machine: machine) == .recreate)
        #expect(service.proxy.machinePorts[cloudKey] == nil)
        #expect(service.proxy.route(forListenerPort: cloudPort) == nil)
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
        // The store takes the registry's id from the tree, not from the handshake; without one there is no proxy.
        ssh.daemon.store.apply(snapshot: DaemonTree(registryID: "reg-ssh-devbox", workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "dev", screens: [screen])]))
        let tab = try #require(ssh.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)

        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults)
        defer { service.proxy.stop() }

        let localhost = try #require(URL(string: "http://localhost:3000/"))
        let internalDev = try #require(URL(string: "http://internal-dev.corp:8080/"))

        // An SSH host browses every site through the host by default, as cmux Classic's `cmux ssh` (cmux#76980), and its
        // switch draws a computer, not the cloud.
        #expect(service.cloudBrowser(ofTab: tab.id)?.machine == ssh.machineID)
        #expect(service.cloudBrowser(ofTab: tab.id)?.egress == .cloud)
        let sshSwitch = try #require(service.egressSwitch(ofTab: tab.id, url: internalDev))
        #expect(sshSwitch.leavesFromCloud == true)
        #expect(sshSwitch.machineIsCloud == false)
        #expect(sshSwitch.machineIcon == .machineRemote)
        let proxiedInternal = try #require(await service.configuration(for: tab, url: internalDev, base: BrowserTabConfiguration()))
        let proxyPort = try #require(proxiedInternal.machineStore?.proxyPort)
        #expect(proxiedInternal.navigationGuard == .none)
        #expect(service.proxy.route(forListenerPort: proxyPort)?.tunnelsEveryHost == true)
        #expect(service.proxy.route(forListenerPort: proxyPort)?.destination(host: "internal-dev.corp") == .machine)

        // Automatic: localhost from the SSH host's derived proxy store, every other site from this Mac. The choice
        // is kept though it is a Cloud machine's default.
        #expect(await service.setCloudBrowserEgress(.automatic, machine: ssh.machineID) == .recreate)
        #expect(service.cloudBrowser(ofTab: tab.id)?.egress == .automatic)
        #expect(service.egressSwitch(ofTab: tab.id, url: localhost)?.leavesFromCloud == true)
        #expect(service.egressSwitch(ofTab: tab.id, url: internalDev)?.leavesFromCloud == false)
        let autoLocal = try #require(await service.configuration(for: tab, url: localhost, base: BrowserTabConfiguration()))
        #expect(autoLocal.machineStore?.machineName == "devbox")
        #expect(autoLocal.navigationGuard == .loopbackOnly)
        #expect(RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults).cloudBrowserEgress(machine: ssh.machineID) == .automatic)

        // Back to every site from the host, then to this Mac.
        #expect(await service.setCloudBrowserEgress(.cloud, machine: ssh.machineID) == .recreate)
        let reproxied = try #require(await service.configuration(for: tab, url: internalDev, base: BrowserTabConfiguration()))
        let reproxiedPort = try #require(reproxied.machineStore?.proxyPort)

        // Switching to `.local` uses a separate store and closes the old listener.
        #expect(await service.setCloudBrowserEgress(.local, machine: ssh.machineID) == .recreate)
        #expect(service.proxy.route(forListenerPort: reproxiedPort) == nil)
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

    @Test func togglingCloudEgressPreservesOmnibarIconsAndURLAcrossReroute() async throws {
        _ = NSApplication.shared
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_icons"
        service.setProxyMachine(machine, name: "Cloud", port: 41_007, username: "v2-op", password: Self.secret, everyHost: true)

        let pageURL = try #require(URL(string: "http://localhost:3000/"))
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 101), kind: .browser))
        let key = tab.id
        Self.bind(service, tab: key, machine: machine)

        let cache = TabContentCache(
            daemon: DaemonService(),
            cef: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
            fileInput: NoFileInput(),
            localhost: service
        )
        defer { cache.release(key) }
        cache.findTab = { $0 == key ? tab : nil }
        cache.configureBrowser = { [weak service] model, url, base in await service?.configuration(for: model, url: url, base: base) }

        let paneChrome = BrowserPaneChrome()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            paneChrome.drop()
            window.close()
        }

        cache.onBrowserEntryCreated = { [weak service, weak cache] entry in
            entry.state.configureToolbar = { buttons in buttons.pins = { ["profile"] } }
            entry.state.onPageURLChange = { [weak entry] url in
                entry?.state.bookmarkStar = BookmarkService.canBookmark(url) ? .off : .hidden
            }
            entry.state.bookmarkStar = BookmarkService.canBookmark(entry.effectiveURL) ? .off : .hidden
            service?.attachEgressSwitch(
                to: entry.state,
                key: entry.key,
                browser: { cache?.existingBrowser($0) },
                recreate: { cache?.reroute($0, to: $1) }
            )
        }
        cache.onBrowserReady = { [weak cache, weak paneChrome] readyKey in
            guard readyKey == key, let entry = cache?.browsers[key], let paneChrome else { return }
            let chrome = paneChrome.bind(entry.tab, state: entry.state)
            if window.contentView !== chrome {
                chrome.frame = window.contentLayoutRect
                window.contentView = chrome
            }
            chrome.layoutSubtreeIfNeeded()
        }

        let engine = MockBrowserEngine(kind: .cef)
        let initialTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        let initialEntry = cache.install(initialTab, for: key)
        let chrome = paneChrome.bind(initialEntry.tab, state: initialEntry.state)
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        chrome.layoutSubtreeIfNeeded()

        var requestedURLs: [URL?] = []
        var pendingMakes: [CheckedContinuation<any BrowserTab, any Error>] = []
        defer {
            while !pendingMakes.isEmpty { pendingMakes.removeFirst().resume(throwing: CancellationError()) }
        }
        cache.makeCEFTab = { config in
            requestedURLs.append(config.initialURL)
            return try await withCheckedThrowingContinuation { pendingMakes.append($0) }
        }

        let bar = chrome.addressBar
        #expect(bar.displayedText == "http://localhost:3000")
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .cloud)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden && bar.bookmarkStarState == .off)
        #expect(chrome.toolbarButtons.button(.profile)?.isHidden == false)
        #expect(chrome.toolbarButtons.button(.overflow)?.isHidden == false)

        // Toggle automatic -> local (recreate store). While makeCEFTab is suspended, nothing may blank or drop.
        bar.egressButton.press()
        for _ in 0..<40 where pendingMakes.isEmpty { await Task.yield() }
        #expect(pendingMakes.count == 1)
        #expect(requestedURLs == [pageURL])
        #expect(cache.browsers[key]?.tab === initialTab)
        #expect(bar.displayedText == "http://localhost:3000")
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .machineLocal)
        #expect(!bar.annotateButton.isHidden, "Annotate Page must stay visible while store swap runs")
        #expect(!bar.starButton.isHidden && bar.bookmarkStarState == .off, "Bookmark star must stay visible while store swap runs")
        #expect(chrome.toolbarButtons.button(.profile)?.isHidden == false)
        #expect(chrome.toolbarButtons.button(.overflow)?.isHidden == false)

        // Finish makeCEFTab with a freshly created tab that starts blank (as a waking CEFTab does before commit).
        let replacement = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        pendingMakes.removeFirst().resume(returning: replacement)
        for _ in 0..<40 where cache.browsers[key]?.tab !== replacement { await Task.yield() }
        #expect(cache.browsers[key]?.tab === replacement)
        #expect(initialTab.isClosed)
        replacement.simulate(.urlChanged(try #require(URL(string: "about:blank"))))
        chrome.layoutSubtreeIfNeeded()
        #expect(bar.displayedText == "http://localhost:3000")
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .machineLocal)
        #expect(!bar.annotateButton.isHidden, "Annotate Page must stay visible after reroute binds the new tab")
        #expect(!bar.starButton.isHidden && bar.bookmarkStarState == .off, "Bookmark star must stay visible after reroute binds the new tab")
        #expect(chrome.toolbarButtons.button(.profile)?.isHidden == false)
        #expect(chrome.toolbarButtons.button(.overflow)?.isHidden == false)

        // Toggle again while replacement is still waking (`about:blank`): effectiveURL keeps `pageURL` instead of nil.
        bar.egressButton.press()
        for _ in 0..<40 where pendingMakes.isEmpty { await Task.yield() }
        #expect(requestedURLs == [pageURL, pageURL])
        let third = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        pendingMakes.removeFirst().resume(returning: third)
        for _ in 0..<40 where cache.browsers[key]?.tab !== third { await Task.yield() }
        #expect(cache.browsers[key]?.tab === third)
        #expect(bar.displayedText == "http://localhost:3000")
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .cloud)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden && bar.bookmarkStarState == .off)
    }

    @Test func rapidDoubleToggleQueuesSecondRerouteAndRebuildForAgentClosesImmediately() async throws {
        _ = NSApplication.shared
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_queue"
        service.setProxyMachine(machine, name: "Cloud", port: 41_008, username: "v2-qr", password: Self.secret, everyHost: true)

        let pageURL = try #require(URL(string: "http://localhost:3000/"))
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 102), kind: .browser))
        let key = tab.id
        Self.bind(service, tab: key, machine: machine)

        let cache = TabContentCache(
            daemon: DaemonService(),
            cef: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
            fileInput: NoFileInput(),
            localhost: service
        )
        defer { cache.release(key) }
        cache.findTab = { $0 == key ? tab : nil }
        cache.configureBrowser = { [weak service] model, url, base in await service?.configuration(for: model, url: url, base: base) }

        var pendingMakes: [CheckedContinuation<any BrowserTab, any Error>] = []
        defer {
            while !pendingMakes.isEmpty { pendingMakes.removeFirst().resume(throwing: CancellationError()) }
        }
        var storeKeys: [String?] = []
        cache.makeCEFTab = { config in
            storeKeys.append(config.machineStore?.machineKey)
            return try await withCheckedThrowingContinuation { pendingMakes.append($0) }
        }

        let engine = MockBrowserEngine(kind: .cef)
        let first = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        cache.install(first, for: key)

        // First reroute (.local store) suspends; a second reroute (.cloud store) queues behind it.
        await service.setCloudBrowserEgress(.local, machine: machine)
        cache.reroute(key, to: pageURL)
        for _ in 0..<40 where pendingMakes.isEmpty { await Task.yield() }
        #expect(pendingMakes.count == 1)

        await service.setCloudBrowserEgress(.cloud, machine: machine)
        cache.reroute(key, to: pageURL)

        let superseded = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        pendingMakes.removeFirst().resume(returning: superseded)
        for _ in 0..<40 where pendingMakes.isEmpty { await Task.yield() }
        #expect(superseded.isClosed, "superseded reroute page is closed without replacing the mounted entry")
        #expect(cache.browsers[key]?.tab === first)
        #expect(pendingMakes.count == 1)
        #expect(storeKeys == [nil, service.cloudStoreKey(machine: machine)])

        let finalPage = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        pendingMakes.removeFirst().resume(returning: finalPage)
        for _ in 0..<40 where cache.browsers[key]?.tab !== finalPage { await Task.yield() }
        #expect(cache.browsers[key]?.tab === finalPage)
        #expect(first.isClosed)

        // Agent rebuilds still drop and close the old page synchronously before makeCEFTab returns.
        cache.rebuildForAgent(key)
        #expect(cache.browsers[key] == nil)
        #expect(finalPage.isClosed)
        for _ in 0..<40 where pendingMakes.isEmpty { await Task.yield() }
        let agentPage = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        pendingMakes.removeFirst().resume(returning: agentPage)
        for _ in 0..<40 where cache.browsers[key]?.tab !== agentPage { await Task.yield() }
        #expect(cache.browsers[key]?.tab === agentPage)
    }

    @Test func automaticCrossStoreRerouteAndEgressToggleIsolateLocalProfileFromCloudStore() async throws {
        _ = NSApplication.shared
        let service = Self.service(ChatMachineSignInBindingTests.defaults())
        defer { service.proxy.stop() }
        let machine = RemoteLocalhostService.proxyMachinePrefix + "m_reroute"
        service.setProxyMachine(machine, name: "Cloud", port: 41_012, username: "v2-wx", password: Self.secret, everyHost: true)
        let cloudKey = service.cloudStoreKey(machine: machine)

        let localhost = try #require(URL(string: "http://localhost:3000/"))
        let github = try #require(URL(string: "https://github.com/manaflow-ai/cmux"))
        let callback = try #require(URL(string: "http://localhost:3000/callback?code=123"))
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 103), kind: .browser))
        let key = tab.id
        Self.bind(service, tab: key, machine: machine)

        let cache = TabContentCache(
            daemon: DaemonService(),
            cef: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
            fileInput: NoFileInput(),
            localhost: service
        )
        defer { cache.release(key) }
        cache.findTab = { $0 == key ? tab : nil }
        cache.configureBrowser = { [weak service] model, url, base in await service?.configuration(for: model, url: url, base: base) }

        var configs: [BrowserTabConfiguration] = []
        let engine = MockBrowserEngine(kind: .cef)
        cache.makeCEFTab = { config in
            configs.append(config)
            return engine.makeMockTab(config)
        }

        let initial = engine.makeMockTab(BrowserTabConfiguration(initialURL: localhost))
        cache.install(initial, for: key)

        // 1. Automatic: localhost -> github.com reroutes into user's local profile store (local cookies, .noLoopback).
        cache.reroute(key, to: github)
        for _ in 0..<40 where configs.count < 1 { await Task.yield() }
        #expect(configs.count == 1)
        #expect(configs[0].initialURL == github)
        #expect(configs[0].machineStore == nil)
        #expect(configs[0].navigationGuard == .noLoopback)

        // 2. Automatic: github.com -> localhost callback reroutes back into Cloud derived store (.loopbackOnly).
        cache.reroute(key, to: callback)
        for _ in 0..<40 where configs.count < 2 { await Task.yield() }
        #expect(configs.count == 2)
        #expect(configs[1].initialURL == callback)
        #expect(configs[1].machineStore?.machineKey == cloudKey)
        #expect(configs[1].navigationGuard == .loopbackOnly)

        // 3. Egress switch -> .cloud on github.com moves the page into the isolated Cloud derived store (.none).
        cache.reroute(key, to: github)
        for _ in 0..<40 where configs.count < 3 { await Task.yield() }
        await service.chooseEgress(.cloud, fromTab: key, browser: { cache.existingBrowser($0) }, recreate: { cache.reroute($0, to: $1) })?.value
        for _ in 0..<40 where configs.count < 4 { await Task.yield() }
        #expect(configs[3].initialURL == github)
        #expect(configs[3].machineStore?.machineKey == cloudKey)
        #expect(configs[3].navigationGuard == .none)

        // 4. Egress switch -> .local closes Cloud listener and moves back to user's local profile (.exceptCloudDesktop).
        await service.chooseEgress(.local, fromTab: key, browser: { cache.existingBrowser($0) }, recreate: { cache.reroute($0, to: $1) })?.value
        for _ in 0..<40 where configs.count < 5 { await Task.yield() }
        #expect(configs[4].initialURL == github)
        #expect(configs[4].machineStore == nil)
        #expect(configs[4].navigationGuard == .exceptCloudDesktop)
        #expect(service.proxy.machinePorts[cloudKey] == nil)
    }
}
