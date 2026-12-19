import Foundation
#if os(iOS)
import CmuxSpinner
import CmuxTabsKit
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileScreenSharing
import CmuxMobileSupport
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
        // Select Tabs' mark and outline: the label's own contrast, not the quiet accent (a mid gray
        // mark and outline on the dark grid read much like an unselected card's).
        tabs.colors.selectionFill = TabsKitTheme.Colors.pair(0x1C1C1E, 0xFFFFFF)
        tabs.colors.selectionGlyph = TabsKitTheme.Colors.pair(0xFFFFFF, 0x000000)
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
    /// Developer switch `devswitch.tabs.cardShape`: what of its page a grid card shows.
    @AppStorage(DevSwitch.tabsCardShape.key) private var cardShapeSwitch = ""
    #if DEBUG
    private let director = WorkspaceDemoDirector.shared
    #endif

    /// Shows another workspace in this one's place (the Chats list's Open in New Workspace).
    private let openWorkspace: (@MainActor (Workspace) -> Void)?
    /// Set when the page is a split view's detail, the list beside it; nil when pushed.
    private let splitDetail: WorkspaceSplitDetail?

    public init(store: AppStore, workspaceID: String, terminal: any TerminalTabContent = PlaceholderTerminalTabContent(),
                creator: WorkspaceCreator? = nil, startsInGrid: Bool = false,
                openWorkspace: (@MainActor (Workspace) -> Void)? = nil, screenSharing: ScreenSharingService? = nil,
                splitDetail: WorkspaceSplitDetail? = nil) {
        makeSource = {
            let source = WorkspaceTabsSource(store: store, workspaceID: workspaceID, terminal: terminal, creator: creator)
            source.offersScreenSharing = screenSharing != nil
            source.screenSharing = screenSharing
            return source
        }
        _showsGrid = State(initialValue: startsInGrid)
        self.openWorkspace = openWorkspace
        self.screenSharing = screenSharing
        self.splitDetail = splitDetail
    }

    /// The account's Screen Sharing (nil signed out): + › Screen Sharing shows this Mac's screen.
    private let screenSharing: ScreenSharingService?

    private var source: WorkspaceTabsSource { holder.source(makeSource) }

    @Environment(\.colorScheme) private var appearance

    // On iOS 26 the navigation bar keeps the window's glass whatever appearance it is given (on
    // iPhone its symbols too): a dark terminal theme in light mode drew pale Back and Tabs beside
    // the strip's dark capsule. Put both controls beside the strip when the page needs different
    // glass, on iPhone as in the iPad split (whose placement the strip's pair was measured for).
    // iOS 27's bar takes the page's appearance (`HostNavigationBarAlpha`).
    private var stripOwnsButtons: Bool {
        if #available(iOS 27.0, *) { return false }
        guard hostBar, UIDevice.current.userInterfaceIdiom != .pad || splitDetail != nil, horizontalTabs, !showsGrid,
              let id = source.activeTabID,
              let tab = source.tabs.first(where: { $0.id == id }),
              let scheme = tab.toolbarColorScheme(in: appearance) else { return false }
        return scheme != appearance
    }

    /// The grid's card shape for the switch's stored value: in a Debug or Demo build the stored
    /// shape, else the switch's default (A, between the bars); Safari's in a release build, which
    /// has no Developer page to change it back on.
    static func cardShape(_ stored: String) -> TabsKitCardShape {
        #if DEBUG
        TabsKitCardShape(rawValue: DevSwitch.tabsCardShape.allows(stored) ? stored : DevSwitch.tabsCardShape.defaultValue) ?? .safari
        #else
        .safari
        #endif
    }

    private var tabsTheme: TabsKitTheme {
        var theme = TabsKitTheme.mobile
        theme.metrics.controlsEdge = toolbarPlacement.controlsEdge
        theme.metrics.toolbarStyle = horizontalTabs ? .pagedTabs : .address
        theme.metrics.quickSlide = TabsKitQuickSlide(rawValue: quickSlide) ?? .off
        theme.metrics.quickSlideLanding = TabsKitQuickSlideLanding(rawValue: quickSlideLanding) ?? .snapshot
        theme.metrics.cardShape = Self.cardShape(cardShapeSwitch)
        if let splitDetail {
            theme.metrics.exitSymbol = WorkspaceSplitDetail.toggleSymbol
            theme.metrics.exitLabel = splitDetail.toggleLabel
            theme.metrics.exitHint = ""
            // The list, on its own opaque ground, covers the page's leading inset while it shows:
            // the zoom and the dock's landing run from the page past it.
            theme.metrics.leadingInsetCovered = splitDetail.listShown.wrappedValue
        }
        if stripOwnsButtons {
            theme.metrics.stripButtonIDs = (exit: splitDetail == nil ? "workspace.back" : "workspace.sidebarToggle", tabs: "workspace.tabs")
        }
        // A swipe on the page pages between tabs, never from the back swipe's strip (`WorkspaceBackSwipe`).
        theme.metrics.pageSwipeEdge = EdgeBackSwipe.stripWidth
        theme.metrics.hostBar = hostBar
        // Pushed on a stack (not a split's detail), the page owns the bottom edge: the shell hides the
        // root tab bar while it shows (`ShellModel.showsTabBar`), so the kit takes the window's bottom
        // inset from its first frame, not the tab bar the push is still hiding.
        theme.metrics.ownsBottomEdge = splitDetail == nil
        if hostBar, UIDevice.current.userInterfaceIdiom == .pad {
            // The native column may already start below the window's status and tab bars.
            theme.metrics.minimumTopInset = 0
        }
        return theme
    }

    /// A pushed page's Back and Tabs are the navigation bar's own items (`TabsKitTheme.Metrics.hostBar`),
    /// so a push or pop morphs the list's bar into the page's and back, as Mail's and Conductor's do
    /// (Aziz, 2026-12-06). In a split the sidebar toggle takes Back's place. Native iPad details
    /// share the list's system toolbar layout on iOS 26 too. Duo keeps the kit's row until iOS 27.
    private var hostBar: Bool { Self.usesHostBar(splitDetail: splitDetail != nil) }

    static func usesHostBar(splitDetail: Bool, idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) -> Bool {
        guard splitDetail, idiom != .pad else { return true }
        if #available(iOS 27.0, *) { return true }
        return false
    }

    public var body: some View {
        tabs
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
            .background(theme.colors.bg.color.ignoresSafeArea())
            .navigationBarOwned(hostBar ? .visible : .hidden)
            .modifier(WorkspaceHostBar(source: source, shown: hostBar, splitDetail: splitDetail,
                                       stripOwnsButtons: stripOwnsButtons, showsGrid: $showsGrid))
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
            // The grid's More, about the workspace itself: Rename…, Move Workspace to
            // New Group and Close Workspace ask here, as from its row in Workspaces.
            .modifier(WorkspaceMenuQuestions(source: source, moreSize: hostBar ? 36 : TabsKitTheme.mobile.metrics.overviewTopControl))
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

    /// The tabs screen. On a tab's page the strip's middle chip carries the workspace's name under the
    /// tab's title (`WorkspaceStripName`). Pushed on a stack, it is built from the display frame after the push's first
    /// (`PageAfterPushFrame`): that frame carries the destination's controller, the transition and the
    /// bar's morph into Back and Tabs, which this screen's own modifiers keep making.
    @ViewBuilder private var tabs: some View {
        let kitTheme = tabsTheme
        let overviewRequest = Binding(get: { source.overviewRequest }, set: { source.overviewRequest = $0 })
        if splitDetail == nil {
            PageAfterPushFrame {
                TabsView(source: source, isShowingOverview: $showsGrid, overviewRequest: overviewRequest)
                    .tabsKitTheme(kitTheme)
                    .tabsKitStripSubtitle { WorkspaceStripName(source: source) }
            }
        } else {
            TabsView(source: source, isShowingOverview: $showsGrid, overviewRequest: overviewRequest)
                .tabsKitTheme(kitTheme)
                .tabsKitStripSubtitle { WorkspaceStripName(source: source) }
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
            .cmuxMobileGlassEffect(.regular, in: .capsule)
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
            .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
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
/// the Mac and tab count (the old grid header's two lines). In Select Tabs the row is the kit's alone
/// (Close and More, the count, Done): the bar shows no Back, no title and no More then.
struct WorkspaceHostBar: ViewModifier {
    let source: WorkspaceTabsSource
    let shown: Bool
    /// Beside the list (iPhone Duo's inner display): no Back, the sidebar toggle in its place.
    var splitDetail: WorkspaceSplitDetail? = nil
    var stripOwnsButtons = false
    @Binding var showsGrid: Bool

    /// Select Tabs supplies its own controls and selection count across the row, on every device:
    /// the bar cannot lay its title out round controls it does not draw, so a title left in the
    /// row ran under them (on iPhone the workspace's Mac line showed through Close and More).
    var showsGridTitle: Bool { showsGrid && !source.isSelectingTabs }

    func body(content: Content) -> some View {
        let showTitle = showsGridTitle
        if shown {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(removing: showTitle ? nil : .title)
                // The strip, and the grid's More, sit in the bar's row: the bar keeps only its own
                // controls' touches while this page is on top (`NavigationBarPassThrough`).
                .background(NavigationBarPassThroughMarker())
                .navigationBarBackButtonHidden((showsGrid && source.isSelectingTabs) || stripOwnsButtons)
                // The title and the bar's items, from a snapshot of what they show (`MenuSnapshot`):
                // the workspace they are worked out from changes with every Mac publish (agents at
                // work), and SwiftUI re-hosts a bar's items on each run of the view that declares
                // them, so the grid's More was rebuilt, and re-laid out while it was open.
                .background {
                    let source = source
                    MenuSnapshotHost(read: { WorkspaceHostBarModel(source) }) { model, _ in
                        bar(model, showTitle: showTitle)
                    }
                }
        } else {
            content
        }
    }

    private func bar(_ model: WorkspaceHostBarModel, showTitle: Bool) -> some View {
        Color.clear
            .accessibilityHidden(true)
            // On the page the bar shows no title at all: the strip is in its place, and a title (or
            // a principal item) in the bar's middle is a control of the bar that took the strip's
            // touches. The grid shows the workspace and its Mac line there. The title still names
            // the page for VoiceOver and the back menu.
            .navigationTitle(model.title)
            .toolbar {
                // The split's detail is its stack's root, so it has no Back: the list's toggle
                // takes Back's place, on the page and in the grid, as Safari's sidebar button does.
                if let splitDetail, !stripOwnsButtons, !(showsGrid && source.isSelectingTabs) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            source.leaveForList(.toggle)
                        } label: {
                            Label(splitDetail.toggleLabel, systemImage: WorkspaceSplitDetail.toggleSymbol)
                        }
                        .accessibilityIdentifier("workspace.sidebarToggle")
                    }
                }
                if showTitle {
                    CmuxMobileToolbarItem(placement: .principal, hidden: true) {
                        WorkspaceGridTitle(source: source, shown: true)
                    }
                }
                let showsMore = showsGrid && !source.isSelectingTabs
                let showsTabs = !showsGrid && !stripOwnsButtons
                if #available(iOS 26.4, *) {
                    // Both items are the bar's for the screen's life, and the tap that opens or
                    // leaves the grid only shows one and hides the other: declared in turn, the
                    // tap made the More item and built its menu's rows in the turn that starts the
                    // zoom, before its first frame (10 to 20 ms of it on a simulator under load).
                    ToolbarItem(placement: .topBarTrailing) { moreMenu(model) }
                        .hidden(!showsMore)
                    ToolbarItem(placement: .topBarTrailing) { tabsButton }
                        .hidden(!showsTabs)
                } else if showsMore {
                    ToolbarItem(placement: .topBarTrailing) { moreMenu(model) }
                } else if showsTabs {
                    ToolbarItem(placement: .topBarTrailing) { tabsButton }
                }
            }
    }

    /// The grid's More is the bar's own item, so a pop from the grid morphs it into the list's
    /// filter and compose, as Back morphs into its sidebar button (Aziz, 2026-12-08). Select Tabs
    /// draws its own Close | More and Done.
    private func moreMenu(_ model: WorkspaceHostBarModel) -> some View {
        Menu {
            // Every action on the workspace as a whole (`WorkspaceGridMenu`): New Tab, Select
            // Tabs, its own rows, Close All Tabs and Close Workspace.
            WorkspaceGridMenuRows(source: source, facts: model.facts)
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("tabs.overview.more")
    }

    private var tabsButton: some View {
        Button {
            // The page's field gives up the keyboard before the zoom turns the page's touches
            // off: dropped by UIKit then instead, a web page's field took its keyboard down but
            // left WebKit's form bar (up, down, Done) over the grid, on Done. The kit's own Tabs
            // button ran first in the same turn; this one opens the grid through the binding.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            showsGrid = true
        } label: {
            Label("Tabs", systemImage: "square.on.square")
        }
        .accessibilityIdentifier("workspace.tabs")
    }
}

/// What a pushed workspace's bar shows of it (`WorkspaceHostBar`): its name, and the facts its
/// grid's More lists (`WorkspaceGridMenu.Facts`), none of which agents at work change.
struct WorkspaceHostBarModel: Equatable {
    var title: String
    var facts: WorkspaceGridMenu.Facts?

    @MainActor init(_ source: WorkspaceTabsSource) {
        title = source.workspace?.title ?? ""
        facts = source.gridMenuFacts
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
            Text(source.workspace?.title ?? "").font(.headline)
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
                .cmuxMobileGlassEffect(.regular.interactive(), in: .circle)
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
            cornerReader
        }
    }

    @ViewBuilder
    private var cornerReader: some View {
        if #available(iOS 26.0, *) {
            GeometryReader { window in
                Color.clear
                    .onChange(of: metrics.topLeading(
                        rowY: window.size.height - metrics.overviewTopControl,
                        corner: metrics.cornerToClear(window.containerCornerInsets.topLeading, room: cornerRoom)),
                              initial: true) { _, x in
                        backX = x
                    }
                    .onLeadingCornerRoomChange { cornerRoom = $0 }
            }
            .ignoresSafeArea()
        } else {
            GeometryReader { window in
                Color.clear
                    .onChange(of: metrics.topLeading(
                        rowY: window.size.height - metrics.overviewTopControl,
                        corner: .zero), initial: true) { _, x in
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

/// The grid's More's rows, from the bar's snapshot of what they list (`WorkspaceHostBarModel`).
private struct WorkspaceGridMenuRows: View {
    let source: WorkspaceTabsSource
    let facts: WorkspaceGridMenu.Facts?

    var body: some View {
        #if DEBUG
        let _ = MenuBuildProbe.built("workspace.grid.more")
        #endif
        TabsKitMenuRows(source.overviewMenu(facts))
    }
}
#endif
