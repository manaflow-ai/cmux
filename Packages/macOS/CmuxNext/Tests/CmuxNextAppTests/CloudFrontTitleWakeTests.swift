import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextTabs
import Observation
import os
import Testing

/// A TAB'S TITLE READS ITS OWN TAB'S CLOUD FRONT. NIGHTLY f41fd1174ed, 2026-12-06, a session of about 940 workspaces:
/// the main thread was 94% busy, 60% of it in the Observation runtime, and the hang journal's longest stall (2.66 s,
/// owner `daemon.store.drain`) stood in `AgentTabStore.rekey` > `CloudFrontedChats.rekey` > `ObservationRegistrar`.
///
/// Every tab's title asked the Cloud fronts as a whole (`isEmpty`, then `front(of:)`), and `rekey` took the provisional
/// id out of that dictionary whether or not it held one: `removeValue(forKey:)` of an absent key is still a write of an
/// observed property. So the store's answer to each new tab ended the title tracking of every tab of the session, and
/// each sidebar row, each workspace's link places and the control snapshot's titles were made again.
///
/// The title here is the app's own rule (`TabTitleResolver(services:)`), read under observation tracking as a sidebar
/// row reads it. A tab that fronts nothing writes nothing when it is renamed or goes; a front wakes the title of its
/// own tab alone; and that tab's title still wakes when its front comes, moves with a renamed tab, or goes.
@MainActor @Suite(.serialized, .closesItsWindows)
struct CloudFrontTitleWakeTests {
    private static let front = CloudFrontedChats.Front(machine: "vm-title-wake", key: "cloud-tab", workspace: "cloud-ws")

    /// The app's services over one pane of two agent chats (`chat`, `other`) and a terminal, with the fronts kept in
    /// memory and their closes and redraws stubbed. `machine` is the machine that lists the tabs.
    @MainActor private struct Session {
        let services: AppServices
        let fronts: CloudFrontedChats
        let chat: TabModel, other: TabModel, terminal: TabModel
        let machine: String

        var tabs: [TabModel] { [chat, other, terminal] }

        func key(_ tab: TabModel) -> AgentTabKey { AgentTabKey(machine: machine, key: tab.id) }
        func key(_ id: String) -> AgentTabKey { AgentTabKey(machine: machine, key: id) }
    }

    private static func agentChat(_ surface: SurfaceID, session: String) -> TabSnapshot {
        var chat = TabSnapshot(surface: surface, kind: .conversation, title: "about:blank", url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "local", session: session, harness: "claude"))
        return chat
    }

    private static func session() throws -> Session {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let tabs = [agentChat(1, session: "s-title-wake-1"), agentChat(2, session: "s-title-wake-2"), TabSnapshot(surface: 3, kind: .pty, title: "zsh", url: "")]
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: tabs)])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "titles", screens: [screen])]))
        let chat = try #require(store.tab(surface: 1)), other = try #require(store.tab(surface: 2)), terminal = try #require(store.tab(surface: 3))
        let machine = try #require(services.agentTabs.daemonListing(chat)?.machineID, "fixture: no daemon lists the chat tab")
        let fronts = services.agentTabs.frontedChats
        fronts.defaults = { nil }
        fronts.closeCloud = { _ in }
        fronts.reshow = { _, _ in }
        return Session(services: services, fronts: fronts, chat: chat, other: other, terminal: terminal, machine: machine)
    }

    /// The tabs of `session` whose title tracking `act` ends, by surface: each title is read under its own tracking,
    /// as each sidebar row's is.
    private static func titlesWoken(in session: Session, by act: @MainActor () -> Void) -> [SurfaceID] {
        let titles = TabTitleResolver(services: session.services)
        let woken = OSAllocatedUnfairLock(initialState: [SurfaceID]())
        for tab in session.tabs {
            let surface = tab.surface
            withObservationTracking { _ = titles.title(tab) } onChange: { woken.withLock { $0.append(surface) } }
        }
        act()
        return woken.withLock { $0 }.sorted()
    }

    /// The store's answer to a new tab's creation (`AgentTabStore.rekey`, once per tab made) and a tab's close reach
    /// the fronts for every tab; almost none of those tabs fronts a Cloud chat.
    @Test func aTabThatFrontsNothingWakesNoTitleWhenItIsRenamedOrGoes() throws {
        let session = try Self.session()
        // One Cloud chat shown in place, as in a session where the app asks the fronts about each tab that goes.
        session.fronts.front(session.key(session.other), with: Self.front)

        let renamed = Self.titlesWoken(in: session) { session.fronts.rekey(session.key("pending_tab_1"), to: session.key(session.chat)) }
        #expect(renamed.isEmpty, "a renamed tab that fronts nothing woke the titles of tabs \(renamed)")
        #expect(session.fronts.current(session.key("pending_tab_1")) == session.key(session.chat), "the rename is kept for a start on its way")

        let closed = Self.titlesWoken(in: session) { session.fronts.gone(session.key("tab_closed")) }
        #expect(closed.isEmpty, "a closed tab that fronts nothing woke the titles of tabs \(closed)")
        #expect(session.fronts.front(of: session.key(session.other)) == Self.front)
    }

    @Test func aFrontWakesTheTitleOfItsOwnTabAlone() throws {
        let session = try Self.session()
        let titles = TabTitleResolver(services: session.services)
        let own = titles.title(session.chat)

        let fronted = Self.titlesWoken(in: session) { session.fronts.front(session.key(session.chat), with: Self.front) }
        #expect(fronted == [session.chat.surface], "a front of one tab woke the titles of tabs \(fronted)")
        #expect(titles.title(session.chat) != own, "the tab still reads as its own page while it shows a Cloud chat")

        let unfronted = Self.titlesWoken(in: session) { session.fronts.gone(session.key(session.chat)) }
        #expect(unfronted == [session.chat.surface], "a front that went woke the titles of tabs \(unfronted)")
        #expect(titles.title(session.chat) == own, "the tab does not read as its own page once its Cloud chat went")
    }

    /// cmux#73990: a Cloud start begun on a provisional tab fronts the tab it became. The front moves with the rename,
    /// and the title of the tab it became is the one that reads it.
    @Test func aFrontMovesWithARenamedTabAndWakesTheTabItBecame() throws {
        let session = try Self.session()
        let provisional = session.key("pending_tab_2")
        session.fronts.front(provisional, with: Self.front)

        let moved = Self.titlesWoken(in: session) { session.fronts.rekey(provisional, to: session.key(session.chat)) }
        #expect(moved == [session.chat.surface], "a front that moved to one tab woke the titles of tabs \(moved)")
        #expect(session.fronts.front(of: session.key(session.chat)) == Self.front)
        #expect(session.fronts.front(of: provisional) == nil)
    }

    /// The readers of every front (a window's held workspaces, the machine watch, the Mac tab of a Cloud tab) are not
    /// woken by a tab that fronts nothing either.
    @Test func aTabThatFrontsNothingWritesNoFrontWhenItIsRenamedOrGoes() {
        let fronts = CloudFrontedChats()
        fronts.front(AgentTabKey(machine: "local", key: "tab_fronted"), with: Self.front)
        let woke = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = (fronts.isEmpty, fronts.workspaceIDs, fronts.frontedMachineIDs, fronts.mac(showing: Self.front.tab))
        } onChange: { woke.withLock { $0 = true } }

        fronts.rekey(AgentTabKey(machine: "local", key: "pending_tab_3"), to: AgentTabKey(machine: "local", key: "tab_3"))
        fronts.gone(AgentTabKey(machine: "local", key: "tab_3"))
        #expect(!woke.withLock { $0 }, "a tab that fronts nothing wrote the fronts")
        #expect(fronts.workspaceIDs == [Self.front.workspace])
    }
}
