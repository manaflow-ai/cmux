#if os(iOS)
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI
import UIKit

/// Chief's other open tabs, the way a workspace shows its own (Aziz, 2026-12-14: "i want the chief
/// to have a zoom out button just like workspaces do to let the user see the other open tabs";
/// 2026-12-15: Chief is in the tabs layout but can't be closed, and every tab opened from there has
/// a Back that returns to Chief).
///
/// On the Mac, Chief's area is its Home workspace: the Chief chat docked on the left and whatever
/// Chief opened (terminals, browser pages, splits) beside it. The phone keeps that Home less its
/// chat dock (``ChiefArea``). The Chief bar's tabs button (the workspace page's own glyph, its own
/// glass right of the "…") pushes that area's tab grid onto the Chief stack: Chief's card first
/// (the Chief screen as it was, with no close button: ``WorkspaceChiefTab``), then every tab Chief
/// has open. Chief's card zooms back into Chief and pops; any other tab opens as a workspace's does,
/// and Back, from the grid or from that tab, pops to the Chief screen.
@MainActor
struct ChiefPanesContext {
    let shell: ShellModel

    /// The area of the focused Mac (whose Chief the tab shows), never another Mac's; mock data, with
    /// no link and so no focus, shows the one area it has.
    var area: Workspace? {
        guard let live = shell.live else { return shell.store.chiefArea(macID: nil) }
        return live.focusedMacID.flatMap { shell.store.chiefArea(macID: $0) }
    }

    /// The bar's tabs button, nil (no button) while the focused Mac lists no Chief area.
    var showTabs: (@MainActor () -> Void)? {
        guard area != nil else { return nil }
        return { open() }
    }

    /// Push Chief's tab grid over the Chief screen, Chief's card the screen as it is now.
    func open() {
        guard let area else { return }
        shell.chiefPath.append(ChiefTabsDestination(workspaceID: area.id, still: Self.still(of: Self.keyWindow)))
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

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
    }

    private static func still(of window: UIWindow?) -> UIImage? {
        guard let window, window.bounds.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }
}

/// Chief's tab grid on the Chief stack (``ChiefPanesContext/open()``). Equal by its push: the still
/// is the Chief screen when the button was tapped.
struct ChiefTabsDestination: Hashable {
    let id = UUID()
    let workspaceID: String
    let still: UIImage?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension View {
    /// The Chief stack's page for ``ChiefTabsDestination``: Chief's area as a workspace page, opened
    /// on its grid with Chief's card first. Its bar's Back pops to Chief from the grid and from any
    /// tab opened from it; Chief's card zooms into the Chief screen's still, then pops at once.
    func chiefTabsDestination(_ shell: ShellModel) -> some View {
        navigationDestination(for: ChiefTabsDestination.self) { destination in
            WorkspaceScreen(store: shell.store, workspaceID: destination.workspaceID, terminal: shell.terminalTabs,
                            creator: shell.creator, startsInGrid: true,
                            openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing,
                            chiefTab: WorkspaceChiefTab(subtitle: macName(shell, destination.workspaceID), still: destination.still) {
                                // The zoom into Chief's card ended on the Chief screen's own pixels:
                                // pop with no slide, so the live screen takes its place in the frame.
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) { shell.chiefPath = NavigationPath() }
                            })
                .accessibilityIdentifier("chief.workspace")
        }
    }
}

/// The Chief card's line under "Chief": its Mac, as a workspace's title row names it.
@MainActor private func macName(_ shell: ShellModel, _ workspaceID: String) -> String {
    guard let macID = shell.store.workspace(id: workspaceID)?.macID else { return "" }
    return shell.store.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? ""
}
#endif
