import CmuxDesignSystem
import CmuxDomain
import CmuxTabsKit
import SwiftUI

/// One workspace: its tabs, in the tabs library's chrome (a toolbar with Back, the title and the
/// tab switcher; a grid of cards; zoom between the two).
///
/// Pushed on a `NavigationStack`. It hides the navigation bar and the tab bar (the chrome draws
/// its own bar, with its own Back) and still swipes back to the list.
///
/// The tabs come from the `WorkspaceTabs` port and every change goes back to it. What a tab shows
/// comes from `content`; without one, each tab says what it is and that this build does not show
/// it yet (`PendingTabContent`).
public struct WorkspaceScreen<Content: TabContentProvider>: View {
    @State private var source: WorkspaceTabsSource<Content>
    @State private var showsGrid = WorkspaceLaunch.showsGrid
    @State private var renameText = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    public init(workspace: Workspace, tabs: any WorkspaceTabs, content: Content) {
        _source = State(wrappedValue: WorkspaceTabsSource(workspace: workspace, port: tabs, provider: content))
    }

    public var body: some View {
        TabsView(source: source, isShowingOverview: $showsGrid)
            .tabsKitTheme(.workspace)
            // Back to the list, and which workspace this is, over the grid's own top row. Select
            // Tabs puts its own controls there.
            .overlay(alignment: .top) {
                if showsGrid, !source.isSelectingTabs {
                    WorkspaceGridHeader(
                        name: source.workspace.name, macName: source.workspace.macName, tabs: source.port,
                        back: { dismiss() }
                    )
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
                }
            }
            .overlay {
                WorkspaceToast(
                    opening: source.pendingTabTitle, text: source.toastText,
                    placement: ToastPlacement(screen: showsGrid ? .grid : .page),
                    dismiss: { source.clearNotice() }
                )
            }
            // A tab the Mac just opened for this phone: leave the grid for it.
            .onChange(of: source.openedTab) { _, opened in
                guard opened != nil else { return }
                source.openedTab = nil
                if showsGrid { showsGrid = false }
            }
            .background(Palette.bg.color.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .background(InteractivePopEnabler(excludes: { [source] point, window in
                source.provider.excludesSwipeBack(at: point, in: window)
            }))
            .onAppear {
                source.exit = { dismiss() }
                source.screenAppeared()
            }
            .onChange(of: scenePhase) { _, phase in source.sceneActiveChanged(phase != .background) }
            .onDisappear { source.screenDisappeared() }
            #if DEBUG
            .task {
                // A screenshot's own wait, not a sync: the grid opens once the page has drawn.
                guard let delay = WorkspaceLaunch.gridDelay else { return }
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { showsGrid = true }
            }
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.\(source.workspace.id)")
            .navigationDestination(item: Binding(get: { source.groupRoute }, set: { source.groupRoute = $0 })) { group in
                TabGroupPage(source: source, groupID: group)
                    .toolbar(.hidden, for: .tabBar)
            }
            .sheet(item: Binding(get: { source.addingToGroupTab }, set: { source.addingToGroupTab = $0 })) { tab in
                TabGroupPicker(groups: source.port.groups) { group in
                    Task { await source.editGroup(.add(tab: tab.id, to: group.id)) }
                }
                .presentationDetents([.medium])
            }
            .alert("Rename Tab", isPresented: Binding(
                get: { source.renamingTab != nil },
                set: { shown in if !shown { source.renamingTab = nil } }
            ), presenting: source.renamingTab) { tab in
                // The current title is the placeholder: an empty field keeps it.
                TextField(tab.title, text: $renameText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("workspace.tab.rename.field")
                Button("Cancel", role: .cancel) { renameText = "" }
                Button("Rename") {
                    let title = renameText
                    renameText = ""
                    Task { await source.rename(tab.id, to: title) }
                }
                .keyboardShortcut(.defaultAction)
            }
            // While a tab group's page is pushed, its own copy of this question shows (this screen
            // is under it).
            .tabCloseQuestion(source, isShown: source.groupRoute == nil)
    }
}

extension WorkspaceScreen where Content == PendingTabContent {
    /// The workspace's tabs, each saying what it is: this build has no tab content yet.
    public init(workspace: Workspace, tabs: any WorkspaceTabs) {
        self.init(workspace: workspace, tabs: tabs, content: PendingTabContent())
    }
}

extension View {
    /// The close question for a terminal that is doing work: what would stop, then Close or Cancel.
    func tabCloseQuestion<Provider: TabContentProvider>(_ source: WorkspaceTabsSource<Provider>, isShown: Bool = true) -> some View {
        alert(source.pendingClose?.title ?? "", isPresented: Binding(
            get: { source.pendingClose != nil && isShown },
            set: { shown in if !shown { source.answerClose(false) } }
        )) {
            Button("Close", role: .destructive) { source.answerClose(true) }
            Button("Cancel", role: .cancel) { source.answerClose(false) }
        } message: {
            Text(source.pendingClose?.message ?? "")
        }
    }
}

/// `-cmux-grid YES` (DEBUG) opens a workspace on its grid, so a UI test or a screenshot can start
/// there.
enum WorkspaceLaunch {
    static var showsGrid: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "cmux-grid")
        #else
        false
        #endif
    }

    #if DEBUG
    /// `-cmux-grid-after SECONDS` opens the grid that long after the workspace's page appeared, so
    /// a screenshot shows the cards of tabs whose pages have drawn (a terminal's card is the frame
    /// its page last drew).
    static var gridDelay: Duration? {
        let seconds = UserDefaults.standard.double(forKey: "cmux-grid-after")
        return seconds > 0 ? .seconds(seconds) : nil
    }
    #endif
}
