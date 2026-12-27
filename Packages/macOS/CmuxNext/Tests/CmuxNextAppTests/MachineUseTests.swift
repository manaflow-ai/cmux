import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowserTabs
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextHibernation
@testable import CmuxNextLayout
import CmuxNextRemote
import CmuxNextServer
import CmuxNextTestSupport
import Foundation
import Testing

/// Another of the person's Macs, open here, has its own app, settings and history: what this app does over all its
/// machines leaves it out unless the place says why it does not (``MachineUse``).
@MainActor @Suite(.serialized)
struct MachineUseTests {
    private typealias Harness = ServerReachAdmissionTests.Harness
    private static let joinedID: String = {
        let reach = try? ServerReach.signedInMachine(.init(peer: "peer-studio", machine: "m_studio", account: ServerReach.accountDigest("u")), name: "Studio")
        return reach?.machineID ?? ""
    }()

    private func open(_ h: Harness) throws -> ServerMachineSession {
        let studio = JoinedMachine(id: "m_studio", name: "Studio", state: .online, platform: "macos")
        let id = try #require(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user))
        return try #require(h.machines.server(id))
    }

    private func fill(_ daemon: DaemonService, _ keys: [String]) {
        daemon.store.apply(snapshot: DaemonTree(workspaces: keys.enumerated().map { index, key in
            let n = UInt64(index + 1)
            let pane = PaneSnapshot(id: .init(rawValue: n), tabs: [TabSnapshot(surface: .init(rawValue: n), title: "shell")])
            return WorkspaceSnapshot(id: .init(rawValue: n), key: WorkspaceKey(rawValue: key), name: key,
                                     screens: [ScreenSnapshot(id: .init(rawValue: n), layout: .leaf(.init(rawValue: n)), panes: [pane])])
        }))
    }

    @Test func onlyANamedUseReachesAnotherMac() {
        for use in MachineUse.allCases {
            #expect(use.reachesJoinedMac == (use != .act), "\(use)")
            for other in [MachineRegistry.localID, "ssh-1", "vm-1"] { #expect(use.reaches(machineID: other), "\(use) \(other)") }
        }
    }

    @Test func aListThatNamesNoUseLeavesTheOtherMacOut() throws {
        let h = Harness(); defer { h.stop() }
        let paired = try h.restore()
        let mac = try open(h)
        fill(h.home, ["here"])
        fill(mac.daemon, ["there", "private-there"])
        mac.daemon.store.workspaces[1].applyState(ephemeral: true, status: nil, screenGroups: nil)

        #expect(h.machines.daemons.map(\.machineID) == [MachineRegistry.localID, paired.machineID])
        #expect(h.machines.remoteDaemons.map(\.machineID) == [paired.machineID])
        #expect(h.machines.servers.map(\.machineID) == [paired.machineID])
        #expect(h.machines.allWorkspaces.map(\.0.name) == ["here"])
        for use in MachineUse.allCases where use != .act {
            #expect(h.machines.daemons(for: use).map(\.machineID) == [MachineRegistry.localID, paired.machineID, mac.machineID], "\(use)")
            #expect(h.machines.allWorkspaces(for: use).map(\.0.name) == ["here", "there"], "\(use) lists a private workspace of the other Mac")
        }
        #expect(h.machines.daemon(machine: mac.machineID) === mac.daemon)
    }

    @Test func reopenTakesAnotherMacsItemsOnlyWhileItsWorkspaceIsShown() throws {
        let h = Harness(); defer { h.stop() }
        let mac = try open(h)
        fill(h.home, ["here"])
        fill(mac.daemon, ["there"])
        let here = try #require(h.home.store.workspaces.first?.id), there = try #require(mac.daemon.store.workspaces.first?.id)
        func picks(_ shown: String?) -> [String] { DaemonClosedHistory.reopenMachines(h.machines, shown: shown).map(\.machineID) }
        #expect(picks(nil) == [MachineRegistry.localID])
        #expect(picks(here) == [MachineRegistry.localID])
        #expect(picks(there) == [MachineRegistry.localID, mac.machineID])
    }

    @Test func aPageOfAnotherMacWaitsForAClickAndWritesNothingBack() async throws {
        let h = Harness(); defer { h.stop() }
        let mac = try open(h)
        typealias Page = BrowserRecordCausalFollowTests
        let daemon = Page.Daemon()
        let (service, page, tab) = Page.tracked(daemon, on: mac.daemon)
        #expect(service.waitingURL(tab) == Page.a)
        page.simulate(.urlChanged(Page.b))
        service.writeRecordURL(Page.c, for: tab)
        await service.flushRecords()
        try await Task.sleep(for: .milliseconds(50))
        #expect(daemon.writes.isEmpty, "the other Mac's tab took \(daemon.writes) from here")
        service.askedFor(tab)
        #expect(service.waitingURL(tab) == nil)

        let own = Page.Daemon()
        let (ownService, _, ownTab) = Page.tracked(own)
        #expect(ownService.waitingURL(ownTab) == nil, "this Mac's own page waits")
        ownService.writeRecordURL(Page.c, for: ownTab)
        await ownService.flushRecords()
        #expect(own.writes == [Page.c.absoluteString], "this Mac's own page is not recorded")
    }

    /// Three panes side by side; the last one's shell ends on the machine that runs it.
    static func columns(_ count: UInt64) -> DaemonTree {
        let panes = (1...count).map { PaneSnapshot(id: .init(rawValue: $0), tabs: [TabSnapshot(surface: .init(rawValue: $0), title: "shell")]) }
        let last: LayoutNode = count == 2 ? .leaf(2) : .split(id: 2, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(2), b: .leaf(3))
        let layout: LayoutNode = .split(id: 1, resourceID: nil, direction: .right, ratio: 0.3, a: .leaf(1), b: last)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w1"), name: "w1", screens: [ScreenSnapshot(id: 1, layout: layout, panes: panes)])])
    }

    /// The automatic size intents a pane's end makes here, and how many of them went to `daemon`.
    static func sizesAfterAPaneEnds(on daemon: DaemonService, in services: AppServices) async throws -> (made: Int, sent: Int) {
        daemon.store.apply(snapshot: Self.columns(3))
        let workspace = try #require(daemon.store.workspaces.first)
        let state = WindowState(record: try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8)))
        let content = WorkspaceContentController(workspace: workspace, daemon: daemon, services: services, state: state)
        defer { content.teardown() }
        content.contentView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        content.applyCurrent()
        let model = content.layoutModel, coordinator = services.machines.reopenCoordinator
        model.atomicCloseSizing = false
        model.splitSizingOverride = .even
        var made = 0, sent = 0
        let handle = try #require(model.intentHandler)
        model.intentHandler = { intent in
            let automatic = LayoutSizingBatch.isEmitting(in: model), before = coordinator.activeCloseSizing[daemon.machineID, default: 0]
            handle(intent)
            guard automatic else { return }
            made += 1
            sent += coordinator.activeCloseSizing[daemon.machineID, default: 0] - before
        }
        daemon.store.apply(snapshot: Self.columns(2))
        content.applyCurrent()
        for _ in 0..<50 where model.screens.first?.panes.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.screens.first?.panes.count == 2, "the ended pane still shows")
        return (made, sent)
    }

    @Test func aPaneThatEndsOnAnotherMacSendsItNoSizes() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let mac = DaemonService(machineID: Self.joinedID), box = DaemonService(machineID: "ssh-1")
        let there = try await Self.sizesAfterAPaneEnds(on: mac, in: services)
        #expect(there.made > 0 && there.sent == 0, "made \(there.made), sent \(there.sent) to the other Mac")
        let other = try await Self.sizesAfterAPaneEnds(on: box, in: services)
        #expect(other.made > 0 && other.sent == other.made, "an SSH machine's panes are still sized from here")
    }

    /// The app's own host and timer: a pass sends Keep Awake again for a daemon that missed it, and on the other Mac the
    /// person may have turned it off. No daemon here answers, so each pass finds the flag still off.
    @Test func aPassSendsNoKeepAwakeToAnotherMacAndThePersonsSwitchSendsOne() throws {
        _ = NSApplication.shared
        let h = Harness(); defer { h.stop() }
        let mac = try open(h), app = try SSHAppMachineTests.machine("cmux-app"), own = try SSHAppMachineTests.machine("main")
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.machines.add(mac)
        services.machines.add(app)
        services.machines.add(own)
        defer {
            for ssh in [app, own] { _ = services.machines.removeSSH(ssh.machineID); ssh.close() }
            _ = services.machines.removeServer(mac.machineID)
        }
        let defaults = try #require(UserDefaults(testSuiteName: "MachineUseTests.\(UUID().uuidString)"))
        let hibernation = WorkspaceHibernation(host: services, keepAwake: WorkspaceKeepAwakeStore(defaults: defaults), deadline: WorkspaceHibernationTests.Deadline())
        for (daemon, another) in [(mac.daemon, true), (app.daemon, true), (own.daemon, false)] {
            daemon.store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.workspaceKeepAwake.rawValue], generation: "g"))
            fill(daemon, ["w-\(daemon.machineID)"])
            let id = try #require(daemon.store.workspaces.first?.id)
            var writes = 0
            daemon.workTracker = { _ in writes += 1 }
            hibernation.toggleKeepAwake(id)
            #expect(writes == 1, "the person's switch reaches \(daemon.machineID) once")
            hibernation.pass()
            hibernation.pass()
            #expect(writes == (another ? 1 : 3), "two passes sent \(writes - 1) to \(daemon.machineID)")
        }
    }

    /// A look reads nothing there and starts nothing there; a click is the person's.
    @Test func onlyAClickReadsANotificationOnAnotherMac() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let mac = DaemonService(machineID: Self.joinedID)
        let marker = TabNotification(notification: NotificationID(rawValue: 7), unread: true, level: .info, source: "terminal")
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, tabResourceID: "tab_there", title: "~", notification: marker)])
        mac.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w",
                                                                            screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        mac.store.noteHandshake(try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s","generation":"g1","capabilities":["state-resources-v1","notification-ack-v1"]}"#.utf8)))
        let tab = try #require(mac.store.workspaces.first?.screens.first?.panes.first?.tabs.first)
        services.notifications.interacted(.focus, tab: tab, owner: mac)
        #expect(tab.hasUnread, "a look here read the other Mac's notification")
        services.notifications.interacted(.click, tab: tab, owner: mac)
        #expect(!tab.hasUnread)
        #expect(!mac.takesAutomaticChanges && services.daemon.takesAutomaticChanges)
    }

    /// Each place in the app that reaches another of the person's Macs, by file: how many loops name a use, and how many
    /// look for the machine that holds one thing. A new one fails here until it is written down with its reason to exist:
    /// `find` for one thing a person acts on, `show` for a row or a name, `connect` for the link.
    static let reaching: [String: String] = [
        "ActionRouting.swift": "find 1",
        "AgentPaneGitReads.swift": "find 1",
        "AgentTabs+Wiring.swift": "find 1",
        "AppServices+BrowserTabMachines.swift": "find 1",
        "AppServices+Incognito.swift": "find 2",
        "AppServices+NotificationSoundHost.swift": "find 1",
        "AppServices.swift": "find 4, show 1",
        "Cloud/MachineRegistry+Peers.swift": "find 1",
        "DeepLinks/DeepLinkNavigator.swift": "find 2",
        "DeepLinks/DurableTabLink.swift": "find 1",
        "Drag/TabDragSession+Commit.swift": "find 1",
        "Groups/GroupOwnership.swift": "find 4",
        "Handlers/AppActionContext+PersonalGroups.swift": "find 1",
        "Handlers/DestructiveConfirmation.swift": "find 1",
        "Handlers/IconHistory+Kinds.swift": "find 1",
        "Handlers/IconMenuVisibility.swift": "find 1",
        "Handlers/NotificationSettingsHandlers.swift": "find 1",
        "Handlers/PaneHandlers+Verbs.swift": "find 1",
        "Handlers/TabHandlers.swift": "find 2",
        "Handlers/WorkspaceStructureHandlers.swift": "find 1",
        "Home/HomeLinkPreviewProvider.swift": "find 3",
        "MacScreen/MacScreenPageService.swift": "find 1",
        "Notifications/NotificationCenterService+Lookup.swift": "find 2",
        "PaletteNavigation/AppPaletteNavigationSource.swift": "show 2",
        "PaletteSourcesBridge.swift": "show 3",
        "Pins/SidebarTopProjection.swift": "show 1",
        "Remote/AddDeviceServices+App.swift": "show 1",
        "Remote/MachineRowActions.swift": "find 1",
        "Remote/RemoteTerminalService.swift": "connect 1",
        "RightSidebar/MachineSectionRow+App.swift": "show 2",
        "Screens/ScreenTargetSource.swift": "show 1",
        "Screens/ScreenTargets.swift": "find 1",
        "Server/ServerReachService.swift": "connect 6",
        "SidebarBridge+Intents.swift": "show 1",
        "SidebarBridge+PinnedItems.swift": "find 1",
        "SidebarBridge.swift": "find 1, show 3",
        "SidebarSections/SidebarDocWiring.swift": "show 2",
        "SidebarSections/SidebarSectionHandlers.swift": "find 1",
        "TabAndGroupTargetSource.swift": "show 2",
        "TabSearch/AppServices+RevealTab.swift": "find 3",
        "TabSearch/TabSearchFactsBuilder.swift": "firstRemote 1, show 1",
        "Usage/ResourceControl.swift": "find 2",
        "Windows/SessionRegistrar.swift": "connect 3",
        "Windows/WindowController+Parking.swift": "firstRemote 1",
        "Windows/WindowController.swift": "show 1",
        "Windows/WindowManager+Membership.swift": "show 4",
        "Windows/WindowManager+Profiles.swift": "show 1",
        "Windows/WindowProfiles.swift": "show 1",
        "Windows/WindowRecordSaver.swift": "show 2",
        "Windows/WindowTargetSource.swift": "show 2",
        "WorkspaceCoreCompatibility.swift": "find 2",
    ]

    @Test func everyPlaceThatReachesAnotherMacIsWrittenDown() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxNextApp", isDirectory: true)
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        // Simple boundaries: by the default Unicode rule a dot between two letters ends no word, so `machines.daemons` has none.
        let named = try Regex(#"\b(?:daemons|remoteDaemons|servers|allWorkspaces)\(\s*for: \.(\w+)\s*\)"#, as: (Substring, Substring).self)
            .wordBoundaryKind(.simple)
        let first = try Regex(#"\.firstRemote\b"#).wordBoundaryKind(.simple)
        var found: [String: String] = [:]
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            var counts: [String: Int] = [:]
            for match in text.matches(of: named) where match.output.1 != "act" { counts[String(match.output.1), default: 0] += 1 }
            if file.lastPathComponent != "MachineRegistry.swift" {
                let lookups = text.matches(of: first).count
                if lookups > 0 { counts["firstRemote"] = lookups }
            }
            guard !counts.isEmpty else { continue }
            let path = file.standardizedFileURL.path.replacingOccurrences(of: sources.standardizedFileURL.path + "/", with: "")
            found[path] = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        }
        try #require(!found.isEmpty, "read no sources")
        for path in Set(found.keys).union(Self.reaching.keys).sorted() {
            #expect(found[path] == Self.reaching[path], "\(path) reaches another Mac: \(found[path] ?? "nowhere"), written down: \(Self.reaching[path] ?? "nothing")")
        }
    }

    /// A use held in a variable would pass the count above unseen.
    @Test func aUseIsNamedWhereItIsUsed() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxNextApp", isDirectory: true)
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let unnamed = try Regex(#"\.(?:daemons|remoteDaemons|servers|allWorkspaces)\(\s*for: [^.]"#)
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "MachineRegistry.swift" {
            #expect(try String(contentsOf: file, encoding: .utf8).matches(of: unnamed).isEmpty, "\(file.lastPathComponent) hides its use")
        }
    }
}
