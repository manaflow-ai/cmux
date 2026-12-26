import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// Lawrence, 2026-12-03: "cmd opt u to mark as unread has bugs; ideal behavior is it toggles for only the active tab.
/// and show around pane. but not for pane. must be for tab." Unread is tab state. Option-Command-U (Toggle Unread)
/// marks the tab the focused pane shows, or reads it when it shows unread, and touches no other tab and no workspace
/// mark. Before, a workspace with any unread dot (another tab's) was read whole instead (636b44836cb3, #66177): the
/// active tab was never marked and every other tab lost its mark. The pane rings while the tab it shows is unread, so
/// the ring follows the tab, not the pane. The palette's Mark Tab Unread is the same toggle. The app runs against a
/// same-tree cmux-tui daemon; the key's action is the registry's `toggleUnread`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ToggleUnreadActiveTabTests {
    /// The focused pane with two terminal tabs, the new one shown: the shown tab, the other tab and their workspace.
    private struct TwoTabs {
        var pane: PaneController
        var shown: TabModel
        var other: TabModel
        var workspace: WorkspaceModel
    }

    private static func twoTabs(_ services: AppServices, _ connection: DaemonConnection) async throws -> TwoTabs {
        try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
        let window = try #require(services.windows.active)
        let pane = try #require(window.focusedPane, "the window has no focused pane")
        let workspace = try #require(window.state.workspaceID.flatMap(services.workspace(id:)), "no workspace in the active window")
        let store = services.daemon.store
        let other = try #require(pane.pane.tabs.first, "the pane has no tab")
        let surface = try await connection.newTab(in: pane.pane.handle).surface
        try await PinnedPageTests.until({ store.tab(surface: surface) != nil }, report: { "the daemon never made the second tab" })
        let shown = try #require(store.tab(surface: surface))
        try await PinnedPageTests.until({ pane.orderedIDs.contains { $0.rawValue == shown.id } },
                                        report: { "the strip never showed \(shown.id): \(pane.orderedIDs.map(\.rawValue))" })
        pane.select(StripTabID(shown.id))
        try #require(pane.stripModel.selectedID?.rawValue == shown.id)
        #expect(!workspace.showsUnreadDot, "a fresh workspace has no unread dot")
        return TwoTabs(pane: pane, shown: shown, other: other, workspace: workspace)
    }

    private static func mark(_ tab: TabModel, _ services: AppServices) async throws {
        try TabUnreadMark.set(true, tab: tab, daemon: services.daemon)
        try await PinnedPageTests.until({ tab.markedUnread }, report: { "the daemon never marked tab \(tab.id) unread" })
    }

    private static func press(_ services: AppServices, _ id: ActionID = "toggleUnread") {
        #expect(services.registry.perform(id, invocation: ActionInvocation(origin: .user)), "\(id) did not run")
    }

    /// The panes that ring when the pane shows `tab` (a window's selection decides what a pane shows).
    private static func rings(_ services: AppServices, _ setup: TwoTabs, showing tab: TabModel) -> Bool {
        !services.notifications.attentionMarks(for: setup.workspace) { _ in tab.id }.isEmpty
    }

    /// Another tab of the workspace is unread (its dot shows on the row): the key still marks the active tab, and the
    /// other tab keeps its mark. Before, the workspace was read whole and the active tab stayed read.
    @Test func theKeyMarksTheActiveTabEvenWhenAnotherTabIsUnread() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            try await Self.mark(setup.other, services)
            #expect(setup.workspace.showsUnreadDot)

            Self.press(services)
            try await PinnedPageTests.until({ setup.shown.markedUnread },
                                            report: { "Option-Command-U did not mark the active tab \(setup.shown.id) (other marked: \(setup.other.markedUnread))" })
            #expect(setup.other.markedUnread, "Option-Command-U read another tab of the workspace")
            #expect(!setup.workspace.markedUnread, "Option-Command-U marked the workspace, not the tab")
        }
    }

    /// Pressed again, the key reads the active tab only: another unread tab keeps its mark and the row keeps its dot.
    @Test func pressedAgainTheKeyReadsOnlyTheActiveTab() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            try await Self.mark(setup.other, services)
            Self.press(services)
            try await PinnedPageTests.until({ setup.shown.markedUnread }, report: { "the first press did not mark the active tab" })

            Self.press(services)
            try await PinnedPageTests.until({ !setup.shown.markedUnread }, report: { "the second press did not read the active tab" })
            #expect(setup.other.markedUnread, "the second press read another tab too")
            #expect(setup.workspace.showsUnreadDot, "the other tab is still unread, yet the row lost its dot")
        }
    }

    /// The ring is the tab's: the pane rings while it shows the marked tab and not while it shows the other one; reading
    /// the tab ends it.
    @Test func theRingFollowsTheMarkedTabNotThePane() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            Self.press(services)
            try await PinnedPageTests.until({ setup.shown.markedUnread }, report: { "Option-Command-U did not mark the active tab" })
            #expect(!setup.other.markedUnread, "Option-Command-U marked the pane's other tab too")
            #expect(Self.rings(services, setup, showing: setup.shown), "the pane shows the marked tab, yet it draws no ring")
            #expect(!Self.rings(services, setup, showing: setup.other), "the pane shows a read tab, yet it rings for its other tab")

            Self.press(services)
            try await PinnedPageTests.until({ !setup.shown.markedUnread }, report: { "the second press did not read the tab" })
            #expect(!Self.rings(services, setup, showing: setup.shown), "the read tab still rings")
        }
    }

    /// The palette's Mark Tab Unread does what the key does, on the same tab, whatever tab kind: one tab mark.
    @Test func thePalettesMarkTabUnreadIsTheSameToggle() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            try await Self.mark(setup.other, services)
            Self.press(services, "palette.toggleTabUnread")
            try await PinnedPageTests.until({ setup.shown.markedUnread }, report: { "Mark Tab Unread did not mark the active tab" })
            #expect(setup.other.markedUnread)
            Self.press(services, "palette.toggleTabUnread")
            try await PinnedPageTests.until({ !setup.shown.markedUnread }, report: { "Mark Tab Unread again did not read the active tab" })
            #expect(setup.other.markedUnread)
        }
    }
}
