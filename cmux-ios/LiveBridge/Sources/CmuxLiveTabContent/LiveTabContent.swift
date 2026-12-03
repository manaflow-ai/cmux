import CmuxDomain
import CmuxLiveBridge
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxWorkspacesFeature
import SwiftUI
import UIKit

/// What the tabs of a workspace show in the app: a terminal tab is the existing terminal (its
/// renderer, its key bar above the keyboard and its composer row); a browser or an agent chat tab
/// says what it is and that this build does not show it, as `PendingTabContent` does.
///
/// One for the app's life, made by the app target and handed to the workspace screen:
/// `LiveTabContent(environment:)` for the signed-in app, `LiveTabContent.demo()` on sample data.
/// It only routes: the terminals are `TerminalHosts`, their cards' upkeep is
/// `TerminalCardRefresh`, and where a terminal comes from is a `TerminalSource`.
@MainActor
public final class LiveTabContent: TabContentProvider {
    private let source: any TerminalSource
    private let hosts: TerminalHosts
    private let cards: TerminalCardRefresh
    private let activity: TerminalAppActivity
    private let devices = TerminalDevicesPresenter()
    /// Where a refusal from a Mac goes (the screen's toast).
    private var reportFailure: (@MainActor (String) -> Void)?

    /// Tabs of the signed-in account's Macs: each terminal attaches to its tab on its Mac.
    public convenience init(environment: LiveAppEnvironment) {
        self.init(source: LiveTerminalSource { [weak environment] in environment?.tabContent }, drafts: .shared)
    }

    /// Tabs on sample data: every terminal is the scripted shell. Nothing reaches a Mac.
    public static func demo() -> LiveTabContent {
        LiveTabContent(source: DemoTerminalSource(), drafts: nil)
    }

    init(source: any TerminalSource, drafts: ComposerDraftStore?) {
        self.source = source
        let hosts = TerminalHosts(source: source, drafts: drafts)
        self.hosts = hosts
        cards = TerminalCardRefresh(source: source, hosts: hosts)
        activity = TerminalAppActivity { [weak hosts] active in hosts?.setAppActive(active) }
        hosts.setAppActive(activity.isActive)
        // The terminal engine starts once per process, off the first terminal's first frame.
        TerminalEngineWarmup.shared.schedule()
    }

    // MARK: Page and card

    public func page(
        for tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace, context: TabContentContext
    ) -> LiveTabPage {
        guard tab.kind == .terminal else { return LiveTabPage(tab: tab, insets: context.safeAreaInsets) }
        return LiveTabPage(
            tab: tab, insets: context.safeAreaInsets, isInteractive: context.isInteractive,
            slot: hosts.pageSlot(for: tab, in: workspace), ended: shellEnded(tab, in: workspace), devices: devices
        )
    }

    /// The tab's ended shell, with the Mac's way to start it again. Nil while the shell runs.
    private func shellEnded(_ tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace) -> ShellEnded? {
        guard source.shellEnded(tab, in: workspace) else { return nil }
        return ShellEnded(canRestart: source.canEditTabs(in: workspace)) { [weak self] in
            self?.restartShell(tab, in: workspace)
        }
    }

    /// The Mac starts the tab's shell again; the tab turns live when the Mac's list says so.
    private func restartShell(_ tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace) {
        Task { [weak self, source] in
            guard let reason = await source.restartShell(tab, in: workspace) else { return }
            let notice = WorkspaceTabNotice(action: .other(verb: "restart", title: tab.title), macName: workspace.macName, reason: reason)
            self?.reportFailure?(notice.text)
        }
    }

    public func card(for tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace, insets: EdgeInsets) -> LiveTabCard {
        guard tab.kind == .terminal else { return LiveTabCard(tab: tab, insets: insets, slot: nil) }
        let slot = hosts.cardSlot(for: tab, in: workspace)
        cards.noteCard(tab, in: workspace, model: slot.host.model)
        return LiveTabCard(tab: tab, insets: insets, slot: slot)
    }

    // MARK: Toolbar and menu

    public func status(for tab: CmuxDomain.WorkspaceTab) -> String? {
        tab.kind == .terminal ? hosts.reattach.text(for: tab.id) : nil
    }

    /// A terminal's page is dark at the top in both appearances.
    public func statusBar(for tab: CmuxDomain.WorkspaceTab) -> TabStatusBar? {
        tab.kind == .terminal ? .light : nil
    }

    public func actions(for tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace) -> [TabContentAction] {
        guard tab.kind == .terminal else { return [] }
        let model = hosts.host(for: tab, in: workspace).model
        let program = model.session.programName
        let ended = shellEnded(tab, in: workspace)
        return TerminalMenu.actions(
            model: model, restartShell: ended?.canRestart == true ? ended?.restart : nil,
            showDevices: showDevices(for: tab.id, model: model),
            fitsToPhone: hosts.isLive(tab.id) ? hosts.fitsToPhone(program) : nil
        ) { [weak hosts] fit in
            hosts?.setFitToPhone(fit, program: program, tab: tab, in: workspace)
        }
    }

    /// Opens Connected Devices for a terminal that runs on its Mac's session. Nil for any other.
    private func showDevices(for tabID: String, model: TerminalModel) -> (@MainActor () -> Void)? {
        guard let live = model.session.underlyingSession as? DaemonTerminalSession, let macID = hosts.macID(tabID),
              let service = source.sizing else { return nil }
        return { [weak devices, weak live] in
            guard let live else { return }
            devices?.item = TerminalDevicesPresenter.Item(
                tabID: tabID, live: live.sizing, macID: macID, surface: live.surface, service: service
            )
        }
    }

    public func reportsFailures(to show: @escaping @MainActor (String) -> Void) {
        reportFailure = show
    }

    // MARK: The tabs' life

    public func willShow(_ tab: CmuxDomain.WorkspaceTab, in workspace: CmuxDomain.Workspace, isNew: Bool) {
        // A terminal the person just made opens ready to type.
        guard isNew, tab.kind == .terminal else { return }
        hosts.host(for: tab, in: workspace).model.focusComposer()
    }

    public func gridWillAppear(active: CmuxDomain.WorkspaceTab?, tabs: [CmuxDomain.WorkspaceTab], in workspace: CmuxDomain.Workspace) {
        cards.gridWillAppear(active: active, tabs: tabs, in: workspace)
    }

    public func gridVisibilityChanged(_ visible: Bool) {
        cards.gridVisibilityChanged(visible)
    }

    public func gridScrollingChanged(_ scrolling: Bool) {
        cards.gridScrollingChanged(scrolling)
    }

    /// A terminal whose page has drawn becomes a picture when the grid opens over it: the frame
    /// its renderer last presented, so the zoom never shows the renderer mid-resize.
    public func showsStaticCard(for tab: CmuxDomain.WorkspaceTab) -> Bool {
        guard tab.kind == .terminal, let model = hosts.model(tab.id), model.pageStarted else { return false }
        return model.snapshot != nil
    }

    public func didClose(_ id: CmuxDomain.WorkspaceTab.ID) {
        hosts.close(id)
        cards.forget(id)
    }

    /// A touch on a terminal's key bar is a key, a repeat or a drag of the bar: never the start of
    /// a swipe back. The terminal says where its key bar is.
    public func excludesSwipeBack(at point: CGPoint, in window: UIWindow?) -> Bool {
        NavigationPopExclusion.shared.excludes(point, in: window)
    }
}

/// A tab's live page: the terminal, or for the kinds this build does not show yet, the stand-in.
public struct LiveTabPage: View {
    let tab: CmuxDomain.WorkspaceTab
    let insets: EdgeInsets
    var isInteractive = false
    var slot: TerminalSlot?
    var ended: ShellEnded?
    var devices: TerminalDevicesPresenter?

    public var body: some View {
        if let slot, let devices {
            TerminalSlotPage(slot: slot, insets: insets, isInteractive: isInteractive, ended: ended)
                .terminalDevicesSheet(devices, tabID: tab.id)
        } else {
            PendingTabPage(tab: tab, insets: insets)
        }
    }
}

/// A tab's card in the grid: the terminal's card, or the stand-in (the same view as its page, so
/// the zoom between a card and its page swaps nothing).
public struct LiveTabCard: View {
    let tab: CmuxDomain.WorkspaceTab
    let insets: EdgeInsets
    let slot: TerminalSlot?

    public var body: some View {
        if let slot {
            TerminalSlotCard(slot: slot)
        } else {
            PendingTabPage(tab: tab, insets: insets)
        }
    }
}
