#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI
import UIKit

/// Chief's other open tabs, the way a workspace shows its own (Aziz, 2026-12-14: "i want the chief
/// to have a zoom out button just like workspaces do to let the user see the other open tabs").
///
/// On the Mac, Chief's area is its Home workspace: the Chief chat docked on the left and whatever
/// Chief opened (terminals, browser pages, splits) beside it. The phone keeps that Home less its
/// chat dock (``ChiefArea``). The Chief tab's zoom-out button, the workspace page's own glyph,
/// opens it in the workspace page with Chief as its first tab, and zooms out of Chief into the tab
/// grid: Chief's card and every tab Chief has open. A tab opens as any workspace's does; Chief's
/// card zooms back into the Chief screen.
@MainActor
struct ChiefPanesContext {
    let shell: ShellModel

    /// The area of the focused Mac (whose Chief the tab shows), never another Mac's; mock data, with
    /// no link and so no focus, shows the one area it has.
    var area: Workspace? {
        guard let live = shell.live else { return shell.store.chiefArea(macID: nil) }
        return live.focusedMacID.flatMap { shell.store.chiefArea(macID: $0) }
    }
}

/// The Chief tab's zoom-out: the button's state and the workspace page it covers Chief with.
@MainActor @Observable final class ChiefZoomOut {
    /// Chief's workspace is up, over the Chief tab.
    var shown: ChiefZoomOutPage?

    struct ChiefZoomOutPage: Identifiable {
        let id = UUID()
        let workspaceID: String
        let still: UIImage?
    }

    /// The button: a picture of the Chief screen as it is (the Chief tab's page and card, so the
    /// zoom out of it is the screen's own pixels), then Chief's workspace over it, with no motion of
    /// its own: the zoom is TabsKit's.
    func open(_ area: Workspace?, from view: UIView?) {
        guard let area else { return }
        shown = ChiefZoomOutPage(workspaceID: area.id, still: Self.still(of: view?.window ?? Self.keyWindow))
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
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

    static func still(of window: UIWindow?) -> UIImage? {
        guard let window, window.bounds.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }
}

/// The Chief root's bar item: the workspace page's tab button (TabsKit's `square.on.square`).
/// Shown once the focused Mac listed Chief's area (its Home).
struct ChiefZoomOutButton: ToolbarContent {
    let context: ChiefPanesContext
    let zoom: ChiefZoomOut

    var body: some ToolbarContent {
        if context.area != nil {
            ToolbarItem(placement: .topBarTrailing) {
                ChiefZoomOutControl(context: context, zoom: zoom)
            }
        }
    }
}

/// The button itself, with the view it reads its window from (for the picture of the screen).
private struct ChiefZoomOutControl: View {
    let context: ChiefPanesContext
    let zoom: ChiefZoomOut
    @State private var anchor = WeakView()

    var body: some View {
        Button { zoom.open(context.area, from: anchor.view) } label: {
            Image(systemName: "square.on.square")
        }
        .accessibilityLabel("Show Chief's Tabs")
        .accessibilityIdentifier("chief.tabs")
        .background(ViewAnchor(anchor: anchor))
    }
}

/// Chief's workspace over the Chief tab (no transition: TabsKit zooms out of Chief's card). Back,
/// or Chief's card, takes it away.
struct ChiefZoomOutCover: ViewModifier {
    let shell: ShellModel
    @Bindable var zoom: ChiefZoomOut

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: $zoom.shown) { page in
                NavigationStack {
                    WorkspaceScreen(store: shell.store, workspaceID: page.workspaceID, terminal: shell.terminalTabs, creator: shell.creator,
                                    openWorkspace: { workspace in
                                        close()
                                        shell.show(workspace: workspace)
                                    },
                                    screenSharing: shell.screenSharing,
                                    chiefTab: WorkspaceChiefTab(subtitle: subtitle(page.workspaceID), still: page.still) { close() })
                }
                .accessibilityIdentifier("chief.workspace")
            }
            // The cover comes and goes with no slide of its own: TabsKit's zoom is the motion.
            .transaction(value: zoom.shown?.id) { $0.disablesAnimations = true }
    }

    private func close() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { zoom.shown = nil }
    }

    /// The card's line under "Chief": its Mac, as a workspace's title row names it.
    private func subtitle(_ workspaceID: String) -> String {
        guard let macID = shell.store.workspace(id: workspaceID)?.macID else { return "" }
        return shell.store.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? ""
    }
}

/// A view reference for UIKit work a SwiftUI button starts (the window to take a picture of).
@MainActor final class WeakView {
    weak var view: UIView?
}

private struct ViewAnchor: UIViewRepresentable {
    let anchor: WeakView

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}
#endif
