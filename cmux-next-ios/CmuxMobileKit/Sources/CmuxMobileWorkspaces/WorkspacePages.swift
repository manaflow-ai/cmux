#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// The pages pushed over a workspace (swipe back returns), and its command palette sheet: Search Agent Chats (the Mac's chats),
/// its Screens, its Panes and a tab group's actions (`WorkspaceRoute`), and Fork Conversation…'s
/// question of where the copy of the chat opens (the Mac's fork destinations). Kept apart from
/// `WorkspaceScreen.body`, whose modifier chain is long enough for the type checker already.
struct WorkspacePages: ViewModifier {
    let source: WorkspaceTabsSource
    /// Developer > Command Palette Style: the sheet styles are drawn here, the others by `PaletteStyleHost`.
    @AppStorage(PaletteStyle.key) private var paletteStyleName = DevSwitch.paletteStyle.defaultValue

    func body(content: Content) -> some View {
        content
            .navigationDestination(isPresented: Binding(get: { source.showsAgentChats }, set: { source.showsAgentChats = $0 })) {
                AgentChatsScreen(source: source)
            }
            .navigationDestination(item: Binding(get: { source.route }, set: { source.route = $0 })) { route in
                page(route)
            }
            // Command Palette… (page menu, Cmd-Shift-P, Cmd-K). The picked row runs when the sheet's
            // content has disappeared: run from `onDismiss`, a row that opens another workspace's
            // page left the phone on this one (rig run, verify/parity/pq_palette.py searchtabs).
            // An overlay style draws the palette itself: the sheet stays down, and its dismissal
            // (a style switched while it was up) leaves the palette open for the overlay.
            .sheet(item: Binding(get: { PaletteStyle.named(paletteStyleName).usesSheet ? source.palette : nil },
                                 set: { if PaletteStyle.named(paletteStyleName).usesSheet { source.palette = $0 } })) { scope in
                Group {
                    if PaletteStyle.named(paletteStyleName) == .detent {
                        DetentPaletteSheet(source: source, scope: scope)
                    } else {
                        CommandPaletteSheet(source: source, scope: scope)
                            .presentationDetents([.large])
                    }
                }
                .onDisappear { source.paletteDismissed() }
            }
            .background { PaletteKeys(source: source) }
            .confirmationDialog(String(localized: "mobile.workspaces.fork.title", defaultValue: "Fork Conversation", bundle: .module), isPresented: Binding(
                get: { source.forkingTab != nil },
                set: { shown in if !shown { source.forkingTab = nil } }
            ), titleVisibility: .visible, presenting: source.forkingTab) { tab in
                ForEach(ChatForkDestination.allCases) { destination in
                    Button(destination.title) { Task { await source.fork(tab.id, to: destination) } }
                }
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            }
    }

    @ViewBuilder private func page(_ route: WorkspaceTabsSource.WorkspaceRoute) -> some View {
        switch route {
        case .screens: ScreensPage(source: source)
        case .panes: PanesScreen(source: source)
        case .tabGroup(let group): TabGroupPage(source: source, groupID: group)
        }
    }
}
#endif
