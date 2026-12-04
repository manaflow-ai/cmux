import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A LOADED AGENT PAGE'S OBSERVERS READ ONLY ITS OWN WORKSPACE'S TAB LISTS. ``ActionWakesSession`` gives its agent
/// pages an address that loads nothing: a page that loads registers its view at the turn its load ends, a wall-clock
/// time, so the wakes of its observers moved between counted steps. That leaves the observers of a loaded page out of
/// the step counts of ``ActionWakesDoNotGrowWithSessionTests``. Here, in a small and a large session, the acted
/// workspace's chat (pane 11) loads the bundled page, and the test waits for the page's own subscription before it
/// counts. The subscription runs the page's replay (`AgentPaneView.attachPage`, `AgentPanePageHost.currentEvents`),
/// which registers the view with the machine link; the tab's wiring arms the chat header watch
/// (`AgentTabStore.wireHeader`).
///
/// Then the tab list of each other workspace is written once (`PaneModel.tabs`: the publication that each tab add,
/// close or move makes for its pane), and the test counts the wakes of those two observers. An observer that reads the
/// tab lists of every workspace wakes for every other workspace: 2 times in the small session, 300 in the large one.
/// Each of them reads its own workspace's tabs and the store's tab list revision, so none wakes. The write leaves the
/// revision as it is: it tells a read of another workspace's list from a read of the revision, which every tab list
/// change moves and which both observers read to find their tab (one wake per change, whatever the session size).
/// A registration that the page makes at a time of its own (it reads the header again when its chat's session
/// changes) adds an armed observer, never a wake here: the count does not depend on when the page loads.
///
/// Two checks show that the count sees both observers: a write of the chat's own pane's tab list wakes the header
/// watch, and a tab close in another workspace (a store change that moves the revision) wakes the machine link.
@MainActor @Suite(.serialized)
struct LoadedAgentPageWakesDoNotGrowWithSessionTests {
    private typealias Session = ActionWakesSession

    nonisolated static let small = 2
    nonisolated static let large = 300

    /// The sites of the acted chat page's observers (`#fileID:` of their trackings).
    nonisolated static let headerWatch = "CmuxNextApp/AgentChatHeaderWatch.swift:"
    nonisolated static let machineLink = "CmuxNextAgentPane/AgentPaneMachineLink.swift:"

    /// The wakes of the page's observers, by site.
    struct Probe {
        /// A write of the chat's own pane's tab list.
        var own: [String: Int] = [:]
        /// A tab close in another workspace.
        var close: [String: Int] = [:]
        /// The tab list writes of every other workspace, and how many of those workspaces woke one of them.
        var far: [String: Int] = [:]
        var farWaking = 0
        var farWorkspaces = 0
        /// Every observer the other workspaces' writes woke (their own rows and entries): the writes reach observers.
        var farAll = 0
    }

    static func pageWakes(_ wakes: [String: Int]) -> [String: Int] {
        wakes.filter { $0.key.hasPrefix(headerWatch) || $0.key.hasPrefix(machineLink) }
    }

    /// Returns once the page has subscribed to its host's events (`AgentPageProvider.subscribe`, which runs the
    /// page's replay): resumed from that replay, or at once when the page subscribed already. Never a wait for time.
    static func subscribed(_ provider: AgentPageProvider) async {
        guard !provider.hasSubscribers else { return }
        let waiter = Waiter()
        let replay = provider.replay
        provider.replay = { [weak provider] in
            let events = replay?() ?? []
            provider?.replay = replay
            waiter.ready()
            return events
        }
        await waiter.wait()
    }

    /// One wait for the page's subscription.
    @MainActor private final class Waiter {
        private var done = false
        private var waiting: CheckedContinuation<Void, Never>?

        func ready() {
            done = true
            waiting?.resume()
            waiting = nil
        }

        func wait() async {
            if done { return }
            await withCheckedContinuation { waiting = $0 }
        }
    }

    /// Writes each pane's tab list as it is: the publication of a tab list change, with no change.
    static func touch(_ panes: [PaneModel]) {
        for pane in panes {
            let tabs = pane.tabs
            pane.tabs = tabs
        }
    }

    private static func probe(others: Int) async throws -> Probe {
        try await Session.open(others: others, agentPages: [:]) { session in
            let chat = try session.tab(Session.surface(1, 3))
            // A click on the chat's strip tab shows it. Its page is made by the call the pane's show makes (the show
            // may wait for a frame to make it; this makes it now, or returns the page the show made).
            try session.pane(Session.p1).select(StripTabID(chat.id))
            let view = try #require(session.services.agentTabs.view(for: chat.id, machine: session.services.machines.local.machineID),
                                    "fixture: the acted workspace's chat has no page (no bundled agent page in this build)")
            let provider = try #require(view.pageEvents, "fixture: the chat's page is not on the page host")
            await Self.subscribed(provider)

            var probe = Probe()
            // `measure` brings the window to rest first: the machine link's observation, started by the replay, is armed.
            let ownPane = try session.pane(Session.p1).pane
            let own = try await session.measure { Self.touch([ownPane]) }
            probe.own = Self.pageWakes(own.wakes)
            await session.rest()

            for workspace in session.store.workspaces where workspace.key?.rawValue != Session.actedKey {
                let panes = workspace.screens.flatMap(\.panes), wakes = ObservationWakes()
                ObservationWakes.$current.withValue(wakes) { Self.touch(panes) }
                let woke = Self.pageWakes(wakes.bySite)
                if !woke.isEmpty { probe.farWaking += 1 }
                probe.far.merge(woke, uniquingKeysWith: +)
                probe.farWorkspaces += 1
                probe.farAll += wakes.count
                // The hops of the woken observers: each one is armed again before the next workspace's write.
                await LargeSessionWindowFixture.drainMain()
            }

            // Workspace 2's second terminal closes (the daemon's `tab-closed`): the tab list revision moves.
            let closed = Session.surface(2, 2)
            let close = try await session.measure {
                session.apply([.tabClosed(TabDelta(workspace: WorkspaceHandle(rawValue: 2), screen: ScreenID(rawValue: 2), pane: PaneID(rawValue: 21),
                                                   surface: closed, index: nil, entity: TabSnapshot(surface: closed, title: "zsh")))])
            }
            probe.close = Self.pageWakes(close.wakes)
            return probe
        }
    }

    @Test(.timeLimit(.minutes(10)), arguments: [small, large])
    func aTabListWriteInAnotherWorkspaceWakesNoObserverOfTheLoadedChatPage(_ others: Int) async throws {
        let probe = try await Self.probe(others: others)
        print("LoadedAgentPage \(others): own tab list woke \(probe.own.sorted { $0.key < $1.key }), "
            + "tab close in another workspace woke \(probe.close.sorted { $0.key < $1.key }), "
            + "other workspaces' tab lists woke \(probe.far.sorted { $0.key < $1.key }) in \(probe.farWaking) of \(probe.farWorkspaces) "
            + "(all observers: \(probe.farAll))")
        #expect(probe.farWorkspaces == others, "fixture: \(probe.farWorkspaces) other workspaces written, not \(others)")
        #expect(probe.farAll > 0, "fixture: the other workspaces' tab list writes woke no observer (the counter is not wired)")
        #expect(probe.own.keys.contains { $0.hasPrefix(Self.headerWatch) },
                "fixture: a write of the chat's own tab list woke no chat header watch (not armed, or not counted): \(probe.own)")
        #expect(probe.close.keys.contains { $0.hasPrefix(Self.machineLink) },
                "fixture: a tab close woke no machine link: the page's subscription did not register its view: \(probe.close)")
        #expect(probe.far.isEmpty,
                "the tab list writes of \(probe.farWaking) of \(others) other workspaces woke the loaded chat page's observers: \(probe.far)")
    }
}
