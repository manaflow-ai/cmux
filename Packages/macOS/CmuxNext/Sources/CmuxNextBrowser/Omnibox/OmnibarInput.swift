public import Foundation

/// Every event the omnibar reacts to, from the keyboard, the mouse, the
/// focus coordinator, the suggestion engine and the page.
public nonisolated enum OmnibarInput: Equatable, Sendable {
    /// What the field editor holds right now.
    public struct Field: Equatable, Sendable {
        public var text: String
        public var selection: NSRange
        public var marked: NSRange?

        public init(text: String, selection: NSRange, marked: NSRange? = nil) {
            self.text = text
            self.selection = selection
            self.marked = marked
        }
    }

    /// Where a commit opens.
    public enum Disposition: Equatable, Sendable {
        case currentTab
        /// Cmd-Enter or Cmd-click: a background tab.
        case newBackgroundTab
        /// Option-Enter, Shift-Cmd-Enter.
        case newForegroundTab
        /// Shift-Enter.
        case newWindow
    }

    public enum Key: Equatable, Sendable {
        case up, down, pageUp, pageDown, tab, backTab
        case enter(Disposition)
        /// Control-Enter: a bare word gets `www.` and `.com`
        /// (`example` loads `https://www.example.com`); other text
        /// commits as Enter does (Chromium's desired TLD).
        case enterAddingTLD(Disposition)
        case escape
        /// Cmd-A (the field editor's `selectAll:`). Never unelides.
        case selectAll
        /// Cmd-L while the field already has focus (Chromium
        /// `OmniboxViewViews::SetFocus(is_user_initiated=true)`): the full
        /// URL, all selected.
        case focusLocation
        /// The Home key (`scrollToBeginningOfDocument:`; Shift-Home extends).
        /// Unelides even from select-all (Chromium `UnelisionGesture::kHomeKeyPressed`).
        case home(extend: Bool)
        /// Shift-Delete (forward delete): removes the highlighted history row
        /// (Chromium `OmniboxEditModel::TryDeletingPopupLine`).
        case deleteSuggestion
        case undo, redo
        /// Backspace with the caret at the start of the text: leaves an
        /// extension keyword session (not handled outside one).
        case backspaceAtStart
        /// Opt-Cmd-F (Chrome's Search the Web, `IDC_FOCUS_SEARCH`): while
        /// focused, a keyword session of the default search engine, empty.
        case searchWithDefaultEngine
    }

    public enum FocusSource: Equatable, Sendable { case mouse, keyboard, programmatic }

    public enum MouseButton: Equatable, Sendable { case left, right }

    // Focus (AppKit responder changes the FocusCoordinator caused or saw).
    case focusGained(FocusSource)
    case focusLost

    /// The field editor changed. `kind` is set for a text edit (typing,
    /// deletion, paste, cut, IME composition) and nil for a selection-only
    /// change (caret move, click or drag selection, Cmd-A). Typing the next
    /// character of a selected inline completion is an edit with unchanged text.
    case fieldChanged(Field, OmnibarState.EditKind?)

    /// A key the field editor forwards before its own handling.
    case key(Key)

    // Mouse in the field. `word` is the word range under the pointer in the
    // text the field shows at the press (the field editor's word granularity);
    // the machine uses it to fix the second click of a double-click that
    // follows an unelision (Chromium crbug.com/40693090).
    case fieldMouseDown(clickCount: Int, button: MouseButton = .left, word: NSRange? = nil)
    /// The pointer moved past the drag threshold while the press was down
    /// (Chromium `OnMouseDragged` past `ExceededDragThreshold`): the press is
    /// a drag, so a focusing click keeps what it selected.
    case fieldMouseDragged
    case fieldMouseUp

    // Mouse over suggestion rows. `row` nil: the pointer left the rows.
    case rowHover(row: Int?, pointer: CGPoint)
    case rowClick(row: Int, Disposition)
    case popupScroll

    /// Results of the query with `generation`.
    case suggestions(generation: UInt64, rows: [BrowserSuggestion])
    /// Late (phase B) rows of the query with `generation`, merged into the
    /// card without moving what is on screen (`OmniboxMerge`).
    case moreSuggestions(generation: UInt64, rows: [BrowserSuggestion], capacity: Int)

    case pageURLChanged(URL?)
    /// Reverts uncommitted edits and closes the popup (Chromium
    /// `LocationBarView::Revert` on Reload, Back and Forward).
    case revert
    /// `browser.omnibar.showFullURLs` changed (`OmnibarState.showsFullURLs`).
    case showFullURLsChanged(Bool)

    /// Whether reducing this input may match an extension omnibox keyword (``.fieldChanged(_, .insert)`` or ``.key(.tab)``).
    /// Non-keyword inputs (focus, URL change, search-engine change, suggestions) skip the synchronous Chromium extension
    /// keyword query so opening or focusing a browser tab never blocks the main thread on `cmux_shim_omnibox_keywords`.
    var mayMatchExtensionKeyword: Bool {
        switch self {
        case .fieldChanged(_, .insert?), .key(.tab): true
        default: false
        }
    }
    case searchEngineChanged
    case pasteAndGo(String)
    /// A URL or text dropped on the focused omnibar (Chromium
    /// `OmniboxViewViews::PerformDrop`): it replaces the text, all selected.
    case dropped(String)
}

/// Side effects the reducer asks for. `OmnibarController` runs them after
/// the reducer returns, never inside it.
public nonisolated enum OmnibarEffect: Equatable, Sendable {
    /// Ask the suggestion engine for `text`; answer with `.suggestions`.
    case query(generation: UInt64, text: String)
    case cancelQuery
    case beep
    /// Public editing boundaries (`OmnibarEvent`). The chrome loads a commit
    /// and hands focus back to the page through the focus coordinator.
    case began
    case ended(OmnibarEndReason)
    /// Cmd-Return, Option-Shift-Return, Cmd-click or middle-click: opens `url`
    /// in a background tab while the omnibar keeps focus, text and popup.
    case openedInBackground(URL)
    /// Background-tab commit inside an extension keyword session: the session
    /// stays active while the extension opens in the background.
    case keywordOpenedInBackground(extensionID: String, text: String)
    /// Shift-Delete removed this history row: forget the page.
    case deleteSuggestion(URL)
    /// Enter loaded the typed text as a URL (what-you-typed or its inline
    /// completion): the visit counts as typed (Chromium `PAGE_TRANSITION_TYPED`).
    case typedNavigation(URL)
    /// Enter loads typed text without a scheme over https (`example.com`):
    /// if https cannot connect, the chrome loads it once over http
    /// (`HTTPSUpgradeFallback`, Chrome's HTTPS-Upgrades fallback).
    case typedHTTPSUpgrade(URL)
    /// Enter fixed a top-level-domain typo in this typed host
    /// (`HostTypoFixup`): remember it, so typing it again loads it as typed.
    case hostTypoFixed(typedHost: String)
    /// Enter or a click on a calculator row: copy this answer.
    case copyAnswer(String)
    /// An extension keyword session started (`chrome.omnibox.onInputStarted`).
    case keywordStarted(extensionID: String)
    /// The session's text changed; answer with `.suggestions(generation:)`.
    case keywordInput(extensionID: String, text: String, generation: UInt64)
    /// The session ended without Enter (`onInputCancelled`).
    case keywordEnded(extensionID: String)
}
