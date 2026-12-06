import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextWakeupsTestSupport
import Foundation
import Testing
@testable import CmuxNextApp

/// A Cloud chat started from this Mac's tab shows in that tab, in place (cmux#47677): its Cloud workspace is
/// held out of every window from before it is made, the Mac tab draws its page, and each side's close ends the pairing.
@MainActor
struct CloudFrontedChatsTests {
    private let mac = AgentTabKey(machine: "local", key: "mac-tab")
    private let front = CloudFrontedChats.Front(machine: "vm-1", key: "cloud-tab", workspace: "cloud-ws")

    @Test func aStartHoldsItsWorkspaceBeforeItListsAndTheMacTabShowsTheChat() {
        let fronts = CloudFrontedChats()
        #expect(fronts.isEmpty)
        fronts.hold("cloud-ws")
        #expect(fronts.workspaceIDs == ["cloud-ws"])
        #expect(fronts.front(of: mac) == nil)
        fronts.front(mac, with: front)
        #expect(fronts.front(of: mac) == front)
        #expect(fronts.workspaceIDs == ["cloud-ws"])
        #expect(fronts.mac(showing: front.tab) == mac)
        #expect(fronts.mac(showingWorkspace: "cloud-ws") == mac)
        #expect(fronts.front(of: AgentTabKey(machine: "vm-1", key: "mac-tab")) == nil)
    }

    /// cmux#73990: on a slow Mac daemon a new chat tab is still provisional (`pending_tab_…`) when its Send starts a
    /// Cloud chat, and the store answers its creation before the start fronts it. The front lands on the tab it
    /// became: kept under the provisional id, no Mac tab looked it up (a blank chat, session nil) and the Cloud
    /// chat's workspace, held out of every window, showed nowhere.
    @Test func aStartBegunOnAProvisionalTabFrontsTheTabItBecame() {
        let fronts = CloudFrontedChats()
        let provisional = AgentTabKey(machine: "local", key: "pending_tab_1"), real = AgentTabKey(machine: "local", key: "tab_1")
        fronts.hold("cloud-ws")
        fronts.rekey(provisional, to: real) // the creation answered while the machine came up
        fronts.front(provisional, with: front) // the start, which captured the provisional tab at its Send
        #expect(fronts.front(of: real) == front)
        #expect(fronts.front(of: provisional) == nil)
        #expect(fronts.mac(showingWorkspace: "cloud-ws") == real)
        #expect(fronts.current(provisional) == real)
        #expect(fronts.current(mac) == mac)
    }

    /// The creation answering after the start fronted the provisional tab moves the front with it, and the
    /// provisional tab going then ends nothing: the Cloud chat is the store tab's.
    @Test func aFrontOnAProvisionalTabMovesWhenItsCreationAnswers() {
        let fronts = CloudFrontedChats()
        var closed: [CloudFrontedChats.Front] = []
        fronts.closeCloud = { closed.append($0) }
        let provisional = AgentTabKey(machine: "local", key: "pending_tab_2"), real = AgentTabKey(machine: "local", key: "tab_2")
        fronts.front(provisional, with: front)
        fronts.rekey(provisional, to: real)
        #expect(fronts.front(of: real) == front)
        #expect(fronts.front(of: provisional) == nil)
        fronts.gone(provisional)
        #expect(closed.isEmpty)
        #expect(fronts.front(of: real) == front)
    }

    @Test func closingTheMacTabEndsTheCloudChat() {
        let fronts = CloudFrontedChats()
        var closed: [CloudFrontedChats.Front] = [], reshown: [AgentTabKey] = []
        fronts.closeCloud = { closed.append($0) }
        fronts.reshow = { mac, _ in reshown.append(mac) }
        fronts.front(mac, with: front)
        fronts.gone(mac)
        #expect(closed == [front])
        #expect(reshown.isEmpty)
        #expect(fronts.isEmpty)
        #expect(fronts.workspaceIDs.isEmpty)
    }

    @Test func theCloudTabGoingGivesTheMacTabItsOwnPageBack() {
        let fronts = CloudFrontedChats()
        var closed: [CloudFrontedChats.Front] = [], reshown: [AgentTabKey] = []
        fronts.closeCloud = { closed.append($0) }
        fronts.reshow = { mac, _ in reshown.append(mac) }
        fronts.front(mac, with: front)
        fronts.gone(AgentTabKey(machine: "vm-1", key: "other"))
        #expect(fronts.front(of: mac) == front)
        fronts.gone(front.tab)
        #expect(reshown == [mac])
        #expect(closed.isEmpty)
        #expect(fronts.front(of: mac) == nil)
    }

    /// cmux#55066: the Cloud tab going (its first turn failed on a used-up limit, its machine stopped) tells the app
    /// which Mac tab and which Cloud chat ended, so the Mac tab's page says so and gets the start's prompt back,
    /// never a blank chat.
    @Test func theCloudTabGoingSaysWhichChatEndedWhenTheMacTabDrawsAgain() {
        let fronts = CloudFrontedChats()
        var events: [String] = []
        fronts.reshow = { mac, cloud in events.append("reshow \(mac.key) after \(cloud.key)") }
        fronts.front(mac, with: front)
        fronts.gone(mac)
        #expect(events.isEmpty, "closing the Mac tab ends the chat on purpose: no notice")
        fronts.front(mac, with: front)
        fronts.gone(front.tab)
        #expect(events == ["reshow mac-tab after cloud-tab"])
    }

    @Test func frontsLastAcrossARelaunch() throws {
        let suite = "CloudFrontedChatsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fronts = CloudFrontedChats()
        fronts.defaults = { defaults }
        fronts.front(mac, with: front)
        let relaunched = CloudFrontedChats()
        relaunched.defaults = { defaults }
        relaunched.restore()
        #expect(relaunched.front(of: mac) == front)
        #expect(relaunched.workspaceIDs == ["cloud-ws"])
        relaunched.gone(mac)
        #expect(defaults.data(forKey: CloudFrontedChats.defaultsKey) == nil)
    }

    @Test func theMacTabReadsAsTheChatItShowsNeverNewTab() throws {
        let daemon = DaemonService()
        let ref = AgentSessionRef(host: "install:this-mac", session: nil, harness: "claude")
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: ref)
        var chat = TabSnapshot(surface: 2, kind: .conversation, title: "Fix the login flow", url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:vm-1", session: "s-1", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page, chat])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let macTab = try #require(daemon.store.tab(surface: 1)), cloudTab = try #require(daemon.store.tab(surface: 2))
        var titles = TabTitleResolver(newTabPages: [macTab.id])
        titles.chatTitle = { _ in "Fix the login flow" }
        #expect(titles.isNewTabPage(macTab), "fixture: before, the Mac tab is its New Tab page")
        titles.fronted = { $0.id == macTab.id ? cloudTab : nil }
        #expect(!titles.isNewTabPage(macTab))
        #expect(titles.title(macTab) == titles.title(cloudTab))
        #expect(titles.title(macTab) != Strings.untitledBrowser)
    }

    @Test func aDisconnectedFrontedTabReadsAsItsFallbackTitleNeverNewTab() throws {
        let daemon = DaemonService()
        let ref = AgentSessionRef(host: "install:this-mac", session: nil, harness: "claude")
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: ref)
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let macTab = try #require(daemon.store.tab(surface: 1))
        var titles = TabTitleResolver(newTabPages: [macTab.id])
        titles.fronted = { _ in nil }
        titles.frontedFallbackTitle = { $0.id == macTab.id ? "cloud-chats-7" : nil }
        #expect(!titles.isNewTabPage(macTab))
        #expect(titles.title(macTab) == "cloud-chats-7")
        #expect(titles.title(macTab) != Strings.untitledBrowser)
    }

    @Test func pruneMissingMacTabsRemovesStalePersistedFronts() throws {
        let suite = "CloudFrontedChatsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fronts = CloudFrontedChats()
        fronts.defaults = { defaults }
        let liveMac = AgentTabKey(machine: "local", key: "live-tab")
        let staleMac = AgentTabKey(machine: "local", key: "stale-tab")
        fronts.front(liveMac, with: front)
        fronts.front(staleMac, with: CloudFrontedChats.Front(machine: "vm-2", key: "cloud-2", workspace: "ws-2"))
        let pruned = fronts.pruneMissingMacTabs(machine: "local") { $0 == "live-tab" }
        #expect(pruned == 1)
        #expect(fronts.front(of: liveMac) == front)
        #expect(fronts.front(of: staleMac) == nil)
        let relaunched = CloudFrontedChats()
        relaunched.defaults = { defaults }
        relaunched.restore()
        #expect(relaunched.front(of: liveMac) == front)
        #expect(relaunched.front(of: staleMac) == nil)
    }

    @Test func machineGoneUnfrontsEveryTabOnThatMachineAndReshows() {
        let fronts = CloudFrontedChats()
        var reshown: [String] = []
        fronts.reshow = { mac, cloud in reshown.append("\(mac.key)->\(cloud.key)") }
        let mac1 = AgentTabKey(machine: "local", key: "mac-1")
        let mac2 = AgentTabKey(machine: "local", key: "mac-2")
        let macOther = AgentTabKey(machine: "local", key: "mac-other")
        fronts.front(mac1, with: CloudFrontedChats.Front(machine: "vm-1", key: "cloud-1", workspace: "ws-1"))
        fronts.front(mac2, with: CloudFrontedChats.Front(machine: "vm-1", key: "cloud-2", workspace: "ws-2"))
        fronts.front(macOther, with: CloudFrontedChats.Front(machine: "vm-2", key: "cloud-3", workspace: "ws-3"))
        fronts.machineGone("vm-1")
        #expect(reshown == ["mac-1->cloud-1", "mac-2->cloud-2"])
        #expect(fronts.front(of: mac1) == nil)
        #expect(fronts.front(of: mac2) == nil)
        #expect(fronts.front(of: macOther)?.machine == "vm-2")
    }

    /// Two Mac tabs fronting the same Cloud tab list its key once, so the machine snapshot's live-tab map never
    /// traps on a duplicate key (Nightly crash: "Duplicate values for key" in the fronted-machine observer).
    @Test func twoMacTabsFrontingOneCloudTabListItsKeyOnce() {
        let fronts = CloudFrontedChats()
        fronts.front(mac, with: front)
        fronts.front(AgentTabKey(machine: "local", key: "mac-tab-2"), with: front)
        fronts.front(AgentTabKey(machine: "local", key: "mac-tab-3"), with: .init(machine: "vm-2", key: "cloud-tab", workspace: "ws-2"))
        #expect(fronts.fronts(onMachine: "vm-1").count == 2)
        #expect(fronts.cloudTabKeys(onMachine: "vm-1") == ["cloud-tab"])
        #expect(fronts.cloudTabKeys(onMachine: "vm-2") == ["cloud-tab"])
        #expect(fronts.cloudTabKeys(onMachine: "vm-3").isEmpty)
    }

    @MainActor final class Counter { var count = 0 }

    /// Waits (up to 5 s on the wall clock) until `count` timers sleep on `clock`, so an advance reaches each of them.
    private static func sleepers(_ count: Int, on clock: ManualClock) async {
        let end = ContinuousClock.now + .seconds(5)
        while clock.sleeperCount < count, ContinuousClock.now < end { await Task.yield() }
        #expect(clock.sleeperCount >= count, "a reconnect timer never went to sleep on the manual clock")
    }

    /// Lets a timer's main-actor action run after the clock moved.
    private static func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    @Test func anEndedLinkReconnectsQuietlyUntilCleared() async throws {
        let clock = ManualClock(), connects = Counter()
        let fronts = CloudFrontedChats(clock: clock)
        #expect(fronts.reconnecting("vm-1") == nil)
        fronts.front(mac, with: front)
        fronts.reconnect(machine: "vm-1") { connects.count += 1 }
        let first = try #require(fronts.reconnecting("vm-1"))
        #expect(!first.showsNotice, "quiet until the shared bound")
        await Self.sleepers(2, on: clock) // the first attempt (1 s, jittered) and the quiet bound (10 s)
        clock.advance(by: .seconds(2))
        await Self.settle()
        #expect(connects.count == 0, "an attempt due with no notice in sight connects nothing and pauses")
        first.sight(true)
        #expect(connects.count == 1, "a notice coming into sight connects at once")
        await Self.sleepers(2, on: clock)
        clock.advance(by: .seconds(3))
        await Self.settle()
        #expect(connects.count == 2, "each attempt schedules the next while the link stays down")
        await Self.sleepers(2, on: clock)
        clock.advance(by: .seconds(6))
        await Self.settle()
        #expect(first.showsNotice, "the failures lasted the shared bound")
        fronts.reconnect(machine: "vm-1") { connects.count += 1 }
        #expect(fronts.reconnecting("vm-1") === first, "a redraw keeps its reconnect")
        fronts.clearAutoRetry(machine: "vm-1")
        #expect(fronts.reconnecting("vm-1") == nil)
        fronts.reconnect(machine: "vm-1") {}
        fronts.gone(mac)
        #expect(fronts.reconnecting("vm-1") == nil, "a machine no Mac tab fronts any more stops reconnecting")
    }

    @Test func unavailableStateCoversEveryMachineCondition() {
        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .paused, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .paused(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .paused, resuming: true,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .resuming(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: false, linkEnded: true, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .disconnected(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .connecting(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: true, linkEnded: false, liveTabMissing: true,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .chatEnded)

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: false
        ) == .machineDeleted)

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: false, listed: false
        ) == .connecting(machine: nil))

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: false, restoring: false, listLoaded: false, listed: false
        ) == .signedOut)
    }

    /// A Mac tab fronting a chat on a paused machine showed a blank New Tab composer (folder picker, This Mac, plain Mode)
    /// under the chat's title, made from the machine's last kept record, instead of the paused notice with Resume.
    @Test func aFrontedChatMakesItsPageOnlyOnceItsMachineListsIt() {
        #expect(!CloudFrontedChatAvailability.pageReady(connected: false, liveTabListLoaded: true, chatListed: true), "paused: the kept record has no session")
        #expect(!CloudFrontedChatAvailability.pageReady(connected: true, liveTabListLoaded: false, chatListed: false), "connected, tab list not loaded yet")
        #expect(!CloudFrontedChatAvailability.pageReady(connected: true, liveTabListLoaded: true, chatListed: false), "the chat ended: its notice says so")
        #expect(CloudFrontedChatAvailability.pageReady(connected: true, liveTabListLoaded: true, chatListed: true))
        let fronts = CloudFrontedChats()
        #expect(fronts.chatReady(front), "unwired (tests, previews): the page is made as before")
    }

    @Test func noticeViewShowsMessageAndTriggersAction() {
        var clicked = 0
        let notice = CloudFrontedChatNoticeView(message: "cloud-chats-7 is paused", actionTitle: "Resume") {
            clicked += 1
        }
        #expect(notice.message == "cloud-chats-7 is paused")
        #expect(notice.actionTitle == "Resume")
        #expect(notice.glyph != nil)
        notice.triggerAction()
        #expect(clicked == 1)

        let connecting = CloudFrontedChatNoticeView(message: "Connecting to cloud-chats-7…")
        #expect(connecting.message == "Connecting to cloud-chats-7…")
        #expect(connecting.actionTitle == nil)

        let ended = CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: false, linkEnded: true, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        )
        let reconnecting = CloudFrontedChatAvailability.notice(for: ended, sight: { _ in }, onResume: {}, onReconnect: {}, onNewTab: {})
        #expect(reconnecting.actionTitle == nil, "an ended link connects again on its own: no Reconnect")
        let notLive = CloudFrontedChatAvailability.notice(for: ended, onResume: {}, onReconnect: {}, onNewTab: {})
        #expect(notLive.actionTitle == nil, "a machine that is not live has nothing to reconnect")
        let refused = CloudFrontedChatAvailability.notice(
            for: ended, refused: true, onResume: {}, onReconnect: { clicked += 1 }, onNewTab: {})
        #expect(refused.actionTitle == "Reconnect", "only a link refused for good offers Reconnect")
        refused.triggerAction()
        #expect(clicked == 2)
    }
}
