import Foundation
#if os(iOS)
import CmuxSpinner
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileScreenSharing
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

extension TabsKitTheme {
    /// TabsKit on mobile tokens: true-black pages, a neutral grid wallpaper,
    /// and a neutral accent. Done keeps TabsKit's white checkmark, so the
    /// accent is a near-black in light mode and a mid gray in dark mode
    /// (the mobile white accent would hide the glyph).
    public static var mobile: TabsKitTheme {
        var tabs = TabsKitTheme()
        tabs.colors.label = theme.colors.label.color
        tabs.colors.secondaryLabel = theme.colors.label2.color
        tabs.colors.pageBackground = theme.colors.bg.color
        tabs.colors.overviewTop = TabsKitTheme.Colors.pair(0xF2F2F7, 0x1C1C1E)
        tabs.colors.overviewBottom = TabsKitTheme.Colors.pair(0xE5E5EA, 0x000000)
        tabs.colors.accent = TabsKitTheme.Colors.pair(0x1C1C1E, 0x636366)
        // The bar under the status bar (Leo 2026-11-23: "we keep the "safari" esque thing. but we
        // move it to the top"): the bottom is the composer's, and Back stays one tap away with
        // the keyboard up.
        tabs.metrics.barEdge = .top
        #if DEBUG
        // Gallery variants of the top bar's placement (TopBarGalleryUITests); the shipped one is `grid`.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-cmux-mobile-topbar-variant"), args.indices.contains(i + 1) {
            switch args[i + 1] {
            case "edge": tabs.metrics.topBarGap = 0; tabs.metrics.topSideInset = 12
            case "airy": tabs.metrics.topBarGap = 10; tabs.metrics.topSideInset = 24
            case "safari": tabs.metrics.topBarGap = 2; tabs.metrics.topSideInset = tabs.metrics.sideInset
            default: break
            }
        }
        #endif
        return tabs
    }
}

/// A workspace page shown as the detail of the Workspaces split view, the list in a sidebar
/// beside it as on the Mac (a regular-width window: iPhone Duo's inner display). Its Back is the
/// sidebar toggle there, and it closes into an empty detail rather than popping.
public struct WorkspaceSplitDetail {
    /// Whether the list column shows; Back flips it.
    public var listShown: Binding<Bool>
    /// The page went away (its workspace closed, or lost its last tab): nothing is selected.
    public var close: @MainActor () -> Void

    public init(listShown: Binding<Bool>, close: @escaping @MainActor () -> Void) {
        self.listShown = listShown
        self.close = close
    }

    /// The sidebar toggle's symbol: the Mac's, mirrored for right-to-left.
    static let toggleSymbol = "sidebar.leading"
    var toggleLabel: String { listShown.wrappedValue ? "Hide Workspaces" : "Show Workspaces" }
}

/// A workspace: its tabs in the Safari-style TabsKit chrome, opened where
/// `AppStore.openingTab` says (the tab left on screen when it was open before in this
/// launch, else its layout's top-left pane's). Pushed full screen from the Workspaces
/// list with the navigation bar hidden and, by the shell, the root tab bar (SPEC 3.1: full
/// screen surfaces own the bottom edge). Ways back to the list: the top
/// toolbar's back chevron (a tab without page history), the system edge
/// swipe, the grid's leading back circle, and "All Workspaces" in the page menu.
public struct WorkspaceScreen: View {
    /// The source is built once per screen, on its first body. `init` runs
    /// on every update of the navigation destination that makes this
    /// screen, so it only keeps what it needs to build the source.
    @State private var holder = SourceHolder()
    private let makeSource: @MainActor () -> WorkspaceTabsSource
    @State private var showsGrid: Bool
    /// The host bar's grid More asked for Close All Tabs (`TabsView`'s isRequestingCloseAll).
    @State private var requestsCloseAll = false
    @State private var renameText = ""
    @State private var renameID: String?
    @State private var renamePlaceholder = "Name"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// Developer switch `devswitch.shell.toolbarPlacement`: one toolbar at the top, or the bottom thumb row.
    @AppStorage(CmuxMobilePreferences.Key.toolbarPlacement) private var toolbarPlacementName = CmuxMobilePreferences.defaultToolbarPlacement
    private var toolbarPlacement: WorkspaceToolbarPlacement { .named(toolbarPlacementName) }
    /// Settings › Horizontal tabs: the top bar's paged strip of the workspace's tabs, pane by pane.
    @AppStorage(CmuxMobilePreferences.Key.horizontalTabs) private var horizontalTabs = CmuxMobilePreferences.defaultHorizontalTabs
    /// Developer switch `devswitch.tabs.quickSlide`: the strip's quick slide prototype.
    @AppStorage(CmuxMobilePreferences.Key.quickSlide) private var quickSlide = CmuxMobilePreferences.defaultQuickSlide
    /// Developer switch `devswitch.tabs.quickSlideLanding`: how the dock's card becomes the page.
    @AppStorage(CmuxMobilePreferences.Key.quickSlideLanding) private var quickSlideLanding = CmuxMobilePreferences.defaultQuickSlideLanding
    #if DEBUG
    private let director = WorkspaceDemoDirector.shared
    #endif

    /// Shows another workspace in this one's place (the Chats list's Open in New Workspace).
    private let openWorkspace: (@MainActor (Workspace) -> Void)?
    /// Set when the page is a split view's detail, the list beside it; nil when pushed.
    private let splitDetail: WorkspaceSplitDetail?
    /// Chief's own workspace (`WorkspaceChiefTab`): the screen opens on Chief and zooms out to the
    /// grid at once, as a workspace's tab button does; the grid closing on Chief hands back to it.
    private let zoomsOutOfChief: Bool
    @State private var zoomedOutOfChief = false

    public init(store: AppStore, workspaceID: String, terminal: any TerminalTabContent = PlaceholderTerminalTabContent(),
                creator: WorkspaceCreator? = nil, startsInGrid: Bool = false,
                openWorkspace: (@MainActor (Workspace) -> Void)? = nil, screenSharing: ScreenSharingService? = nil,
                splitDetail: WorkspaceSplitDetail? = nil, warmUp: Bool = false, chiefTab: WorkspaceChiefTab? = nil) {
        makeSource = {
            // `warmUp` (`WorkspaceOpenWarm.screen`, built off screen and never shown): chats of
            // its own, in no shared directory, and no usage counted for it.
            let source = WorkspaceTabsSource(store: store, workspaceID: workspaceID, terminal: terminal,
                                             sessions: warmUp ? AgentSessionDirectory() : .shared, creator: creator)
            source.isWarmUp = warmUp
            source.offersScreenSharing = screenSharing != nil
            source.screenSharing = screenSharing
            if let chiefTab {
                // Chief's own workspace: Chief is its first tab and the one on screen, so the zoom out
                // starts from the Chief screen (`zoomsOutOfChief`).
                source.chiefTab = chiefTab
                source.selectedTabID = WorkspaceChiefTab.id
                source.refreshTabs(preparingCards: false)
            }
            return source
        }
        _showsGrid = State(initialValue: startsInGrid)
        zoomsOutOfChief = chiefTab != nil
        self.openWorkspace = openWorkspace
        self.screenSharing = screenSharing
        self.splitDetail = splitDetail
    }

    /// The account's Screen Sharing (nil signed out): + › Screen Sharing shows this Mac's screen.
    private let screenSharing: ScreenSharingService?

    private var source: WorkspaceTabsSource { holder.source(makeSource) }

    private var tabsTheme: TabsKitTheme {
        var theme = TabsKitTheme.mobile
        theme.metrics.controlsEdge = toolbarPlacement.controlsEdge
        theme.metrics.toolbarStyle = horizontalTabs ? .pagedTabs : .address
        theme.metrics.quickSlide = TabsKitQuickSlide(rawValue: quickSlide) ?? .off
        theme.metrics.quickSlideLanding = TabsKitQuickSlideLanding(rawValue: quickSlideLanding) ?? .snapshot
        if let splitDetail {
            theme.metrics.exitSymbol = WorkspaceSplitDetail.toggleSymbol
            theme.metrics.exitLabel = splitDetail.toggleLabel
            theme.metrics.exitHint = ""
            // The list, on its own opaque ground, covers the page's leading inset while it shows:
            // the zoom and the dock's landing run from the page past it.
            theme.metrics.leadingInsetCovered = splitDetail.listShown.wrappedValue
        }
        // A swipe on the page pages between tabs, never from the back swipe's strip (`WorkspaceBackSwipe`).
        theme.metrics.pageSwipeEdge = EdgeBackSwipe.stripWidth
        theme.metrics.hostBar = hostBar
        return theme
    }

    /// A pushed page's Back and Tabs are the navigation bar's own items (`TabsKitTheme.Metrics.hostBar`),
    /// so a push or pop morphs the list's bar into the page's and back, as Mail's and Conductor's do
    /// (Aziz, 2026-12-06). A split view's detail (iPhone Duo's inner display) has the same bar on iOS 27,
    /// with the sidebar toggle where Back is: its items line up with the list's bar and, in landscape,
    /// join the tab bar's side strip, as Safari's do. Before iOS 27 the detail keeps the kit's own row.
    private var hostBar: Bool { Self.usesHostBar(splitDetail: splitDetail != nil) }

    static func usesHostBar(splitDetail: Bool) -> Bool {
        guard splitDetail else { return true }
        if #available(iOS 27.0, *) { return true }
        return false
    }

    public var body: some View {
        TabsView(source: source, isShowingOverview: $showsGrid, isRequestingCloseAll: $requestsCloseAll)
            .modifier(RestingBottomBar())
            .tabsKitTheme(tabsTheme)
            .overlay(alignment: .top) {
                // Select Tabs puts its Close | More where Back is.
                if showsGrid, !source.isSelectingTabs, !hostBar {
                    WorkspaceGridHeader(source: source, splitDetail: splitDetail)
                        .transition(.opacity.animation(.easeOut(duration: 0.2).unlessReduceMotion))
                }
            }
            // The workspace's own toast (TabsKit's is never fed: it covers the title and
            // Back), placed by `ToastPlacement`: on a page at the top, under the status bar,
            // where a page has no controls and the keyboard never reaches; in the grid just
            // above its bottom controls.
            // The open page's own notice (`WorkspacePageNotice`): a terminal's or a chat's connection
            // line, a send that did not go; under the page's top bar, never in its dock.
            .overlay(alignment: .top) {
                if !showsGrid { WorkspacePageNotice(source: source) }
            }
            .overlay { toast }
            // The Mac created the tab (+ in the grid or the page menu): open it.
            .onChange(of: source.openedTab) { _, id in
                guard id != nil else { return }
                source.openedTab = nil
                if showsGrid { showsGrid = false }
            }
            // Chief's own workspace: zoom out of the Chief tab once the screen is up. The grid closing
            // on Chief's card hands back to the live Chief screen once the zoom has settled on it
            // (`WorkspaceTabsSource.overviewVisibilityChanged`).
            .task {
                guard zoomsOutOfChief, !zoomedOutOfChief else { return }
                zoomedOutOfChief = true
                await Task.yield()
                showsGrid = true
            }

            .background(theme.colors.bg.color.ignoresSafeArea())
            .navigationBarOwned(hostBar ? .visible : .hidden)
            .modifier(WorkspaceHostBar(source: source, shown: hostBar, splitDetail: splitDetail, showsGrid: $showsGrid, requestsCloseAll: $requestsCloseAll))
            // The back swipe: from the leading edge only, ahead of the page's own drags there.
            .background(WorkspaceBackSwipe())
            // Search Agent Chats, Screens, Panes and a tab group's pages, and Fork Conversation…'s destinations.
            .modifier(WorkspacePages(source: source))
            // The command palette's overlay styles and their ways in (Command Palette Style).
            .modifier(PaletteStyleHost(source: source))
            .onAppear {
                if let splitDetail {
                    source.exit = splitDetail.close
                    let listShown = splitDetail.listShown
                    source.listBeside = { request in
                        withAnimation(theme.motion.snappy.animation.unlessReduceMotion) {
                            listShown.wrappedValue = request == .show || !listShown.wrappedValue
                        }
                    }
                } else {
                    // The action, not `self`: the source keeps `exit`, and a closure holding this
                    // screen holds its `holder`, which holds the source: the closed page's
                    // source, its tabs and their views were never freed.
                    let dismiss = dismiss
                    source.exit = { dismiss() }
                    source.listBeside = nil
                }
                source.openWorkspace = openWorkspace
                source.opened()
                #if DEBUG
                if CommandLine.arguments.contains("-cmux-mobile-toast-demo") { source.showDemoToast() }
                #endif
            }
            // The grid's view stays "visible" in the background: its refresh stops here.
            // Inactive (Control Center, the app switcher's first moment) still shows it.
            .onChange(of: scenePhase) { _, phase in source.sceneActiveChanged(phase != .background) }
            .onDisappear { source.screenDisappeared() }
            #if DEBUG
            .onChange(of: director.serial) { run(director.command) }
            #endif
            // The page is one container element that holds its own identifier: on the bare
            // content the identifier went to every element inside, and the agent tab's
            // composer field read `workspace.<id>` instead of `chat.composer.field`.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.\(source.workspaceID)")
            // New Agent Chat With…: the Mac's agents and models.
            .sheet(isPresented: Binding(get: { source.choosingAgent }, set: { source.choosingAgent = $0 })) {
                AgentChooser(load: { [source] in try await source.agentCatalog() },
                             start: { [source] start in source.startAgentChat(start) })
                    .presentationDetents([.medium, .large])
            }
            // + › Screen Sharing: the account's Macs; this workspace's Mac connects at once.
            .sheet(isPresented: Binding(get: { source.showingScreenSharing }, set: { source.showingScreenSharing = $0 })) {
                if let screenSharing {
                    NavigationStack {
                        ScreenSharingPage(service: screenSharing, connectTo: source.macName)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") { source.showingScreenSharing = false }
                                        .accessibilityIdentifier("screenSharing.done")
                                }
                                // Screen Sharing as a tab of this workspace (user 2026-11-05).
                                ToolbarItem(placement: .primaryAction) {
                                    Button("Open as Tab", systemImage: "plus.rectangle.on.rectangle") { source.openScreenSharingTab() }
                                        .labelStyle(.titleOnly)
                                        .accessibilityIdentifier("screenSharing.openAsTab")
                                }
                            }
                    }
                }
            }
            // Screen Sharing turned on or off while this workspace shows (its DEV switch, sign-out):
            // + and the tab follow, and a hidden tab on screen falls back to the opening tab.
            .onChange(of: screenSharing.map(ObjectIdentifier.init)) { _, _ in
                source.screenSharing = screenSharing
                source.offersScreenSharing = screenSharing != nil
            }
            // Rename Tab… (page and card menus), as the Mac's.
            .onChange(of: source.renamingTab?.id) { _, id in
                guard let id else { return }
                renameID = id
                // Typing replaces the name, as the Mac's inline rename starts with it
                // selected; the current name is the field's placeholder.
                renamePlaceholder = source.renamingTab?.title ?? "Name"
                renameText = ""
            }
            .alert("Rename Tab", isPresented: Binding(
                get: { source.renamingTab != nil },
                set: { shown in if !shown { source.renamingTab = nil } }
            )) {
                TextField(renamePlaceholder, text: $renameText)
                    // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let id = renameID { Task { await source.rename(id, to: renameText) } }
                }
                    .keyboardShortcut(.defaultAction)
            }
            .modifier(TabMoveAndGroupSheets(source: source))
            // Closing a tab with a running program asks first (Codex QA F9).
            // While a page is pushed (Screens, Panes, a tab group), its own copy of this question shows (this screen is under it).
            .alert(source.pendingClose?.title ?? "", isPresented: Binding(
                get: { source.pendingClose != nil && source.route == nil },
                set: { shown in if !shown { source.resolvePendingClose(false) } }
            )) {
                // The Mac's close question's button ("Close").
                Button("Close", role: .destructive) { source.resolvePendingClose(true) }
                Button("Cancel", role: .cancel) { source.resolvePendingClose(false) }
            } message: {
                Text(source.pendingClose?.message ?? "")
            }
    }

    private var toast: some View {
        let placement = ToastPlacement(screen: showsGrid ? .grid : .page)
        return ZStack(alignment: showsGrid ? .bottom : .top) { workspaceToast(placement) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: showsGrid ? .bottom : .top)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: source.toastText)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: source.closeNotice)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: source.pendingTabTitle)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: showsGrid)
    }

    @ViewBuilder
    private func workspaceToast(_ placement: ToastPlacement) -> some View {
        if showsGrid, let notice = source.closeNoticePage {
            // What closed on the Mac under the grid (+ClosedUnderYou); on a page it is the page's
            // top toast (`WorkspacePageNotice`).
            ConnectionToast(notice)
                .padding(.bottom, placement.inset)
                .transition(.opacity.combined(with: .offset(y: 12)))
        } else if let title = source.pendingTabTitle {
            // A tab on its way: the grid keeps its cards until the Mac lists it.
            HStack(spacing: 8) {
                CmuxSpinner().controlSize(.small)
                Text(Self.openingText(title))
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label.color)
            .padding(.horizontal, 16)
            .frame(minHeight: 40)
            .glassEffect(.regular, in: .capsule)
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            .padding(showsGrid ? .bottom : .top, placement.inset)
            .transition(.opacity)
        } else if let text = source.toastText {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ToastSymbolImage(source.toastSymbol)
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label.color)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .accessibilityElement(children: .combine)
            .cmuxMobileDismissibleToast(entry: placement.entry, announcement: text) {
                withAnimation(theme.motion.snappy.animation.unlessReduceMotion) { source.clearNotice() }
            }
            .padding(.horizontal, 20)
            .padding(showsGrid ? .bottom : .top, placement.inset)
            .transition(.opacity.combined(with: .offset(y: showsGrid ? 12 : -12)))
            .id(text)
        }
    }

    /// "Opening a Claude chat…" for "New Claude Chat".
    static func openingText(_ optionTitle: String) -> String {
        var name = optionTitle
        if name.hasPrefix("New ") { name.removeFirst(4) }
        if name.hasSuffix("…") { name.removeLast() }
        if name.hasPrefix("Agent Chat") { return "Opening an agent chat…" }
        if name == "Duplicate Tab" { return "Opening a copy…" }
        return name.hasSuffix(" Chat") ? "Opening a \(name.dropLast(5)) chat…" : "Opening a \(name.lowercased())…"
    }

    #if DEBUG
    private func run(_ command: WorkspaceDemoDirector.Command?) {
        switch command {
        case .showGrid(let shown): showsGrid = shown
        case .activate(let id):
            source.activate(id)
            if showsGrid { showsGrid = false }
        case .newTab(let option):
            if let option = source.newTabOptions.first(where: { $0.id == option }) {
                Task { _ = await source.createTab(option) }
            }
        case .close(let id): Task { _ = await source.close(id) }
        case .exit: source.exit()
        case .palette(let shown): source.palette = shown ? .actions : nil
        case .agentChooser(let shown): source.choosingAgent = shown
        case .agentChats(let shown): source.showsAgentChats = shown
        case .chatFace(let id, let chat): source.swapTerminalChat(id, to: chat ? .chat : .terminal)
        case .rename(let id, let shown): source.renamingTab = shown ? source.workspaceTab(id) : nil
        case .screenSharing(let shown): source.showingScreenSharing = shown
        case .screenSharingTab: source.openScreenSharingTab()
        case nil: break
        }
    }
    #endif
}

#if DEBUG
/// DEBUG choreography for recordings: commands the open workspace runs
/// through the same paths as its controls.
@MainActor
@Observable
public final class WorkspaceDemoDirector {
    public static let shared = WorkspaceDemoDirector()

    public enum Command: Hashable, Sendable {
        case showGrid(Bool)
        case activate(String)
        case newTab(String)
        case close(String)
        case exit
        /// The command palette's sheet, open or closed.
        case palette(Bool)
        /// New Agent Chat With…'s sheet, open or closed.
        case agentChooser(Bool)
        /// The Chats list pushed over the workspace, or popped.
        case agentChats(Bool)
        /// A Claude Code or Codex terminal tab's chat face (true) or terminal face.
        case chatFace(String, Bool)
        /// A tab's Rename sheet, open or closed.
        case rename(String, Bool)
        /// The Screen Sharing sheet, open or closed.
        case screenSharing(Bool)
        /// The Screen Sharing tab (the sheet's Open as Tab).
        case screenSharingTab
    }

    public private(set) var command: Command?
    public private(set) var serial = 0

    public init() {}

    public func post(_ command: Command) {
        self.command = command
        serial &+= 1
    }
}
#endif

/// A pushed workspace's navigation bar (`WorkspaceScreen.hostBar`): the system Back, which UIKit
/// morphs out of the Workspaces list's leading item and back into it, and Tabs on the trailing side,
/// out of the list's filter and New Workspace. On the page the kit's strip sits between them in the
/// bar's row, so the bar shows no title; in the grid the bar's title is the workspace and its subtitle
/// the Mac and tab count (the old grid header's two lines), and Select Tabs' Close | More take Back's place.
struct WorkspaceHostBar: ViewModifier {
    let source: WorkspaceTabsSource
    let shown: Bool
    /// Beside the list (iPhone Duo's inner display): no Back, the sidebar toggle in its place.
    var splitDetail: WorkspaceSplitDetail? = nil
    @Binding var showsGrid: Bool
    @Binding var requestsCloseAll: Bool

    func body(content: Content) -> some View {
        #if DEBUG
        let _ = WorkspacePageProbe.note("ws.hostbar.body")
        #endif
        if shown {
            content
                // On the page the bar shows no title at all: the strip is in its place, and a title (or
                // a principal item) in the bar's middle is a control of the bar that took the strip's
                // touches. The grid shows the workspace and its Mac line there. The title still names
                // the page for VoiceOver and the back menu.
                .navigationTitle(source.titledWorkspace?.title ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(removing: showsGrid ? nil : .title)
                // The strip, and the grid's More, sit in the bar's row: the bar keeps only its own
                // controls' touches while this page is on top (`NavigationBarPassThrough`).
                .background(NavigationBarPassThroughMarker())
                .navigationBarBackButtonHidden(showsGrid && source.isSelectingTabs)
                .toolbar {
                    // The split's detail is its stack's root, so it has no Back: the list's toggle
                    // takes Back's place, on the page and in the grid, as Safari's sidebar button does.
                    if let splitDetail, !(showsGrid && source.isSelectingTabs) {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                source.leaveForList(.toggle)
                            } label: {
                                Label(splitDetail.toggleLabel, systemImage: WorkspaceSplitDetail.toggleSymbol)
                            }
                            .accessibilityIdentifier("workspace.sidebarToggle")
                        }
                    }
                    if showsGrid {
                        ToolbarItem(placement: .principal) {
                            WorkspaceGridTitle(source: source, shown: true)
                        }
                        .sharedBackgroundVisibility(.hidden)
                        // The grid's More is the bar's own item, so a pop from the grid morphs it into
                        // the list's filter and compose, as Back morphs into its sidebar button (Aziz,
                        // 2026-12-08). Select Tabs draws its own Close | More and Done.
                        if !source.isSelectingTabs {
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    Button("Close All Tabs", systemImage: "xmark", role: .destructive) { requestsCloseAll = true }
                                } label: {
                                    Label("More", systemImage: "ellipsis")
                                }
                                .accessibilityIdentifier("tabs.overview.more")
                            }
                        }
                    } else {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                // The page's field gives up the keyboard before the zoom turns the
                                // page's touches off: dropped by UIKit then instead, a web page's
                                // field took its keyboard down but left WebKit's form bar (up, down,
                                // Done) over the grid, on Done. The kit's own Tabs button ran first
                                // in the same turn; this one opens the grid through the binding.
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                showsGrid = true
                            } label: {
                                Label("Tabs", systemImage: "square.on.square")
                            }
                            .accessibilityIdentifier("workspace.tabs")
                        }
                    }
                }
        } else {
            content
        }
    }
}

/// The grid's title in a host bar: the workspace, and under it the Mac and tab count. It fades with
/// the grid (the strip it replaces fades the other way) and takes no touch, so on the page the strip
/// under it keeps every tap.
struct WorkspaceGridTitle: View {
    let source: WorkspaceTabsSource
    let shown: Bool

    var body: some View {
        VStack(spacing: 1) {
            Text(source.titledWorkspace?.title ?? "").font(.headline)
                .accessibilityIdentifier("workspace.grid.title")
            Text(WorkspaceGridHeader.macLine(source)).font(.footnote).foregroundStyle(theme.colors.label2.color)
        }
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .opacity(shown ? 1 : 0)
        .animation(.easeOut(duration: shown ? 0.25 : 0.12).delay(shown ? 0.1 : 0).unlessReduceMotion, value: shown)
        .allowsHitTesting(false)
        .accessibilityHidden(!shown)
    }
}

/// Keeps a screen's source across updates of the view that makes it. Plain
/// (not observable): building the source here is never a change to observe.
@MainActor
final class SourceHolder {
    private var built: WorkspaceTabsSource?

    func source(_ make: () -> WorkspaceTabsSource) -> WorkspaceTabsSource {
        if let built { return built }
        let source = make()
        built = source
        return source
    }
}

/// The grid's top row: back to the workspace list, and which workspace this
/// is (TabsKit draws More on the trailing side at the same height). Its own
/// view, so the workspace's title and tab count it reads re-run only this row
/// on a Mac publish, not the workspace screen and the tabs under it.
struct WorkspaceGridHeader: View {
    let source: WorkspaceTabsSource
    /// In a split view's detail, Back is the sidebar toggle (``WorkspaceSplitDetail``).
    var splitDetail: WorkspaceSplitDetail? = nil
    /// TabsKit's top-control metrics, so Back matches More and the bottom bar.
    private let metrics = TabsKitTheme.mobile.metrics
    /// Back's leading edge in the window: past the iPad window controls' corner as the page's
    /// Back is (`TabsKitTheme.Metrics.topLeading`), so it stays in one place on page and grid.
    @State private var backX: CGFloat = TabsKitTheme.mobile.metrics.topSideInset
    /// UIKit's room for that corner (`onLeadingCornerRoomChange`); nil until read.
    @State private var cornerRoom: CGFloat?

    var body: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(source.workspace?.title ?? "").font(.headline)
                    // UI tests wait on it to know the grid is up (ToolbarPlacement, TopScrollEdge, GridBottomBar).
                    .accessibilityIdentifier("workspace.grid.title")
                Text(macLine).font(.footnote).foregroundStyle(theme.colors.label2.color)
            }
            .lineLimit(1)
            // A navigation title's size: past xLarge the title would outgrow the 48 pt control row
            // and push Back off the row More sits on (VoiceOver still reads it whole).
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .frame(maxWidth: 220)
            HStack {
                Button {
                    source.leaveForList(.toggle)
                } label: {
                    Image(systemName: splitDetail == nil ? "chevron.left" : WorkspaceSplitDetail.toggleSymbol)
                        .font(.system(size: metrics.toolbarGlyph, weight: .medium))
                        .foregroundStyle(theme.colors.label.color)
                        .frame(width: metrics.overviewTopControl, height: metrics.overviewTopControl)
                        .contentShape(.circle)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(splitDetail?.toggleLabel ?? "Workspaces")
                Spacer()
            }
            .padding(.leading, backX - metrics.topSideInset)
        }
        // One control row tall, like TabsKit's top row, so Back stays level with its trailing controls.
        .frame(height: metrics.overviewTopControl)
        .padding(.horizontal, metrics.topSideInset)
        .padding(.top, 4)
        .background {
            // Up to the window's top edge, so the corner is the window's and the row's top is
            // the reader's height less the row.
            GeometryReader { window in
                let corner = metrics.cornerToClear(window.containerCornerInsets.topLeading, room: cornerRoom)
                Color.clear
                    .onChange(of: metrics.topLeading(rowY: window.size.height - metrics.overviewTopControl, corner: corner),
                              initial: true) { _, x in
                        backX = x
                    }
                    .onLeadingCornerRoomChange { cornerRoom = $0 }
            }
            .ignoresSafeArea()
        }
    }

    private var macLine: String { Self.macLine(source) }

    /// "MacBook Pro · 3 tabs": the grid's second line (and a host bar's subtitle).
    static func macLine(_ source: WorkspaceTabsSource) -> String {
        guard let workspace = source.workspace else { return "" }
        let mac = source.store.teams.flatMap(\.macs).first { $0.id == workspace.macID }?.name ?? ""
        let count = workspace.tabs.count
        return "\(mac) · \(count == 1 ? "1 tab" : "\(count) tabs")"
    }
}

extension WorkspaceTabsSource {
    /// `devswitch.workspaces.pageReads` at `listed` (read once a launch; a DEBUG launch forces it with
    /// `CMUX_MOBILE_REST_FIX=page` or `all`).
    static let readsListed = RestFix.on(.workspacesPageReads, "listed", forced: "page")

    /// The workspace a bar or header names. `workspace` looks it up among the store's workspaces,
    /// so a body that reads it re-runs on every row any Mac changes: the bar over an open page was
    /// evaluated again, with its title and toolbar items, each time a Mac said anything (a chat at
    /// rest on a real phone: a pass of the tabs screen every 5 s, 12 to 20 ms each, 2026-12-11).
    /// At `listed` it is the workspace as the tabs screen lists it, which changes only with this
    /// workspace's own title, Mac, folder, branch or screens (`listedWorkspace`).
    var titledWorkspace: Workspace? { Self.readsListed ? listedWorkspace : workspace }
}

/// `devswitch.tabs.pageInsets` `placed`: tells the tabs kit the root tab bar under it is on its way out
/// (`cmuxRootTabBarHidden`, false unless the switch is on), so its pages rest on the window's own bottom.
/// Outside `#if DEBUG`: the screen's body uses it in every configuration.
private struct RestingBottomBar: ViewModifier {
    @Environment(\.cmuxRootTabBarHidden) private var hidden

    func body(content: Content) -> some View {
        content.tabsKitBottomBarLeaves(hidden)
    }
}

#if DEBUG
/// The rest bench hears the tabs screen's body passes through the list probe's counts.
public enum WorkspacePageProbe {
    @MainActor public static func install() {
        TabsKitBodyProbe.onBody = { note("tabs.body.\($0)") }
        TabsKitBodyProbe.onInputs = { ChatOpenTrace.note($0) }
    }

    /// The tabs an open workspace shows changed: which tab (the one on screen or another) and which
    /// of its fields, by name only, as an event on the performance dashboard's timeline. A phone's
    /// samples then say what the Mac changed in the second the tabs screen ran its bodies.
    @MainActor static func changed(from old: [TabsKitTab], to new: [TabsKitTab], active: String?) {
        var parts: [String] = []
        if old.map(\.id) != new.map(\.id) { parts.append("list \(old.count)>\(new.count)") }
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for tab in new {
            guard let was = before[tab.id], was != tab else { continue }
            var fields: [String] = []
            if was.title != tab.title { fields.append("title") }
            if was.subtitle != tab.subtitle { fields.append("subtitle") }
            if was.systemImage != tab.systemImage { fields.append("image") }
            if fields.isEmpty { fields.append("other") }
            parts.append("\(tab.id == active ? "active" : "other"): \(fields.joined(separator: ","))")
        }
        note("tabs.changed")
        NotificationCenter.default.post(name: Notification.Name("cmux.perf.event"), object: nil,
                                        userInfo: ["name": "tabs.changed", "detail": parts.prefix(4).joined(separator: "; ")])
    }

    /// A body pass, for the list probe's counts (a bench) and the performance dashboard's (a phone's
    /// samples say which second the tabs screen ran its bodies in while nothing on it changed).
    @MainActor static func note(_ name: String) {
        ListApplyProbe.shared.count(name)
        NotificationCenter.default.post(name: Notification.Name("cmux.perf.count"), object: nil, userInfo: ["name": name, "by": 1.0])
    }
}
#endif

#endif
