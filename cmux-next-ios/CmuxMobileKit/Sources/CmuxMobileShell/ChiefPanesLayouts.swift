#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI

private let theme = CmuxMobileTheme.standard

// MARK: B · Dock split

/// B on a wide display (iPhone Duo's inner one): the Mac's Home as the Mac draws it, the Chief
/// conversation in a column on the left (the Mac's pinned chat dock) and Chief's area beside it,
/// live, in the Workspaces tab's page. The page's leading button hides and shows the chat.
struct ChiefDockSplit<Chat: View>: View {
    let context: ChiefPanesContext
    @Binding var chatShown: Bool
    @ViewBuilder let chat: () -> Chat

    var body: some View {
        GeometryReader { proxy in
            // The Mac's dock takes about a third of its window; a conversation needs at least 360 pt.
            let width = min(max(proxy.size.width * 0.38, 360), 460)
            HStack(spacing: 0) {
                if chatShown {
                    chat()
                        .frame(width: width)
                        .transition(.move(edge: .leading))
                    Divider().ignoresSafeArea()
                }
                area
                    .frame(maxWidth: .infinity)
            }
            .animation(theme.motion.smooth.animation.unlessReduceMotion, value: chatShown)
        }
    }

    @ViewBuilder private var area: some View {
        if let area = context.area, context.tabCount > 0 {
            NavigationStack {
                context.page(ChiefPaneRoute(workspaceID: area.id, tabID: nil),
                             splitDetail: WorkspaceSplitDetail(listShown: $chatShown, close: {}))
            }
            .id(area.id)
        } else {
            ChiefPanesEmpty()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.bg.color.ignoresSafeArea())
        }
    }
}

// MARK: C · Pane map

/// C: Chief's splits drawn as the Mac lays them out (each pane at its share of the Mac's window,
/// the chat dock left out), each pane listing its tabs, the one the Mac shows marked. A tab opens
/// full screen. A sheet on a phone, a column beside the chat on a wide display.
struct ChiefPaneMap: View {
    let context: ChiefPanesContext
    let onOpen: (String?) -> Void

    var body: some View {
        let panes = context.panes
        if panes.isEmpty {
            ChiefPanesEmpty()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(panes.count == 1 ? "1 pane" : "\(panes.count) panes")
                    Text("·")
                    Text(context.tabCount == 1 ? "1 tab" : "\(context.tabCount) tabs")
                    Spacer()
                    Button("All Tabs", systemImage: "square.grid.2x2") { onOpen(nil) }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("chief.panes.grid")
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                GeometryReader { proxy in
                    let size = proxy.size
                    let frames = context.area.flatMap { ChiefArea.frames($0, in: size) } ?? [:]
                    if frames.isEmpty {
                        VStack(spacing: 8) { ForEach(panes) { cell($0) } }
                    } else {
                        ZStack(alignment: .topLeading) {
                            ForEach(panes) { pane in
                                if let frame = frames[pane.id] {
                                    cell(pane)
                                        .frame(width: max(frame.width - 6, 0), height: max(frame.height - 6, 0))
                                        .offset(x: frame.minX + 3, y: frame.minY + 3)
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
            .accessibilityIdentifier("chief.panes.map")
        }
    }

    private func cell(_ pane: ChiefArea.PaneTabs) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if pane.pane.isFocused { Circle().fill(.tint).frame(width: 6, height: 6) }
                Text(pane.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("\(pane.tabs.count)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(pane.tabs) { tab in
                        let active = tab.id == pane.pane.activeTabID
                        Button { onOpen(tab.id) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: chiefTabSymbol(tab)).font(.caption).frame(width: 16)
                                Text(tab.title).font(.footnote).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 7).padding(.vertical, 5)
                            .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(theme.colors.label))
                            .background(active ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.6)),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chief.panes.tab.\(tab.id)")
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(pane.pane.isFocused ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.separator), lineWidth: 1)
        }
    }
}
#endif
