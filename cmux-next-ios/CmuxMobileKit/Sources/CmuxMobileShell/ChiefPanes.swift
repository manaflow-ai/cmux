#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The developer switch `chief.panes` (``DevSwitch/chiefPanes``): how the Chief tab shows Chief's own
/// panes and tabs (``ChiefArea``), the Mac's Home workspace less its chat dock.
enum ChiefPanesStyle: String {
    case off, sheet, dock, map

    static let key = DevSwitch.chiefPanes.key
    static func named(_ name: String) -> ChiefPanesStyle { ChiefPanesStyle(rawValue: name) ?? .off }
}

/// A tab of Chief's area opened full screen over the Chief tab (or its tab grid, `tabID` nil).
struct ChiefPaneRoute: Hashable {
    var workspaceID: String
    var tabID: String?
}

/// What every style reads: Chief's area on the Mac whose Chief shows, and how a tab opens.
@MainActor
struct ChiefPanesContext {
    let shell: ShellModel

    /// The focused Mac's area (whose Chief the tab shows), never another Mac's; mock data, with no
    /// link and so no focus, shows the one area it has.
    var area: Workspace? {
        guard let live = shell.live else { return shell.store.chiefArea(macID: nil) }
        return live.focusedMacID.flatMap { shell.store.chiefArea(macID: $0) }
    }
    var panes: [ChiefArea.PaneTabs] { area.map(ChiefArea.panes) ?? [] }
    var tabCount: Int { panes.reduce(0) { $0 + $1.tabs.count } }

    /// Opens `tabID` (or the tab grid) over the Chief tab; the tab bar hides while it is up.
    func open(_ tabID: String?) {
        guard let area else { return }
        if let tabID { shell.store.requestOpen(tabID: tabID, in: area.id) }
        shell.chiefPath.append(ChiefPaneRoute(workspaceID: area.id, tabID: tabID))
    }

    /// The page a route opens: the Workspaces tab's own page, on Chief's area.
    func page(_ route: ChiefPaneRoute, splitDetail: WorkspaceSplitDetail? = nil) -> some View {
        WorkspaceScreen(store: shell.store, workspaceID: route.workspaceID, terminal: shell.terminalTabs, creator: shell.creator,
                        startsInGrid: route.tabID == nil && splitDetail == nil,
                        openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing,
                        splitDetail: splitDetail)
    }
}

/// The Chief tab with Chief's panes and tabs, in the style the switch picks. `chat` is today's
/// Chief stack (``ChiefScreen``): every style keeps it as it is and adds to it.
struct ChiefPanesContainer<Chat: View>: View {
    let shell: ShellModel
    @ViewBuilder let chat: (_ bar: ChiefPanesBarMode) -> Chat
    @AppStorage(ChiefPanesStyle.key) private var styleName = DevSwitch.chiefPanes.defaultValue
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    @State private var sheetShown = ChiefPanesContainer.startsOpen
    /// B and C on a wide display: whether the chat column shows beside Chief's area.
    @State private var chatShown = true

    private var style: ChiefPanesStyle { .named(styleName) }
    private var context: ChiefPanesContext { ChiefPanesContext(shell: shell) }

    var body: some View {
        content
            // DEBUG captures of B on a phone open Chief's tab grid once its area is listed.
            .task(id: context.area?.id) {
                guard Self.startsOpen, style == .dock, layoutClass != .wide, context.area != nil, shell.chiefPath.isEmpty else { return }
                context.open(nil)
            }
    }

    @ViewBuilder private var content: some View {
        switch (style, layoutClass) {
        case (.off, _):
            chat(.none)
        case (.dock, .wide):
            ChiefDockSplit(context: context, chatShown: $chatShown) { chat(.none) }
        case (.map, .wide):
            HStack(spacing: 0) {
                chat(.none)
                Divider().ignoresSafeArea()
                ChiefPaneMap(context: context, onOpen: { context.open($0) })
                    .frame(width: 360)
                    .background(theme.colors.bg.color.ignoresSafeArea())
            }
        case (.dock, _):
            // A phone: Chief's area in its tab grid, one tap away.
            chat(.button(count: context.tabCount) { context.open(nil) })
        case (.sheet, _), (.map, _):
            chat(.button(count: context.tabCount) { sheetShown = true })
                .sheet(isPresented: $sheetShown) {
                    Group {
                        if style == .sheet {
                            ChiefTabsSheet(context: context) { tab in
                                sheetShown = false
                                context.open(tab)
                            }
                        } else {
                            NavigationStack {
                                ChiefPaneMap(context: context) { tab in
                                    sheetShown = false
                                    context.open(tab)
                                }
                                .navigationTitle("Chief's Panes")
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheetShown = false } } }
                            }
                        }
                    }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
        }
    }

    /// DEBUG captures open the sheet at launch (`-cmux-mobile-chief-panes-open`).
    private static var startsOpen: Bool {
        #if DEBUG
        CommandLine.arguments.contains("-cmux-mobile-chief-panes-open")
        #else
        false
        #endif
    }
}

/// What the Chief root's bar adds for Chief's panes: nothing, or a button with the tab count.
enum ChiefPanesBarMode {
    case none
    case button(count: Int, action: () -> Void)
}

/// The Chief root's bar button (styles A, C on a phone; B on a phone): Chief's panes' glyph and
/// how many tabs Chief has open on the Mac.
struct ChiefPanesBarButton: ToolbarContent {
    let mode: ChiefPanesBarMode

    var body: some ToolbarContent {
        if case let .button(count, action) = mode {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: action) {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.split.2x1")
                        if count > 0 { Text("\(count)").font(.subheadline.weight(.semibold)).monospacedDigit() }
                    }
                    .padding(.horizontal, count > 0 ? 4 : 0)
                }
                .accessibilityLabel(count == 1 ? "Chief's tabs, 1 tab" : "Chief's tabs, \(count) tabs")
                .accessibilityIdentifier("chief.panes")
            }
        }
    }
}

/// Nothing in Chief's area yet.
struct ChiefPanesEmpty: View {
    var body: some View {
        ContentUnavailableView {
            Label("No Tabs Yet", systemImage: "rectangle.split.2x1")
        } description: {
            Text("When Chief opens a terminal, a browser page or a split on your Mac, it shows here.")
        }
        .accessibilityIdentifier("chief.panes.empty")
    }
}

/// A tab's glyph, as the Panes page draws it.
func chiefTabSymbol(_ tab: WorkspaceTab) -> String {
    switch tab.kind {
    case .terminal: "terminal"
    case .browser: "globe"
    case .agent: "bubble.left.and.text.bubble.right"
    case .simulator: "iphone"
    }
}

// MARK: A · Tabs sheet

/// A: Chief's tabs pane by pane, as the Mac's Home lays them out; a tab opens full screen.
struct ChiefTabsSheet: View {
    let context: ChiefPanesContext
    let onOpen: (String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let panes = context.panes
        NavigationStack {
            Group {
                if panes.isEmpty {
                    ChiefPanesEmpty()
                } else {
                    List {
                        ForEach(panes) { pane in
                            Section {
                                ForEach(pane.tabs) { tab in
                                    Button { onOpen(tab.id) } label: { row(tab, active: tab.id == pane.pane.activeTabID) }
                                        .accessibilityIdentifier("chief.panes.tab.\(tab.id)")
                                }
                            } header: {
                                HStack(spacing: 6) {
                                    Text(pane.title)
                                    if pane.pane.isFocused { Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel("Focused") }
                                    Spacer()
                                    Text(pane.tabs.count == 1 ? "1 tab" : "\(pane.tabs.count) tabs")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chief's Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !panes.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("All Tabs", systemImage: "square.grid.2x2") { onOpen(nil) }
                            .accessibilityIdentifier("chief.panes.grid")
                    }
                }
            }
        }
    }

    private func row(_ tab: WorkspaceTab, active: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: chiefTabSymbol(tab))
                .frame(width: 28, height: 28)
                .foregroundStyle(.secondary)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(tab.title).lineLimit(1).foregroundStyle(theme.colors.label)
                if let detail = tab.url?.host() ?? tab.subtitle {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if active {
                Text("On Mac").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
        .contentShape(.rect)
    }
}
#endif
