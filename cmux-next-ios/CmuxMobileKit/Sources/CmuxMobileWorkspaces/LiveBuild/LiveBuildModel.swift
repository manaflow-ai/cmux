#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
public import CmuxMobileRealtime
import Foundation
import Observation
public import SwiftUI
import WebKit

/// Voice, as Live Build is given it by the shell (this module does not know the app's voice mode).
public struct LiveBuildVoice {
    /// Starts talking to the session, unless voice mode already runs on it.
    public var start: @MainActor (any AgentVoiceSource) -> Void
    /// Ends voice mode.
    public var stop: @MainActor () -> Void
    /// What the person and the agent say, with voice mode's controls. `compact`: one bar, for
    /// under the app when only the app shows. `close` leaves Live Build (to open Settings).
    public var pane: @MainActor (_ source: any AgentVoiceSource, _ compact: Bool, _ close: @escaping @MainActor () -> Void) -> AnyView

    public init(start: @escaping @MainActor (any AgentVoiceSource) -> Void, stop: @escaping @MainActor () -> Void,
                pane: @escaping @MainActor (any AgentVoiceSource, Bool, @escaping @MainActor () -> Void) -> AnyView) {
        self.start = start
        self.stop = stop
        self.pane = pane
    }
}

/// Live Build on one agent chat: the chat it talks to and the workspace tab it shows as the app.
/// The tabs, the page and the chat stay the workspace's own; this keeps only the choice of tab.
@MainActor
@Observable
final class LiveBuildModel: Identifiable {
    let id: String
    @ObservationIgnored let source: WorkspaceTabsSource
    @ObservationIgnored let chat: AgentChatStore
    @ObservationIgnored let voiceSource: AgentChatVoiceSource
    private(set) var shownID: String?
    /// The Mac is opening the address typed in the empty state.
    private(set) var isOpening = false
    /// Why the Mac did not open it.
    private(set) var openFailure: String?
    @ObservationIgnored private var known: Set<String>

    init?(source: WorkspaceTabsSource, tabID: String) {
        guard let workspace = source.workspace, let tab = source.workspaceTab(tabID), tab.kind == .agent else { return nil }
        id = tabID
        self.source = source
        chat = source.chatStore(tab, workspace)
        voiceSource = AgentChatVoiceSource(store: chat)
        known = Set(LiveBuildPreview.seen(workspace.tabs))
        shownID = LiveBuildPreview.pick(workspace.tabs, shown: nil, known: known)
    }

    /// What ``tabsChanged()`` depends on: a tab may be listed before its address.
    var tabKeys: [TabKey] { (source.workspace?.tabs ?? []).map { TabKey(id: $0.id, kind: $0.kind, url: $0.url) } }
    struct TabKey: Equatable {
        var id: String
        var kind: WorkspaceTab.Kind
        var url: URL?
    }

    var tabs: [WorkspaceTab] { LiveBuildPreview.candidates(source.workspace?.tabs ?? []) }
    var shownTab: WorkspaceTab? { tabs.first { $0.id == shownID } }

    /// The Mac has been away for the shared quiet bound (10 s): a short drop says nothing.
    var isOffline: Bool { offlineQuiet.isShown }
    @ObservationIgnored let offlineQuiet = QuietStatusGate()
    /// The Mac or the chat's link is away now; the screen feeds ``offlineQuiet`` from it.
    var isDown: Bool {
        let macID = source.workspace?.macID
        return source.store.teams.flatMap(\.macs).first { $0.id == macID }?.isOnline == false || chat.isOffline
    }

    func show(_ id: String) { shownID = id }

    /// The workspace's tabs changed: the dev server the agent just opened shows at once.
    func tabsChanged() {
        let tabs = source.workspace?.tabs ?? []
        let next = LiveBuildPreview.pick(tabs, shown: shownID, known: known)
        known.formUnion(LiveBuildPreview.seen(tabs))
        if next != shownID { shownID = next }
    }

    /// Opens `text` as a browser tab on the Mac, beside the chat, and shows it.
    func open(_ text: String) async {
        guard !isOpening, let url = LiveBuildPreview.address(text) else { return }
        guard let workspace = source.workspace, let creator = source.creator, let tab = source.workspaceTab(id) else {
            openFailure = LiveBuildText.offline(source.macName)
            return
        }
        isOpening = true
        openFailure = nil
        defer { isOpening = false }
        do {
            let opened = try await creator.backend.openBrowserTab(url, besides: tab, in: workspace)
            if source.store.workspace(id: source.workspaceID)?.tabStubs.contains(where: { $0.id == opened.id }) != true {
                source.store.appendTab(opened, to: source.workspaceID)
            }
            source.placeNewBrowserTab(opened, announce: false)
            known.insert(opened.id)
            shownID = opened.id
        } catch {
            openFailure = WorkspaceTabsSource.message(error)
        }
    }

    // MARK: The agent's work

    /// The newest finished turn, and the newest that may have changed files: when the second moves on, the
    /// app has new code. Not only the last turn: a queued prompt starts in the update that ends one.
    var finished: Finished {
        let done = chat.turns.lazy.reversed().filter { $0.status != .running }
        return Finished(turn: done.first?.id, edit: done.first(where: Self.mayHaveEdited)?.id)
    }
    /// It edited files, or ran a command, which may have (`sed`, a generator, a build).
    private static func mayHaveEdited(_ turn: AgentTurn) -> Bool {
        turn.hasEdits || turn.items.contains { item in
            guard case .tool(let call) = item, call.status == .completed else { return false }
            return [.execute, .delete, .move].contains(call.kind)
        }
    }
    struct Finished: Equatable {
        var turn: String?
        var edit: String?
    }

    /// A page of this phone's own is loading.
    var isLoading: Bool { shownPage?.isLoading == true }
    /// The page that finished an edit while it loaded: its load may carry the old files.
    @ObservationIgnored private var staleTabID: String?

    private var shownPage: BrowserTabModel? {
        shownTab.flatMap { $0.kind == .browser ? source.nativeBrowser($0) : nil }
    }

    /// The agent finished a turn. A page with its dev server's live update client already shows an
    /// edit; any other page on this phone (a static server, a Mac file) loads again. A page that
    /// could not be reached is tried after any turn: the agent may have started its server. A
    /// streamed page or simulator is the Mac's own and follows the Mac.
    func turnFinished(edited: Bool) async {
        guard let tab = shownTab, let page = shownPage else { return }
        if page.problem != nil {
            page.reloadOrStop()
        } else if edited {
            if page.isLoading {
                staleTabID = tab.id
            } else if await !page.updatesItself(), shownPage === page, !page.isLoading {
                page.reloadOrStop()
            }
        }
    }

    func loadFinished() async {
        guard let stale = staleTabID else { return }
        staleTabID = nil
        if stale == shownID { await turnFinished(edited: true) }
    }

    func reload() {
        guard let tab = shownTab, tab.kind == .browser else { return }
        source.browser(tab).reloadOrStop()
    }
}

extension BrowserTabModel {
    /// Whether the page's dev server updates it in place (``LiveBuildPreview/updatesItself(scripts:)``).
    func updatesItself() async -> Bool {
        let names = """
        [...document.scripts].map(s => s.src || s.textContent.slice(0, 400))
          .concat(performance.getEntriesByType('resource').map(r => r.name)).join('\\n')
        """
        guard let text = try? await webView.evaluateJavaScript(names) as? String else { return false }
        return LiveBuildPreview.updatesItself(scripts: text.components(separatedBy: "\n"))
    }
}

/// Live Build's strings (Resources/Localizable.xcstrings).
// lint:allow namespace: the feature's string table; each member is a catalog lookup with no owning type.
enum LiveBuildText {
    static var title: String { String(localized: "liveBuild.title", defaultValue: "Live Build", bundle: .module) }
    static var talk: String { String(localized: "liveBuild.side.talk", defaultValue: "Talk", bundle: .module) }
    static var app: String { String(localized: "liveBuild.side.app", defaultValue: "App", bundle: .module) }
    static var close: String { String(localized: "liveBuild.close", defaultValue: "Close Live Build", bundle: .module) }
    static var reload: String { String(localized: "liveBuild.reload", defaultValue: "Reload App", bundle: .module) }
    static var working: String { String(localized: "liveBuild.working", defaultValue: "Working…", bundle: .module) }
    static var emptyTitle: String { String(localized: "liveBuild.empty.title", defaultValue: "Your app shows here", bundle: .module) }
    static var emptyMessage: String {
        String(localized: "liveBuild.empty.message", defaultValue: "Ask the agent to start it and open it, or enter its address.", bundle: .module)
    }
    static var open: String { String(localized: "liveBuild.open", defaultValue: "Open", bundle: .module) }
    static var answerInChat: String { String(localized: "liveBuild.answerInChat", defaultValue: "Answer in Chat", bundle: .module) }
    static func offline(_ mac: String) -> String {
        String(format: String(localized: "liveBuild.offline", defaultValue: "%@ is offline", bundle: .module), mac)
    }
}
#endif
