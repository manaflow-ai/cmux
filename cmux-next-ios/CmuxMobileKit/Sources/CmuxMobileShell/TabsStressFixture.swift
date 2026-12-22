// DEBUG and Demo builds only: the tab grid's stress bench (TabZoomStressUITests, scripts/tab-zoom-stress.sh).
#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// The busy part of the tab grid's stress fixture (fixture S of the Safari-layout transitions
/// bench), from the launch environment. The workspace itself is mock data (`CMUX_MOBILE_MOCK_STRIP=1`
/// with `CMUX_MOBILE_MOCK_STRIP_TABS=N` and `CMUX_MOBILE_MOCK_STRIP_MIX=1`: N terminals, chats and web
/// pages; `CMUX_MOBILE_MOCK_COLD=K`: K more workspaces never opened yet) and its shells print rows
/// (`CMUX_MOBILE_TABS_STRESS_STREAM=MS`, `MockTerminalSession`). This adds:
///
/// - `CMUX_MOBILE_TABS_STRESS_FLOOD=N`: a busy Mac through the real live path (`LiveFloodRig`, as
///   the Workspaces stress bench): N working agents, one workspace each, whose titles change 3 times
///   a second, an agent report every tick and a notification every half second, on a Mac of its
///   own beside the mock Macs (so the open workspace stays where it is).
/// - `CMUX_MOBILE_TABS_STRESS_CHATS=K`: the first K agent chats of `ws-strip` run turns back to back
///   (with `CMUX_MOBILE_LIST_STREAM=1` each turn streams a long answer), whether their page is open
///   or not, as a Mac's agents keep working.
@MainActor
enum TabsStressFixture {
    static let macID = "tabs-stress-mac"
    private static var flood: LiveFloodRig?
    private static var chats: [AgentChatStore] = []

    static func runIfConfigured(shell: ShellModel) async {
        let environment = ProcessInfo.processInfo.environment
        if let n = environment["CMUX_MOBILE_TABS_STRESS_CHATS"].flatMap(Int.init), n > 0 { startChats(n, store: shell.store) }
        if let n = environment["CMUX_MOBILE_TABS_STRESS_FLOOD"].flatMap(Int.init), n > 0 { await startFlood(n, store: shell.store) }
    }

    private static func startFlood(_ agents: Int, store: AppStore) async {
        guard flood == nil, let team = store.activeTeam else { return }
        if !team.macs.contains(where: { $0.id == macID }) {
            store.setMacs(team.macs + [MacDevice(id: macID, name: "Stress Mac", isOnline: true)], teamID: team.id)
        }
        store.macConnection[macID] = .connected
        store.handleMacData(.connecting, macID: macID)
        let load = LiveFloodRig.Load(workspaces: agents, rows: agents, titleHz: 3, addEvery: 0, notifyEvery: 0.5)
        let rig = LiveFloodRig(store: store, feedStore: FeedStore(items: []), macID: macID, load: load, list: "workspaces")
        rig.onList = { count in store.handleMacData(.received(count: count), macID: macID) }
        flood = rig
        await rig.start()
    }

    private static func startChats(_ count: Int, store: AppStore) {
        guard chats.isEmpty, let workspace = store.workspace(id: "ws-strip") else { return }
        let tabs = workspace.tabs.filter(\.isAgent).prefix(count)
        chats = tabs.map { AgentSessionDirectory.shared.store(workspace: workspace, tab: $0, macName: "Mac Studio") }
        for chat in chats { keepWorking(chat, turn: 0) }
    }

    /// Sends the next prompt as soon as the chat's turn ends.
    private static func keepWorking(_ chat: AgentChatStore, turn: Int) {
        if !chat.isRunning { _ = chat.send(prompt: "Keep going, step \(turn + 1)") }
        withObservationTracking {
            _ = chat.isRunning
        } onChange: {
            Task { @MainActor in keepWorking(chat, turn: turn + 1) }
        }
    }
}
#endif
