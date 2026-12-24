import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextPages
import CmuxNextTerminal
import CmuxNextTerminalSharing

/// What a pane shows for its selected tab.
enum TabContent {
    case terminal(TerminalEntry)
    case browser(BrowserEntry)
    /// An agent chat tab (a store conversation tab on an acpmux session), the React pane in a web view.
    case agent(AgentPaneView)
    /// An internal page tab (`LocalPageTab`): Settings, Debug Settings.
    case page(InternalPageView)
    /// A remote-terminal tab whose session is not attached (data-model.md 1.4).
    case placeholder(RemoteTerminalPlaceholderView)
    /// An agent chat tab whose session another Mac's acpmux runs ("This chat runs on <machine>"), or a tab whose one
    /// view another window shows (`TabShownElsewhereView`).
    case notice(NSView)
    case studio(StudioPage)
    /// A conversation tab (`conversation-tabs-v1`): the native Home view
    /// of one conversation (plans/cmux-next/home.md 7).
    case conversation(HomeHostView)

    var view: NSView {
        switch self {
        case .terminal(let entry): entry.session.view
        case .browser(let entry): entry.chrome ?? entry.tab.contentView  // bound by its pane before it shows
        case .agent(let view): view
        case .page(let view): view
        case .placeholder(let view): view
        case .notice(let view): view
        case .studio(let page): page
        case .conversation(let view): view
        }
    }

    /// Whether a page's document can take typing yet (the key router's
    /// type-ahead): an agent page or a React page tab.
    @MainActor var inputReadiness: PageInputReadiness? {
        switch self {
        case .agent(let view): view.inputReadiness
        case .page(let view): (view.content as? PageWebView)?.inputReadiness // not a container's page: docked Channels focuses no input, a hold ate j/k/r (#33869)
        default: nil
        }
    }

    /// Every kind of pane content; each follows its pane in every frame of a resize (`PaneContentFollowsPaneAllKindsTests`).
    enum Kind: String, CaseIterable { case terminal, chromium, webkit, agent, page, placeholder, notice, conversation }

    /// This content's kind (a timed tab switch reports its name, `debug.tab_switch`).
    @MainActor var kind: Kind {
        switch self {
        case .terminal: .terminal
        case .browser(let entry): entry.tab.engineKind == .cef ? .chromium : .webkit
        case .agent: .agent
        case .page: .page
        case .placeholder: .placeholder
        case .notice: .notice
        case .studio(let page): page.isPreview ? .webkit : .conversation
        case .conversation: .conversation
        }
    }

    /// A Ghostty terminal (it is ready on its first frame, not when shown).
    var isTerminal: Bool {
        if case .terminal = self { true } else { false }
    }

    /// The view that should become first responder when the pane is focused.
    var focusTarget: NSView {
        switch self {
        case .terminal(let entry): entry.session.surfaceView
        case .browser(let entry): entry.tab.contentView
        case .agent(let view): view.focusTarget
        case .page(let view): view.focusTarget
        case .placeholder(let view): view
        case .notice(let view): view
        case .studio(let page): page.focusTarget
        case .conversation(let view): view.focusTarget
        }
    }
}

/// A live Ghostty surface attached to one daemon terminal.
final class TerminalEntry {
    /// Tab id plus the daemon generation and surface handle it attached to;
    /// a mismatch means the entry is stale (daemon restarted, tab moved).
    private(set) var validity: String
    let session: TerminalSession
    let io: any TerminalEntryIO
    /// Set while the terminal is a provisional split's (S3): the view attaches once the
    /// daemon's tab replaces the provisional one (``confirm(validity:target:store:)``).
    private(set) var gate: TerminalTargetGate?
    /// A provisional view waits for its tab's daemon surface (``TabContentCache/awaitConfirm(_:of:daemon:)``).
    var confirmation: Task<Void, Never>?
    weak var confirming: TabModel? // the tab record that task watches
    /// This surface's theme scope, under its pane's workspace scope.
    let themeScope = ThemeScope(level: .terminal)
    let themeBinding: TerminalThemeBinding
    /// Tab `dead` and connection changes for this view.
    private var watch: TerminalLinkWatch?
    /// The TextBox composer under this terminal, made the first time a TextBox action runs on it.
    var textBox: TextBoxController?

    // cx-qxxu: released with its terminal, which Cmd-T's New Tab page can withdraw while its
    // action runs; a main-actor deinit's hop traps there (cx-t7hu).
    nonisolated deinit {}

    init(validity: String, session: TerminalSession, io: any TerminalEntryIO, store: DaemonStore,
         surface: SurfaceID, gate: TerminalTargetGate? = nil) {
        self.validity = validity
        self.session = session
        self.io = io
        self.gate = gate
        themeBinding = TerminalThemeBinding(scope: themeScope, session: session)
        themeScope.root(session.view)
        if let owner = io as? any TerminalOwnerIO {
            watch = TerminalLinkWatch(store: store, surface: surface, io: owner, session: session)
        }
    }

    /// The daemon's tab replaced the provisional one: the same view and session attach to it,
    /// and keys typed meanwhile reach it in order.
    func confirm(validity: String, target: TerminalAttachment.Target, store: DaemonStore) {
        guard let gate, let io = io as? any TerminalOwnerIO else { return }
        self.validity = validity
        self.gate = nil
        watch?.stop()
        watch = TerminalLinkWatch(store: store, surface: target.surface, io: io, session: session)
        gate.resolve(target)
    }

    /// `handingOffInput`: returns the keys queued before the view went live, for its replacement (`TabContentCache`).
    @discardableResult func close(handingOffInput: Bool = false) -> [Data] {
        gate?.cancel()
        confirmation?.cancel()
        watch?.stop()
        session.close()
        let held = io.close(handingOffInput: handingOffInput)
        session.view.removeFromSuperview() // parked hidden in a pane until now
        return held
    }
}

extension PaneController {
    /// `key`'s live content, if its surface or page exists.
    func existingContent(for key: String) -> TabContent? {
        if let page = services.machines.studio(daemon)?.existingPage(key) { return .studio(page) }
        if let notice = elsewhereNotice, notice.key == key { return .notice(notice.view) }
        if let guest = guestTerminal, guest.key == key { return .terminal(guest.entry) }
        if isGuestView, services.cache.existingTerminal(key) != nil { return nil } // the owner window's view, never this pane's
        if let entry = services.cache.existingTerminal(key) { return .terminal(entry) }
        if let view = services.agentTabs.existingView(key, machine: daemon.machineID) { return .agent(view) }
        if let notice = services.agentTabs.notices[services.agentTabs.tabKey(key, machine: daemon.machineID)] { return .notice(notice) }
        if let view = services.pages.existingView(key) { return .page(view) }
        if let placeholder = services.remoteTerminals.existingPlaceholder(key) { return .placeholder(placeholder) }
        if let home = services.home.existingTabView(key) { return .conversation(home) }
        return services.cache.existingBrowser(key).map(TabContent.browser)
    }
}
