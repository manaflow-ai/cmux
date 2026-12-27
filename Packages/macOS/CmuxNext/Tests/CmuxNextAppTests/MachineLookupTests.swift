import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextServer
import CmuxNextWakeups
import Foundation
import Testing

/// A lookup by id finds a thing on another of the person's Macs too, and names no ``MachineUse``: ``MachineUseTests``
/// counts the loops, these tests the lookups.
@MainActor @Suite(.serialized)
struct MachineLookupTests {
    /// Protected media that Chromium cannot play moves a tab to WebKit by itself: a new tab, and the old one closes.
    @Test func aPageThatCannotPlayClosesNoTabOnAnotherMac() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let reach = try ServerReach.signedInMachine(.init(peer: "peer-studio", machine: "m_studio", account: ServerReach.accountDigest("u")), name: "Studio")
        let mac = ServerMachineSession(reach: reach, binary: nil, paths: .init(root: URL(fileURLWithPath: "/private/tmp/cn-machine-lookup-unused")),
                                       environment: { [:] }, localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        services.machines.add(mac)
        for (daemon, id) in [(services.daemon, "tab_here"), (mac.daemon, "tab_there")] {
            let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, tabResourceID: .init(rawValue: id), title: "page")])
            daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: id), name: id,
                                                                                  screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        }
        let here = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)
        let there = try #require(mac.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)
        try #require(services.cache.tabModel(there.id) === there)
        #expect(!services.drmMoved(here.id), "this Mac's own tab does not move")
        #expect(services.drmMoved(there.id), "the other Mac's tab would close")
    }

    /// Files of the app that look a machine, a tab or a workspace up by id and also run without the person: how many
    /// lookups. A new one fails here until its effect on another Mac is checked (``DaemonService/takesAutomaticChanges``).
    static let automatic: [String: Int] = [
        "AppServices+BrowserDRMFallbackHost": 3,
        "AppServices+Hibernation": 1,
        "AppServices+WorkspaceHibernationHost": 1,
        "BrowserHistoryStarts+Page": 2,
        "BrowserProfiles/BrowserProfileService+Tabs": 2,
        "Hibernation/AgentPageHibernation": 2,
        "Hibernation/BrowserHibernation+Restore": 1,
        "NewTab/NewTabSparePool": 1,
        "Notifications/NotificationCenterService": 1,
        "Remote/SSHService": 6,
        "RemoteView/MachineBrowserHosts": 1,
        "RemoteView/MachineBrowserPages": 7,
        "Server/ServerReachService": 5,
        "SidebarBridge": 2,
        "TabContentCache": 6,
        "Windows/EphemeralWorkspaces": 2,
        "Windows/WindowController": 7,
        "Windows/WindowController+Parking": 2,
        "Windows/WindowManager": 4,
        "Windows/WindowManager+Incognito": 2,
        "Windows/WindowManager+Membership": 9,
        "Windows/WindowManager+Placement": 5,
        "WorkspaceAutoNameWiring": 3,
        "WorkspaceContentController": 1,
    ]

    /// Files whose lookups only read, or serve what a person or a command asked for. A new file fails here until it is
    /// put in one of the two lists. Another lookup in a file of this list passes unseen. "/" starts another module.
    static let asked = """
        ActionRouting ActionScope AgentActivity/AgentActivityPageService AgentCursor/AgentCursorSnapshotBuilder
        AgentHarnesses/AgentCLIUpdateActions+App AgentPeerUploads AgentProcessTerminal AgentTabContent AgentTabImport AgentTabs+ChiefHost
        AgentTabs+Header AgentTabs+OptimisticWorkspace AgentTabs+Wiring AgentTabs AppActions+Workspaces AppServices+AgentShareHost
        AppServices+BrowserTabMachines AppServices+ChatMoveHost AppServices+Incognito AppServices+PaletteVerbHost AppServices+ShownWorkspaceName
        AppServices+WindowHomeHost AppServices+WorkContext AppServices+WorkspaceActivityNameHost AppServices Billing/BrowserProfileLinkSession
        BrowserPageRequests BrowserProfiles/BrowserProfileService+Defaults ChatQuotes/ChatQuoteDelivery Checklist/WorkspaceTodoPageService
        ChromiumNewTabNow Cloud/AppServices+Cloud Cloud/CloudChatFocus+App Cloud/MachineRegistry+Icons Cloud/MachineRegistry+MachineCatalog
        Cloud/MachineRegistry+Peers Control/ControlSessions Control/ControlSnapshotPublisher Control/DebugShowcase Control/SurfaceHostReport
        DeepLinks/DeepLinkNavigator DesignMode/BrowserDesignModeController+Send DesignMode/BrowserDesignModeController
        FileExplorer/FileExplorerService Focus/CreationInputCoordinator History/HistoryPageService History/HistoryRestorer
        History/LocationTrailService+Location Home/HomeLinkPreviewProvider Home/HomeRules Home/HomeService+ChiefRoster
        InputVerification/DebugMouse+Rows InternalPages/AppServices+LocalTabs LayoutTemplates/LayoutTemplateHandlers
        MacScreen/MacScreenPageService NewTab/NewTabPageMachine NewTab/NewTabPlacesFeed NewTabPage NewTabSlot NewTabSuccession
        Notifications/NotificationCenterService+Lookup Notifications/NotificationCenterService+Reply Notifications/TabUnreadMark
        Notifications/WorkspaceUnreadMark Onboarding/AppOnboardingServices+ClassicMigration Onboarding/AppOnboardingServices
        Onboarding/ExternalOpenController Onboarding/OnboardingService Pages/Diff/DiffPageService Pages/Files/FilePageService
        Pages/PageFactory+Settings PaletteSourcesBridge PaneBrowserTabOpener PaneContentView PaneController Pins/PinCommands+Workspaces
        Pins/PinCommands Pins/PinnedPage Remote/MachineRowActions Remote/RemoteTerminalService+Moves Remote/RemoteTerminalService+NewTerminal
        Remote/RemoteTerminalService Remote/SidebarBridge+SSH RemoteLocalhost/ChatMachineSignInTab RightSidebar/MachineSectionRow+App
        Screens/ScreenDragSession Server/ServerReachControl Settings/SettingsWindowService SidebarBridge+Intents SidebarBridge+Personal
        SidebarBridge+PinnedItems SidebarContextMenus SidebarDaemonReorder SidebarSections/SidebarDocWiring SidebarSections/SidebarPriorityFeed
        SidebarWorkspacePins Stash/StashAppHost Stash/StashHandlers TabSearch/AppServices+RevealTab TerminalHooks TerminalHostDelegate
        TopPages/TopPages Usage/AppResourceSource Usage/ResourceControl Viewers/ViewerService Windows/FirstTabHold Windows/FirstWorkspace
        Windows/IncognitoChats Windows/IncognitoCloseConfirmation Windows/NewWorkspacePlacements Windows/PendingWorkspaceRows
        Windows/SessionRegistrar Windows/SidebarBridge+Windows Windows/WindowController+MultiView Windows/WindowController+TopPage
        Windows/WindowManager+Creation Windows/WindowManager+Profiles Windows/WindowManager+SharedSpaces Windows/WindowMembershipHandlers
        Windows/WindowProfiles Windows/WindowRecordSaver Windows/WindowTargetSource WorkspaceCoreCompatibility WorkspaceGroupConfigLook
        WorkspaceSpawn /CmuxNextAppCore/WorkspaceLayoutRefs /CmuxNextRemoteLocalhostService/RemoteLocalhostService+CloudBinding
        /CmuxNextRemoteLocalhostService/RemoteLocalhostService+CloudEgress /CmuxNextRemoteLocalhostService/RemoteLocalhostService
        """

    /// Whole folders of handlers: each runs an action that a person or a command asked for.
    static let askedFolders = ["Handlers/", "Drag/"]

    @Test func everyFileThatLooksUpAMachineIsWrittenDown() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true).standardizedFileURL
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [String: Int] = [:]
        for case let file as URL in files where file.pathExtension == "swift" {
            let path = String(file.standardizedFileURL.path.dropFirst(sources.path.count + 1).dropLast(".swift".count)), app = "CmuxNextApp/"
            let count = try Self.lookups(in: String(contentsOf: file, encoding: .utf8), app: path.hasPrefix(app))
            if count > 0 { found[path.hasPrefix(app) ? String(path.dropFirst(app.count)) : "/" + path] = count }
        }
        found["Cloud/MachineRegistry"] = nil // defines them
        let asked = Set(Self.asked.split(whereSeparator: \.isWhitespace).map(String.init))
        #expect(asked.isDisjoint(with: Self.automatic.keys))
        for (path, count) in found.sorted(by: { $0.key < $1.key }) where !asked.contains(path) && !Self.askedFolders.contains(where: path.hasPrefix) {
            #expect(Self.automatic[path] == count, "\(path) has \(count) lookups by id, written down: \(Self.automatic[path] ?? 0)")
        }
        for path in asked.union(Self.automatic.keys).sorted() where found[path] == nil { Issue.record("\(path) looks nothing up now") }
    }

    @Test(arguments: [
        ("let d = machines.daemon(forTab: tab)", 1, 1), ("machines?.server(id)", 1, 1), ("owner: machines.workspace(id:)", 1, 1),
        ("owner: machines.workspaceOwner(byPerson: true)", 1, 1),
        ("(a ?? b).anyDaemon(machine: id)", 1, 0), ("daemon(for: pane).store.workspace(id: id)", 1, 0),
        ("func daemon(machine id: String)", 0, 0), ("case .server(let name): .workspace(id: name)", 0, 0),
        ("run() // machines.daemon(machine: id)", 0, 0), ("/// machines.server(id)", 0, 0),
    ]) func aLookupIsSeen(_ line: String, app: Int, other: Int) throws {
        #expect(try Self.lookups(in: line, app: true) == app)
        #expect(try Self.lookups(in: line, app: false) == other)
    }

    /// The lookups in `text`; outside the app only those on a seam that the app fills (`machines`, `services`, `routing`).
    private static func lookups(in text: String, app: Bool) throws -> Int {
        let names = try NSRegularExpression(pattern: #"\b(?:(?:anyDaemon|peerDaemon|agentDaemon|remoteDaemon|emptyWorkspaceRepair|sshSession|server|workspaceOwner)\("#
            + #"|daemon\((?:machine|session|forWorkspace|holding|forPane|forTab|machineID|workspaceID|for):|workspace\((?:id|observingID):)"#)
        let source = text as NSString
        return names.matches(in: text, range: NSRange(location: 0, length: source.length)).count { match in
            let start = source.lineRange(for: match.range).location
            var before = source.substring(with: NSRange(location: start, length: match.range.location - start))[...]
            if before.contains(" //") || before.drop(while: \.isWhitespace).hasPrefix("//") || before.hasSuffix("func ") { return false }
            var receiver = ""
            if before.last == "." {
                before.removeLast()
                while let last = before.last, "?!".contains(last) { before.removeLast() }
                receiver = String(before.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }.reversed()).lowercased()
                if receiver.isEmpty, before.last != ")", before.last != "]" { return false } // an enum case
            }
            if ["store", "topology", "labeler"].contains(where: receiver.hasSuffix) { return false } // one machine's own
            return app || ["machines", "services", "routing"].contains(where: receiver.hasSuffix)
        }
    }
}
