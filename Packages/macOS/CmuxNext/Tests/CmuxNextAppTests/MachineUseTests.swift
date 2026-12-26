import CmuxNextBrowserTabs
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import Foundation
import Testing

/// Another of the person's Macs, open here, has its own app, settings and history: what this app does over all its
/// machines leaves it out unless the place says why it does not (``MachineUse``).
@MainActor @Suite(.serialized)
struct MachineUseTests {
    private typealias Harness = ServerReachAdmissionTests.Harness

    private func open(_ h: Harness) throws -> ServerMachineSession {
        let studio = JoinedMachine(id: "m_studio", name: "Studio", state: .online, platform: "macos")
        let id = try #require(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user))
        return try #require(h.machines.server(id))
    }

    private func fill(_ daemon: DaemonService, _ keys: [String]) {
        daemon.store.apply(snapshot: DaemonTree(workspaces: keys.enumerated().map { index, key in
            let n = UInt64(index + 1)
            let pane = PaneSnapshot(id: PaneID(rawValue: n), tabs: [TabSnapshot(surface: SurfaceID(rawValue: n), title: "shell")])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: n), key: WorkspaceKey(rawValue: key), name: key,
                                     screens: [ScreenSnapshot(id: ScreenID(rawValue: n), layout: .leaf(PaneID(rawValue: n)), panes: [pane])])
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
        page.navigate(to: Page.b)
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

    /// Each place in the app that reaches another of the person's Macs, by file: how many loops name a use, and how many
    /// look for the machine that holds one thing. A new one fails here until it is written down with its reason to exist:
    /// `find` for one thing a person acts on, `show` for a row or a name, `connect` for the link.
    static let reaching: [String: String] = [
        "ActionRouting.swift": "find 1",
        "AgentPaneGitReads.swift": "find 1",
        "AgentTabs+Wiring.swift": "find 1",
        "AppActions+Workspaces.swift": "find 1",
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
        "Handlers/WorkspaceSelectionClose.swift": "find 1",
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
        let named = try Regex(#"\b(?:daemons|remoteDaemons|servers|allWorkspaces)\(\s*for: \.(\w+)\s*\)"#, as: (Substring, Substring).self)
        let first = try Regex(#"\.firstRemote\b"#)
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
