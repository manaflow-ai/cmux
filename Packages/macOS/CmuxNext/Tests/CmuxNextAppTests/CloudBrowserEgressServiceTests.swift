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
        #expect(storeKeys == [service.cloudStoreKey(machine: machine, egress: .local), service.cloudStoreKey(machine: machine, egress: .cloud)])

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
}
