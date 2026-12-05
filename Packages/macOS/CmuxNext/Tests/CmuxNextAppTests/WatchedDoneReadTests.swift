import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextSettings
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// Default call (coordinator, 2026-10-14, reversible): a turn that finishes in a pane the user is
/// watching is already seen, so it does not mark the workspace unread. The notification stays in
/// the history and an OSC 7501 done keeps its done state on the row. Approval, question, plan
/// review and error always mark unread, watched or not, and an unwatched pane behaves as before.
/// Showcase captures (`CMUX_NEXT_SHOWCASE`) take the same path, without banners.
/// That read on sight is the `focus` dismissal's, the default again since
/// https://github.com/manaflow-ai/cmux/issues/25662. Under `click` a watched finish posts no banner
/// but keeps its ring until the pane is clicked or typed in.
@MainActor
struct WatchedDoneReadTests {
    /// The pane the person is in: on screen and the focused content of the key window.
    static let watched = TerminalVisibility(tabSelected: true, paneOnScreen: true, windowShown: true, appActive: true, focused: true)
    /// A pane on screen beside the one the person is in (a split, Home's terminals beside its chat).
    static let onScreen = TerminalVisibility(tabSelected: true, paneOnScreen: true, windowShown: true, appActive: true)

    struct Arrival {
        let service: NotificationCenterService
        let store: DaemonStore
        let located: LocatedTab

        var read: Bool { service.log.contains("ack \(located.tab.id)") }
    }

    /// Delivers one daemon notification (`source`, `level`, `title`) to a tab whose OSC 7501
    /// records are `records`, seen as `visibility`.
    static func arrive(source: String, level: String, title: String, records: String = "[]",
                       marker: TabNotification? = nil,
                       visibility: TerminalVisibility, showcase: Bool = false,
                       dismissal: NotificationDismissal = .focus) throws -> Arrival {
        _ = NSApplication.shared
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, terminalResourceID: "term_7", notification: marker)])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let line = #"{"type":"stream_item","item":{"kind":"snapshot","snapshot":{"terminals":[{"id":"term_7","extra":{"program_status":\#(records)}}],"extra":{"state":{}}}}}"#
        store.session.apply(try #require(SessionStreamItem.decode(Data(line.utf8))), in: store)
        let wire = #"{"notification":5,"title":"\#(title)","body":"","level":"\#(level)","surface":1,"source":"\#(source)"}"#
        let notification = try JSONDecoder().decode(DaemonNotification.self, from: Data(wire.utf8))
        store.apply(.notification(notification))
        let workspace = try #require(store.workspaces.first)
        let paneModel = try #require(workspace.screens.first?.panes.first)
        let located = LocatedTab(tab: try #require(paneModel.tabs.first), pane: paneModel, workspace: workspace)

        let service = NotificationCenterService()
        service.preferences.dismissal = dismissal
        service.terminalNotificationsEnabled = { true }
        service.desktopPostingEnabled = !showcase
        service.arrive(notification, located: located, visibility: visibility)
        // The daemon raises the tab's unread marker for every notification it commits and follows with `tree-changed`
        // (cmux-tui `raise_notification_ring`); the app reads it from there, so the fixture gives it the same. Without
        // it no tab here ever held an unread marker: a pane only on screen showed no dot and drew no ring, and going
        // in had nothing to read. A test that passes `marker` keeps its own (an earlier unread ask or error).
        if marker == nil {
            located.tab.notification = TabNotification(notification: notification.notification, unread: true,
                                                       level: notification.level, source: notification.source)
        }
        return Arrival(service: service, store: store, located: located)
    }

    @Test func aTurnThatFinishesInAWatchedPaneIsReadButStaysInTheHistory() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.watched)
        #expect(arrival.read, "the user watched it finish")
        #expect(arrival.store.notifications.map(\.notification.rawValue) == [5], "the history keeps it")
        #expect(arrival.service.desktop.posted.isEmpty)
    }

    @Test func aProgramDoneInAWatchedPaneIsReadAndKeepsItsDoneState() throws {
        let records = #"[{"id":"","state":"done","app":"make","updated_seq":"4"}]"#
        let arrival = try Self.arrive(source: "terminal", level: "info", title: "make is done", records: records, visibility: Self.watched)
        #expect(arrival.read)
        #expect(StatusMapping.shared.outcome(arrival.located.tab) == .success, "the row still shows it done")
    }

    /// The default `focus`: a finish in the pane the person watches is read at once, with no banner
    /// and no ring to click away (https://github.com/manaflow-ai/cmux/issues/25662).
    @Test func aWatchedTurnIsReadWithoutABannerByDefault() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.watched,
                                      dismissal: NotificationPreferences().dismissal)
        #expect(arrival.read, "a watched finish rang the pane again")
        #expect(arrival.service.desktop.posted.isEmpty, "a watched finish posted a banner")
    }

    @Test func aWatchedProgramDoneIsReadWithoutABannerByDefault() throws {
        let records = #"[{"id":"","state":"done","app":"make","updated_seq":"4"}]"#
        let arrival = try Self.arrive(source: "terminal", level: "info", title: "make is done", records: records, visibility: Self.watched,
                                      dismissal: NotificationPreferences().dismissal)
        #expect(arrival.read, "a watched done rang the pane again")
        #expect(arrival.service.desktop.posted.isEmpty, "a watched done posted a banner")
    }

    /// Under `click`, chosen in Settings, a watched finish keeps its ring until the pane is clicked.
    @Test func aWatchedTurnKeepsItsRingUnderTheClickMode() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.watched,
                                      dismissal: .click)
        #expect(!arrival.read, "the ring cleared with no click in the pane")
        #expect(arrival.service.desktop.posted.isEmpty, "a watched finish posted a banner")
    }

    /// The timeout dismissal keeps a watched finish unread and still clears it at its deadline.
    @Test func aWatchedTurnUnderTheTimeoutModeGetsItsDeadline() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.watched,
                                      dismissal: .timeout)
        #expect(!arrival.read)
        #expect(arrival.service.log.contains { $0.hasPrefix("timeout \(arrival.located.tab.id) ") }, "no deadline was scheduled")
        #expect(arrival.service.desktop.posted.isEmpty)
    }

    @Test(arguments: [("warning", "Claude needs approval"), ("warning", "Claude asked a question"),
                      ("warning", "Claude requested plan review"), ("error", "Claude reported an error")])
    func anAskOrAnErrorStaysUnreadInAWatchedPane(_ level: String, _ title: String) throws {
        let arrival = try Self.arrive(source: "agent", level: level, title: title, visibility: Self.watched)
        #expect(!arrival.read, "\(title) needs the user even while they watch")
    }

    @Test(arguments: [NotificationLevel.warning, .error])
    func aWatchedTurnLeavesAnEarlierUnreadAskOrErrorUnread(_ level: NotificationLevel) throws {
        let marker = TabNotification(notification: NotificationID(rawValue: 4), unread: true, level: level, source: "agent")
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", marker: marker, visibility: Self.watched)
        #expect(!arrival.read, "reading the tab would read the \(level) the user has not seen")
    }

    /// https://github.com/manaflow-ai/cmux/issues/66250: a terminal agent (Claude Code's hook) that
    /// finishes in a pane on screen but not focused keeps its dot and rings its pane until the
    /// person goes in. Read on arrival, its ring went within ~80 ms, never seen, and Home's
    /// terminals, always on screen beside the chat, never rang.
    @Test func aTurnThatFinishesInAPaneOnlyOnScreenRingsItsPane() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.onScreen,
                                      dismissal: NotificationPreferences().dismissal)
        #expect(!arrival.read, "a pane the person was not in read its finish on arrival")
        #expect(arrival.located.tab.showsUnread, "the tab lost its dot")
        let marks = arrival.service.attentionMarks(for: arrival.located.workspace)
        #expect(marks[LayoutPaneID(arrival.located.pane.id)] != nil, "the tab shows its dot but its pane draws no ring")
        #expect(arrival.service.desktop.posted.isEmpty, "a finish on screen posted a banner")
    }

    /// The terminal's own OSC 7501 done (`claude-code is done`) for a pane only on screen does the same.
    @Test func aProgramDoneInAPaneOnlyOnScreenRingsItsPane() throws {
        let records = #"[{"id":"","state":"done","app":"claude-code","updated_seq":"4"}]"#
        let arrival = try Self.arrive(source: "terminal", level: "info", title: "claude-code is done", records: records,
                                      visibility: Self.onScreen, dismissal: NotificationPreferences().dismissal)
        #expect(!arrival.read, "a pane the person was not in read its done on arrival")
        let marks = arrival.service.attentionMarks(for: arrival.located.workspace)
        #expect(marks[LayoutPaneID(arrival.located.pane.id)] != nil, "the done's pane draws no ring")
        #expect(arrival.service.desktop.posted.isEmpty, "a done on screen posted a banner")
    }

    /// The dot and the ring then clear together when the person goes in (cmux#66105's invariant).
    @Test func goingIntoThePaneClearsTheDotAndTheRingTogether() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.onScreen,
                                      dismissal: NotificationPreferences().dismissal)
        arrival.service.interacted(.focus, tab: arrival.located.tab)
        #expect(arrival.read, "focusing the pane did not read it")
        #expect(!arrival.located.tab.showsUnread, "the dot stayed after the read")
        #expect(arrival.service.attentionMarks(for: arrival.located.workspace).isEmpty, "the ring stayed after the read")
    }

    @Test func aTurnThatFinishesUnwatchedStaysUnread() throws {
        let arrival = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: .hidden)
        #expect(!arrival.read)
    }

    @Test func showcaseReadsAWatchedTurnLikeTheAppWithoutABanner() throws {
        let watched = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: Self.watched, showcase: true)
        #expect(watched.read)
        let unwatched = try Self.arrive(source: "agent", level: "info", title: "Claude finished", visibility: .hidden, showcase: true)
        #expect(!unwatched.read)
        #expect(unwatched.service.desktop.posted.isEmpty, "showcase posts no banners")
    }
}
