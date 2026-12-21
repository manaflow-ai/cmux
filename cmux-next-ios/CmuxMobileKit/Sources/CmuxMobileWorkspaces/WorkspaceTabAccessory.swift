#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// The row above the toolbar: the agent's composer (or permission bar), the
/// terminal's key bar. Browser tabs have none.
struct WorkspaceTabAccessory: View {
    let source: WorkspaceTabsSource
    let tabID: String
    let context: TabsKitContentContext

    @Environment(\.cmuxMobileLayoutClass) private var layoutClass

    var body: some View {
        row.modifier(AccessoryFloor(context: context))
    }

    /// A browser tab's address row goes under the tab strip on a wide window (iPhone Duo's inner
    /// display, iPad), where Safari keeps its address field and ‹ ›; at the bottom on a phone.
    static func browserRowAtTop(_ layout: CmuxMobileLayoutClass) -> Bool { layout == .wide }

    /// A browser tab's address row, ‹ ›, the address capsule and the Keyboard toggle (`BrowserBottomRow`).
    static func browserRow(source: WorkspaceTabsSource, tab: WorkspaceTab, workspace: Workspace, tabID: String,
                           context: TabsKitContentContext, atTop: Bool) -> BrowserBottomRow {
        BrowserBottomRow(tab: source.kitTab(tab, in: workspace),
                         streamed: source.streamedPage(tab),
                         onBack: { source.goBackInPage(tabID) }, onForward: { source.goForward(tabID) },
                         onAddress: { context.beginAddressEditing() },
                         onMenu: { context.openPageMenu(from: $0) }, onReload: { source.reloadOrStop(tabID) },
                         menuOpen: context.isPageMenuOpen, safeBottom: context.safeAreaInsets.bottom, atTop: atTop)
    }

    @ViewBuilder private var row: some View {
        if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            switch tab.kind {
            case .agent:
                AgentChatBottomStack(store: source.chatStore(tab, workspace), surface: source.surface(tab.id))
            case .terminal where source.showsChatFace(tab, in: workspace):
                // A View Only chat takes no prompt: no key bar over it (the terminal face has it).
                EmptyView()
            case .terminal:
                let context = context
                source.terminal.accessory(for: tab, in: workspace, context: TerminalTabContext(
                    safeAreaInsets: context.safeAreaInsets, isInteractive: context.isInteractive,
                    isZoomGestureActive: context.isZoomGestureActive, reportScroll: { context.reportScroll(fingerDelta: $0) }))
            case .browser where context.showsTabStrip && !Self.browserRowAtTop(layoutClass):
                // Horizontal tabs: the tabs fill the top bar, so the page's address sits at the
                // bottom, where an agent tab has its composer (Aziz, 2026-11-24), in the old
                // bottom bar's row: ‹ › and the Keyboard toggle beside it (I30).
                Self.browserRow(source: source, tab: tab, workspace: workspace, tabID: tabID, context: context, atTop: false)
            case .browser:
                // No strip, or a wide window: the row is under the strip (`WorkspaceTabPage`).
                EmptyView()
            case .simulator:
                if let model = source.simulator(tab) { StreamedSimulatorAccessory(model: model) }
            }
        }
    }
}

/// Keeps the accessory row from going below its resting place above the
/// expanded toolbar. TabsKit places the row at the keyboard's height while
/// the keyboard is up; an interactive dismissal drags the keyboard under the
/// toolbar before it reports 0, so the row followed it down, then jumped
/// back up. This lifts the row by however far it would sink, as a render
/// effect (no layout feedback). A collapsed toolbar rests lower, so the
/// floor applies only with the toolbar expanded.
struct AccessoryFloor: ViewModifier {
    let context: TabsKitContentContext

    func body(content: Content) -> some View {
        let floor = context.pageSize.height - context.safeAreaInsets.bottom
        let applies = !context.isToolbarCollapsed && floor > 0
        content.visualEffect { effect, proxy in
            effect.offset(y: applies ? -Self.overshoot(maxY: proxy.frame(in: .global).maxY, floor: floor) : 0)
        }
    }

    /// Points the row's bottom sits below the floor (0 when above it).
    nonisolated static func overshoot(maxY: CGFloat, floor: CGFloat) -> CGFloat {
        max(0, maxY - floor)
    }
}
#endif
