import CmuxDesignSystem
import CmuxDomain
import CmuxTabsKit
import Observation
import SwiftUI

/// Drives one workspace's tabs chrome: the `WorkspaceTabs` port as the tabs library's data source.
///
/// It holds no tab data. What the chrome draws is read from the port each time, and every change
/// goes to the port, which applies it at once and puts it back if the Mac refuses. What lives here
/// is the screen's own state: the toast, the tab being opened, the close question, the tab being
/// renamed and the page pushed over the tabs.
@MainActor
@Observable
final class WorkspaceTabsSource<Provider: TabContentProvider>: TabsDataSource {
    @ObservationIgnored let workspace: Workspace
    @ObservationIgnored let port: any WorkspaceTabs
    @ObservationIgnored let provider: Provider
    /// Leaves the workspace, back to the list.
    @ObservationIgnored var exit: @MainActor () -> Void = {}

    /// One short line about a tab that could not be opened, closed or changed.
    private(set) var toastText: String?
    /// The new-tab menu's title of the tab being opened on the Mac ("New Terminal"), or nil.
    private(set) var pendingTabTitle: String?
    /// A tab the Mac just opened for this phone: the screen leaves the grid for it, then clears this.
    var openedTab: WorkspaceTab.ID?
    /// The tab whose name the person is editing.
    var renamingTab: WorkspaceTab?
    /// The tab the person is choosing a group for (Add Tab to Group…).
    var addingToGroupTab: WorkspaceTab?
    /// The tab group whose page is pushed over the tabs.
    var groupRoute: WorkspaceTabGroup.ID?
    /// The close question on screen.
    private(set) var pendingClose: TabClosePrompt?
    /// Select Tabs is up in the grid: its controls take the header's place.
    private(set) var isSelectingTabs = false

    /// The chrome's insets the pages were last laid out with, for the cards.
    @ObservationIgnored private(set) var lastInsets = EdgeInsets(top: 118, leading: 0, bottom: 34, trailing: 0)
    @ObservationIgnored private var closeAnswer: (id: UUID, resume: CheckedContinuation<Bool, Never>)?
    @ObservationIgnored private var gridShown = false
    @ObservationIgnored private var sceneActive = true

    /// How long a toast stays.
    static var toastLifetime: Duration { .seconds(4) }

    init(workspace: Workspace, port: any WorkspaceTabs, provider: Provider) {
        self.workspace = workspace
        self.port = port
        self.provider = provider
    }

    // MARK: Tabs

    var tabs: [TabsKitTab] {
        port.tabs.map { tab in
            TabFace.kitTab(
                tab, in: workspace, browsing: provider.browsing(for: tab),
                status: provider.status(for: tab), statusBar: provider.statusBar(for: tab)
            )
        }
    }

    var activeTabID: TabsKitTab.ID? {
        let tabs = port.tabs
        if let id = port.selectedTabID, tabs.contains(where: { $0.id == id }) { return id }
        return tabs.first?.id
    }

    var newTabOptions: [TabsKitNewTabOption] { NewTabOption.options(port.capabilities) }

    func activate(_ id: TabsKitTab.ID) {
        guard let tab = port.tab(id) else { return }
        if id != activeTabID { provider.willShow(tab, in: workspace, isNew: false) }
        port.select(id)
        Haptics.selection()
    }

    // MARK: Opening a tab

    /// The grid keeps its cards until the Mac lists the new tab: this returns at once with no tab,
    /// the screen says "Opening…" meanwhile (`pendingTabTitle`), and a refusal leaves the grid as
    /// it was, with a toast. Once the Mac lists the tab, `openedTab` asks the screen to open it.
    func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? {
        guard let (kind, available) = NewTabOption.kind(of: option) else { return nil }
        if available {
            open(kind, title: option.title)
        } else if let reason = port.capabilities.unavailable.first(where: { $0.kind == kind })?.reason {
            show(named(reason))
            Haptics.error()
        } else {
            show("\(option.title) isn't available on \(workspace.macName) right now.")
        }
        return nil
    }

    /// Opens a tab on the Mac, one at a time; a second request says so instead of doing nothing.
    func open(_ kind: WorkspaceTab.Kind, title: String, inGroup group: WorkspaceTabGroup.ID? = nil) {
        if let pending = pendingTabTitle {
            show("Still opening \(pending). Try again once it's open.")
            return
        }
        pendingTabTitle = title
        Task { @MainActor [weak self] in
            guard let self else { return }
            var created: WorkspaceTab?
            do throws(UserFacingError) {
                created = try await self.port.create(kind, inGroup: group)
            } catch {
                self.fail(error)
            }
            self.pendingTabTitle = nil
            if let created { self.show(created) }
        }
    }

    /// Duplicate Tab: a copy next to the tab, opened once the Mac lists it.
    func duplicate(_ id: WorkspaceTab.ID) async {
        guard pendingTabTitle == nil else { return }
        pendingTabTitle = "Duplicate Tab"
        defer { pendingTabTitle = nil }
        do throws(UserFacingError) {
            show(try await port.duplicate(id))
        } catch {
            fail(error)
        }
    }

    /// A tab the Mac just made for this phone goes on screen.
    private func show(_ tab: WorkspaceTab) {
        provider.willShow(tab, in: workspace, isNew: true)
        port.select(tab.id)
        Haptics.selection()
        groupRoute = nil
        openedTab = tab.id
    }

    // MARK: Closing

    /// The tab leaves the grid at once, as on the Mac; the Mac's answer only confirms it. A refusal
    /// puts it back (the port does), returns false so its card springs back, and shows a toast.
    func close(_ id: TabsKitTab.ID) async -> Bool {
        guard let tab = port.tab(id) else { return true }
        guard await confirmClose([tab]) else { return false }
        return await closeConfirmed([tab])
    }

    private func closeConfirmed(_ tabs: [WorkspaceTab]) async -> Bool {
        do throws(UserFacingError) {
            try await port.close(tabs.map(\.id))
        } catch {
            fail(error)
            return false
        }
        for tab in tabs { provider.didClose(tab.id) }
        return true
    }

    /// Whether closing `tabs` may go ahead: at once when no closing terminal is doing work, else
    /// after the person answers the question. A newer question replaces one still shown.
    func confirmClose(_ tabs: [WorkspaceTab]) async -> Bool {
        let plan = TabClosePlan(closing: tabs)
        guard plan.asks else { return true }
        answerClose(false)
        let id = UUID()
        return await withCheckedContinuation { continuation in
            closeAnswer = (id, continuation)
            if let prompt = plan.immediate {
                pendingClose = prompt
                return
            }
            // The Mac answers first when it is quick; otherwise the question shows as pending and
            // the answer fills it in, or closes the tabs when every shell is idle.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: TabClosePlan.pendingAfter)
                guard let self, self.closeAnswer?.id == id, self.pendingClose == nil else { return }
                self.pendingClose = plan.pending
            }
            Task { @MainActor [weak self] in
                guard let port = self?.port else { return }
                let programs = await port.runningPrograms(in: plan.terminalIDs)
                guard let self, self.closeAnswer?.id == id else { return }
                switch plan.afterReply(programs: programs) {
                case .close: self.answerClose(true)
                case let .ask(prompt): self.pendingClose = prompt
                }
            }
        }
    }

    /// The person answered the close question (or a newer close replaced it).
    func answerClose(_ close: Bool) {
        guard let answer = closeAnswer else { return }
        closeAnswer = nil
        pendingClose = nil
        answer.resume.resume(returning: close)
    }

    // MARK: Changing a tab

    /// Renames at once; the old title comes back if the Mac refuses.
    func rename(_ id: WorkspaceTab.ID, to title: String) async {
        renamingTab = nil
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let tab = port.tab(id), title != tab.title else { return }
        do throws(UserFacingError) {
            try await port.rename(id, to: title)
        } catch {
            fail(error)
        }
    }

    func setPinned(_ pinned: Bool, for id: WorkspaceTab.ID) async {
        do throws(UserFacingError) {
            try await port.setPinned(pinned, for: id)
        } catch {
            fail(error)
        }
    }

    var supportsReordering: Bool { port.capabilities.canEdit }

    /// A card dragged to another slot. The grid reads `tabs` as soon as this returns, so the move
    /// starts in this turn: the port reorders before it first waits for the Mac.
    func moveTab(_ id: TabsKitTab.ID, to index: Int) {
        let tabs = port.tabs
        guard !tabs.isEmpty else { return }
        let index = min(index, tabs.count - 1)
        guard let from = tabs.firstIndex(where: { $0.id == id }), from != index else { return }
        Task.immediate { @MainActor [weak self] in
            guard let self else { return }
            do throws(UserFacingError) {
                try await self.port.move(id, to: index)
            } catch {
                self.fail(error)
            }
        }
    }

    /// A tab group change. Close Tab Group asks as closing its tabs one by one would.
    func editGroup(_ edit: WorkspaceTabGroupEdit) async {
        addingToGroupTab = nil
        var edit = edit
        var closing: [WorkspaceTab] = []
        switch edit {
        case let .rename(group, name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            edit = .rename(group, to: name)
        case let .close(group):
            closing = port.members(of: group)
            guard await confirmClose(closing) else { return }
        default:
            break
        }
        do throws(UserFacingError) {
            try await port.editGroup(edit)
        } catch {
            fail(error)
            return
        }
        for tab in closing { provider.didClose(tab.id) }
        // Its last tabs closed: nothing left to show.
        if !closing.isEmpty, port.tabs.isEmpty { exit() }
    }

    // MARK: Toolbar

    /// Back walks a browsing page's history first, then leaves the workspace.
    func goBack(_ id: TabsKitTab.ID) {
        if let tab = port.tab(id), provider.browsing(for: tab)?.canGoBack == true {
            provider.perform(.back, in: tab)
        } else {
            exit()
        }
    }

    func leave(_ id: TabsKitTab.ID) { exit() }

    func goBackInPage(_ id: TabsKitTab.ID) {
        if let tab = port.tab(id), provider.browsing(for: tab)?.canGoBack == true { provider.perform(.back, in: tab) }
    }

    func goForward(_ id: TabsKitTab.ID) { browse(.forward, id) }
    func reloadOrStop(_ id: TabsKitTab.ID) { browse(.reloadOrStop, id) }
    func navigate(_ id: TabsKitTab.ID, to text: String) { browse(.navigate(text), id) }

    func browse(_ action: TabBrowsingAction, _ id: WorkspaceTab.ID) {
        guard let tab = port.tab(id), provider.browsing(for: tab) != nil else { return }
        provider.perform(action, in: tab)
    }

    // MARK: Content

    func content(for tab: TabsKitTab, context: TabsKitContentContext) -> TabPage<Provider> {
        TabPage(source: self, tabID: tab.id, context: context)
    }

    func card(for tab: TabsKitTab) -> TabCard<Provider> {
        TabCard(source: self, tabID: tab.id)
    }

    func accessory(for tab: TabsKitTab, context: TabsKitContentContext) -> TabAccessory<Provider> {
        TabAccessory(source: self, tabID: tab.id, context: context)
    }

    func isContentReady(_ id: TabsKitTab.ID) -> Bool {
        port.tab(id).map { provider.isReady($0) } ?? true
    }

    func remember(_ insets: EdgeInsets) {
        if insets != lastInsets { lastInsets = insets }
    }

    // MARK: Grid

    func overviewWillAppear() {
        provider.gridWillAppear(active: activeTabID.flatMap { port.tab($0) }, tabs: port.tabs, in: workspace)
    }

    func overviewVisibilityChanged(_ visible: Bool) {
        gridShown = visible
        provider.gridVisibilityChanged(visible && sceneActive)
    }

    func overviewSelectingChanged(_ selecting: Bool) { isSelectingTabs = selecting }

    func overviewScrollingChanged(_ scrolling: Bool) { provider.gridScrollingChanged(scrolling) }

    func showStaticCard(for id: TabsKitTab.ID) -> Bool {
        port.tab(id).map { provider.showsStaticCard(for: $0) } ?? false
    }

    /// The grid's view still counts as visible in the background: its cards stop following there.
    func sceneActiveChanged(_ active: Bool) {
        guard active != sceneActive else { return }
        sceneActive = active
        provider.gridVisibilityChanged(gridShown && active)
    }

    func screenAppeared() {
        provider.reportsFailures { [weak self] line in self?.fail(UserFacingError(title: line, isRetryable: false)) }
        if let id = activeTabID, let tab = port.tab(id) { provider.willShow(tab, in: workspace, isNew: false) }
        provider.gridVisibilityChanged(gridShown && sceneActive)
    }

    func screenDisappeared() {
        provider.gridVisibilityChanged(false)
    }

    // MARK: Toast

    /// The tabs library's own toast is never fed: it draws at the top of the grid, over the title
    /// and Back. The screen draws `toastText` where each of its two layouts has room.
    var notice: String? { nil }

    func clearNotice() { toastText = nil }

    func show(_ text: String) {
        toastText = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.toastLifetime)
            if self?.toastText == text { self?.toastText = nil }
        }
    }

    /// A refusal: the port's one line, and the error haptic.
    func fail(_ error: UserFacingError) {
        show(error.title)
        Haptics.error()
    }

    /// "this Mac" / "your Mac" in a line written for any Mac, as this Mac's name.
    func named(_ text: String) -> String {
        text.replacingOccurrences(of: "your Mac", with: workspace.macName)
            .replacingOccurrences(of: "this Mac", with: workspace.macName)
    }
}
