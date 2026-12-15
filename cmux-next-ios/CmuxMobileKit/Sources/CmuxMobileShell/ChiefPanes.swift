#if os(iOS)
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI

/// Chief's other open tabs, the way a workspace shows its own (Aziz, 2026-12-14: "i want the chief
/// to have a zoom out button just like workspaces do to let the user see the other open tabs";
/// 2026-12-15: Chief is not among the tabs shown, every tab opened from there has a Back that returns
/// to Chief, and Chief can't be closed).
///
/// On the Mac, Chief's area is its Home workspace: the Chief chat docked on the left and whatever
/// Chief opened (terminals, browser pages, splits) beside it. The phone keeps that Home less its
/// chat dock (``ChiefArea``). The Chief screen's tabs button (the workspace page's own glyph) pushes
/// that area's tab grid over Chief: only the tabs Chief opened, never Chief itself, so Chief is
/// never a card to close. A tab opens as any workspace's does, and Back, from the grid or from a
/// tab, pops to the Chief screen.
@MainActor
struct ChiefPanesContext {
    let shell: ShellModel

    /// The area of the focused Mac (whose Chief the tab shows), never another Mac's; mock data, with
    /// no link and so no focus, shows the one area it has.
    var area: Workspace? {
        guard let live = shell.live else { return shell.store.chiefArea(macID: nil) }
        return live.focusedMacID.flatMap { shell.store.chiefArea(macID: $0) }
    }

    /// Chief has a tab open on the Mac: the button shows only then (an empty grid would be one blank
    /// placeholder card, Chief never being one of its cards).
    var hasTabs: Bool { area.map { !$0.tabs.isEmpty } ?? false }

    /// Push Chief's tab grid over the Chief screen.
    func open() {
        guard let area, !area.tabs.isEmpty else { return }
        shell.chiefPath.append(ChiefTabsDestination(workspaceID: area.id))
    }

    /// DEBUG captures press the button at launch once Chief's area is listed
    /// (`-cmux-mobile-chief-tabs-open`).
    static var opensAtLaunch: Bool {
        #if DEBUG
        CommandLine.arguments.contains("-cmux-mobile-chief-tabs-open")
        #else
        false
        #endif
    }
}

/// Chief's tab grid on the Chief stack (``ChiefPanesContext/open()``).
struct ChiefTabsDestination: Hashable {
    let workspaceID: String
}

/// The Chief root's bar item: the workspace page's tab button (TabsKit's `square.on.square`).
/// Shown once the focused Mac listed Chief's area (its Home) with a tab open in it.
struct ChiefTabsButton: ToolbarContent {
    let context: ChiefPanesContext

    var body: some ToolbarContent {
        if context.hasTabs {
            ToolbarItem(placement: .topBarTrailing) {
                Button { context.open() } label: {
                    Image(systemName: "square.on.square")
                }
                .accessibilityLabel("Show Chief's Tabs")
                .accessibilityIdentifier("chief.tabs")
            }
        }
    }
}

extension View {
    /// The Chief stack's page for ``ChiefTabsDestination``: Chief's area as a workspace page, opened
    /// on its grid. Its bar's Back pops to Chief from the grid and from any tab opened from it.
    func chiefTabsDestination(_ shell: ShellModel) -> some View {
        navigationDestination(for: ChiefTabsDestination.self) { destination in
            WorkspaceScreen(store: shell.store, workspaceID: destination.workspaceID, terminal: shell.terminalTabs,
                            creator: shell.creator, startsInGrid: true,
                            openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing)
                .accessibilityIdentifier("chief.workspace")
        }
    }
}
#endif
