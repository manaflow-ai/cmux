public import AppKit

/// A live browser page and its toolbar state. A pane's browser tabs share one chrome (`BrowserPaneChrome`, #32909
/// step B): the host writes the tab's hooks and per-tab presentation to `state`, never to a chrome, and reads the
/// chrome that shows the tab now from `chrome` (nil while its pane shows another tab).
public final class BrowserEntry {
    public let tab: any BrowserTab
    public let state = BrowserChromeTabState()
    @MainActor public var chrome: BrowserChromeView? { state.chrome }
    /// The id of the tab this page shows, as the daemon, the focus model and the tab cache name it: the
    /// cache's key (`state.tabKey`), not the page's own id, which a person's new tab keeps from its stand-in
    /// (`pending_tab_…`) after it moves to the daemon tab, and an adopted popup's page never shares.
    @MainActor public var key: String { state.tabKey ?? tab.id.rawValue }
    /// Owns the chrome's (weak) Extensions menu handler.
    public var extensionMenuHandler: (any ExtensionMenuHandling)?

    // No isolated-deinit hop inside an action's task-local scope (cx-t7hu).
    nonisolated deinit {
        BrowserTabRetirement(tab: tab, state: state).retire()
    }

    @MainActor
    public init(tab: any BrowserTab, suggestionEngine: OmniboxSuggestionEngine = OmniboxSuggestionEngine(),
                history: (any BrowserHistoryStore)? = nil) {
        self.tab = tab
        state.suggestionEngine = suggestionEngine
        // Its loads are recorded from the start, shown or not. It follows before history is set: a page already
        // finished when installed (a restored one, marked by the cache right after) is not a new visit (as before).
        state.loads.follow(tab)
        state.history = history
    }

    /// The state this entry's omnibar shows now: its held waking address while a woken or recreated page
    /// still reports none, else the page's current state.
    @MainActor public var effectiveState: BrowserTabState {
        let live = tab.state
        let held = chrome != nil ? chrome?.wakingAddress : state.wakingAddress
        return BrowserWakingAddress.shownState(for: live, holding: held)
    }

    /// The address this entry shows now (`BrowserChromeView.omnibarURL(for: effectiveState)`).
    @MainActor public var effectiveURL: URL? {
        BrowserChromeView.omnibarURL(for: effectiveState)
    }

    /// A window's focus moved: `focusedTab` is the key of the browser tab that has its keyboard (nil when a
    /// terminal, chat, Home or the sidebar has it) and `key` is this tab's. A tab shown in another window keeps
    /// what that window's focus gave it; a tab shown nowhere does not have the keyboard.
    @MainActor public func followKeyboard(focusedTab: String?, key: String, window: NSWindow?) {
        guard let shownIn = chrome?.window else { state.hasKeyboard = false; return }
        if shownIn === window { state.hasKeyboard = key == focusedTab }
    }

    public func close() {
        BrowserTabRetirement(tab: tab, state: state).retire()
    }
}

extension BrowserEntry: BrowserLiveTabEntry {
    public var egressChromeState: any BrowserEgressChromeState { state }
    public var renderChromeView: NSView? { chrome }
}

extension BrowserChromeTabState: BrowserEgressChromeState {}
