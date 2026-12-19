public import Foundation

/// The result of one reducer step.
public nonisolated struct OmnibarTransition: Equatable, Sendable {
    public var state: OmnibarState
    public var effects: [OmnibarEffect]
    /// The input was consumed. For keys, false means the field editor runs
    /// its default (caret movement, focus traversal, IME handling).
    public var handled: Bool
}

/// The omnibar state machine: `(state, input) -> (state, effects)`, pure.
/// Rules are in plans/cmux-next/focus.md, section "Omnibar"; each input's
/// handling is in this file and its `+Editing` and `+Popup` extensions.
public nonisolated enum OmnibarReducer {
    public static func reduce(_ state: OmnibarState, _ input: OmnibarInput, resolver: OmniboxResolver) -> OmnibarTransition {
        var step = OmnibarStep(state: state, resolver: resolver)
        step.handle(input)
        return OmnibarTransition(state: step.state, effects: step.effects, handled: step.handled)
    }

    /// Undo entries kept per editing session.
    static let undoLimit = 100
}

/// One reducer step: the state being built and the effects it asks for.
nonisolated struct OmnibarStep {
    var state: OmnibarState
    var effects: [OmnibarEffect] = []
    var handled = true
    let resolver: OmniboxResolver

    mutating func handle(_ input: OmnibarInput) {
        switch input {
        case .focusGained(let source): focusGained(source)
        case .focusLost: focusLost()
        case .fieldChanged(let field, let kind): fieldChanged(field, kind)
        case .key(let pressed): key(pressed)
        case .fieldMouseDown(let clicks, let button, let word): fieldMouseDown(clicks, button, word: word)
        case .fieldMouseDragged: state.mouse?.dragged = true
        case .fieldMouseUp: fieldMouseUp()
        case .rowHover(let row, let pointer): rowHover(row, pointer: pointer)
        case .rowClick(let row, let disposition): rowClick(row, disposition)
        case .popupScroll: break // at most 8 rows: the card never scrolls, the wheel is swallowed
        case .suggestions(let generation, let rows): suggestionsArrived(rows, generation: generation)
        case .moreSuggestions(let generation, let rows, let capacity): moreSuggestionsArrived(rows, generation: generation, capacity: capacity)
        case .pageURLChanged(let url): pageURLChanged(url)
        case .revert: revert()
        case .showFullURLsChanged(let full): showFullURLsChanged(full)
        case .searchEngineChanged: if state.phase == .editing { refreshSuggestions(keepSelection: true) }
        case .pasteAndGo(let text): pasteAndGo(text)
        case .dropped(let text): dropped(text)
        }
    }

    // MARK: Focus

    mutating func focusGained(_ source: OmnibarInput.FocusSource) {
        switch state.phase {
        case .idle, .committing: beginFocus(source)
        case .focused, .editing: break
        }
    }

    /// Focus arrived: the URL all selected, or the text left behind when
    /// focus last moved away, all selected. Keyboard focus
    /// (Cmd-L) shows the full URL (Chromium `OmniboxViewViews::SetFocus` calls
    /// `OmniboxEditModel::Unelide`); a click or a programmatic focus keeps
    /// the steady-state text until the selection changes.
    mutating func beginFocus(_ source: OmnibarInput.FocusSource) {
        let retained = state.retainedText ?? ""
        let saved = state.savedSelection
        state.retainedText = nil
        state.savedSelection = nil
        state.popup = .init()
        state.undo = []
        state.redo = []
        state.lastEditKind = nil
        state.doubleClickWord = nil
        if retained.isEmpty {
            state.editHasPaste = false
            state.phase = .focused
            state.elided = source != .keyboard && state.canElide
            state.edit = .init(selection: Self.all(state.fieldText))
        } else {
            state.phase = .editing
            state.elided = false
            // Chromium `OmniboxViewViews::OnFocus` restores the saved selection; a click
            // (`select_all_on_mouse_release_`) and Cmd-L (`SetFocus(true)`) select all.
            let selection = source == .programmatic ? saved.map { OmnibarRules.clamped($0, length: OmnibarRules.length(retained)) } : nil
            state.edit = .init(userText: retained, selection: selection ?? Self.all(retained), suppressCompletion: true)
        }
        // AppKit makes the field first responder before it forwards the
        // press: remember that this focus belongs to a click.
        if source == .mouse, state.mouse == nil {
            state.mouse = .init(pressed: false, clickCount: 0, button: .left, selectAllOnRelease: true)
        }
        effects.append(.began)
        if source == .mouse || source == .keyboard {
            query()
        }
    }

    mutating func focusLost() {
        let wasFocused = state.hasFocus
        if state.keyword != nil {
            // The session's text means nothing without its keyword.
            leaveKeyword(restoreText: false)
            state.edit = .init()
        }
        if state.phase == .editing {
            // Chromium `OmniboxViewViews::HandleLogicalBlur`: typed text
            // (including any shown inline completion or arrowed row) stays in
            // the field unless empty or equal to the permanent display text.
            let text = state.fieldText
            state.retainedText = text.isEmpty || text == state.displayText ? nil : text
            state.savedSelection = state.retainedText == nil ? nil
                : OmnibarRules.clamped(state.edit.selection, length: OmnibarRules.length(text))
        }
        state.phase = .idle
        endSession()
        if wasFocused { effects.append(.ended(.blur)) }
    }

    /// Clears everything that lives only while the field has focus.
    mutating func endSession() {
        state.edit = .init()
        closePopup()
        state.elided = false
        state.mouse = nil
        state.doubleClickWord = nil
        state.undo = []
        state.redo = []
        state.lastEditKind = nil
    }

    // MARK: Page and commit

    mutating func pageURLChanged(_ url: URL?) {
        guard url != state.pageURL else { return }
        let first = state.pageURL == nil
        state.pageURL = url
        switch state.phase {
        case .idle:
            // A navigation supersedes text left behind by an earlier blur. A tab's first address is not one: the
            // person typed before the page reported it, and the focus that left while the tab was made comes back.
            guard !first else { break }
            state.retainedText = nil
            state.savedSelection = nil
        case .focused:
            // Chromium `OmniboxViewViews::Update`: new permanent text while the
            // user has not typed reverts to the display text, all selected.
            state.elided = state.canElide
            state.edit = .init(selection: Self.all(state.fieldText))
            state.doubleClickWord = nil
        case .editing:
            break // never overwrite what the user typed; Escape reverts to the new URL
        case .committing:
            state.phase = .committing(display: url)
        }
    }

    /// The full-URL setting changed: the resting text follows it; a focused
    /// field that showed the elided URL shows the full one, all selected.
    mutating func showFullURLsChanged(_ full: Bool) {
        guard state.showsFullURLs != full else { return }
        state.showsFullURLs = full
        if state.phase == .focused, state.elided, !state.canElide {
            state.elided = false
            state.edit = .init(selection: Self.all(state.fieldText))
        }
    }

    /// Chromium `LocationBarView::Revert` / `OmniboxViewViews::RevertAll`:
    /// discards uncommitted edits, closes the popup and shows the page's URL.
    mutating func revert() {
        leaveKeyword(restoreText: false)
        state.retainedText = nil
        state.savedSelection = nil
        state.editHasPaste = false
        closePopup()
        state.generation &+= 1
        effects.append(.cancelQuery)
        state.undo = []
        state.redo = []
        state.lastEditKind = nil
        state.mouse = nil
        state.doubleClickWord = nil
        if state.hasFocus {
            state.phase = .focused
            state.elided = state.canElide
            state.edit = .init(selection: Self.all(state.fieldText))
        } else {
            state.phase = .idle
            state.edit = .init()
            state.elided = false
        }
    }

    mutating func pasteAndGo(_ text: String) {
        // The view commits marked text first; never commit around the IME.
        guard !state.isComposing else {
            handled = false
            return
        }
        let trimmed = OmnibarRules.sanitizedForPaste(text).trimmingCharacters(in: .whitespaces)
        if openCmuxLink(trimmed, .currentTab) { return }
        guard !trimmed.isEmpty, let url = resolver.destination(for: trimmed)?.url else {
            effects.append(.beep)
            return
        }
        leaveKeyword(restoreText: false)
        commit(url, .currentTab)
    }

    /// `OmniboxViewViews::PerformDrop`: the dropped text replaces the box's text (`SetUserText`),
    /// all selected; it loads nothing. Whitespace collapses (`CollapseWhitespace`) and
    /// `javascript:` is stripped (`omnibox::StripJavascriptSchemas`).
    mutating func dropped(_ text: String) {
        guard state.hasFocus, !state.isComposing else {
            handled = false
            return
        }
        let cleaned = OmnibarRules.droppedText(text)
        guard !cleaned.isEmpty else {
            handled = false
            return
        }
        leaveKeyword(restoreText: false)
        state.phase = .editing
        state.elided = false
        state.popup = .init()
        state.edit = .init(userText: cleaned, selection: Self.all(cleaned), suppressCompletion: true)
        state.lastEditKind = nil
        state.editHasPaste = true
        query()
    }

    mutating func openCmuxLink(_ text: String, _ disposition: OmnibarInput.Disposition) -> Bool {
        guard BrowserURLResolver.containsCmuxLink(text) else { return false }
        finishLocalNavigation(.cmuxLink(text, background: disposition == .newBackgroundTab))
        return true
    }

    mutating func finishLocalNavigation(_ reason: OmnibarEndReason) {
        leaveKeyword(restoreText: false)
        state.phase = .idle
        state.retainedText = nil
        state.savedSelection = nil
        state.editHasPaste = false
        endSession()
        effects.append(.cancelQuery)
        effects.append(.ended(reason))
    }

    /// Loads `url` and ends editing; background-tab opens leave the omnibar
    /// session intact (Chromium `OmniboxEditModel::OpenMatch`).
    mutating func commit(_ url: URL, _ disposition: OmnibarInput.Disposition) {
        if openCmuxLink(url.absoluteString, disposition) { return }
        if disposition == .newBackgroundTab {
            state.generation &+= 1
            effects.append(.cancelQuery)
            effects.append(.openedInBackground(url))
            return
        }
        let here = disposition == .currentTab
        if here { state.pageURL = url }
        state.phase = .committing(display: state.pageURL)
        state.retainedText = nil
        state.savedSelection = nil
        state.editHasPaste = false
        endSession()
        effects.append(.cancelQuery)
        effects.append(.ended(here ? .commit(url) : .open(url, disposition)))
    }

    var commitDestination: URL? { state.commitDestination(using: resolver) }

    // MARK: Suggestions

    /// Asks for rows for the typed text, or zero-prefix recent rows when focused with no query.
    mutating func query() {
        if let keyword = state.keyword { return keywordQuery(keyword) }
        guard state.hasFocus else {
            closePopup()
            effects.append(.cancelQuery)
            return
        }
        let text = state.phase == .editing ? state.edit.userText : ""
        state.generation &+= 1
        effects.append(.query(generation: state.generation, text: text))
    }

    /// The visible rows no longer match the text: keep them on screen until
    /// fresh ones arrive, but Enter no longer picks them. After an edit the
    /// highlight returns to the default row (the field shows the typed
    /// text); `keepSelection` keeps an arrowed row (engine switch).
    mutating func refreshSuggestions(keepSelection: Bool = false) { // perf-hot: 2ms omnibar-key (every typed key)
        if !state.popup.rows.isEmpty {
            state.popup.stale = true
            if !keepSelection {
                state.popup.selected = state.isZeroPrefix ? nil : 0
                state.popup.hover = nil
                state.popup.source = .keyboard
            }
        }
        query()
    }

    mutating func closePopup() {
        state.popup = .init()
    }

    static func all(_ text: String) -> NSRange { NSRange(location: 0, length: OmnibarRules.length(text)) }
    static func caretAtEnd(_ text: String) -> NSRange { NSRange(location: OmnibarRules.length(text), length: 0) }
}

nonisolated extension OmnibarState {
    /// Where Enter goes now, nil when the text resolves to nothing.
    func commitDestination(using resolver: OmniboxResolver) -> URL? {
        switch phase {
        case .focused:
            if let selected = popup.selected, popup.rows.indices.contains(selected), !popup.stale {
                return popup.rows[selected].url
            }
            let text = permanentText
            return text.isEmpty ? nil : resolver.destination(for: text)?.url
        case .editing:
            if let selected = popup.selected, popup.rows.indices.contains(selected), selected > 0 || !popup.stale {
                return popup.rows[selected].url
            }
            return resolver.destination(for: fieldText)?.url
        case .idle, .committing:
            return nil
        }
    }

    /// What the user sees as their text: the arrowed row's text, else what
    /// they typed without the inline completion.
    var visibleUserText: String {
        if let selected = popup.selected, popup.rows.indices.contains(selected),
           selected > 0 || isZeroPrefix {
            return OmnibarRules.fillText(for: popup.rows[selected])
        }
        return edit.userText
    }
}
