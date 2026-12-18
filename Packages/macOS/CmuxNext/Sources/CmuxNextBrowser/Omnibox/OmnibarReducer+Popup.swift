import Foundation

/// Keys, the suggestion rows (keyboard and mouse), and async results.
nonisolated extension OmnibarStep {
    mutating func key(_ key: OmnibarInput.Key) {
        // A focus from a click whose press never came: keys end it.
        if state.mouse?.pressed == false { state.mouse = nil }
        switch key {
        case .up: move(-1, reopenIfClosed: true)
        case .down: move(1, reopenIfClosed: true)
        case .pageUp: jump(toFirst: true)
        case .pageDown: jump(toFirst: false)
        case .tab: if !startKeywordOnTab() { move(1, reopenIfClosed: false) }
        case .backTab: move(-1, reopenIfClosed: false)
        case .enter(let disposition): enter(disposition)
        case .enterAddingTLD(let disposition): enterAddingTLD(disposition)
        case .escape: escape()
        case .selectAll: selectAll()
        case .focusLocation: focusLocation()
        case .home(let extend): home(extend: extend)
        case .deleteSuggestion: deleteSuggestion()
        case .undo: undo(redo: false)
        case .redo: undo(redo: true)
        case .backspaceAtStart: backspaceAtStart()
        case .searchWithDefaultEngine: searchWithDefaultEngine()
        }
    }

    /// Up/Down and Tab/Shift-Tab cycle through open rows, wrapping at both ends
    /// as Chromium's omnibox does (`OmniboxPopupSelection::GetNextSelection`).
    /// Pressing Up/Down while editing with a closed popup re-queries to reopen it
    /// (`OmniboxEditModel::MaybeStartQueryForPopup`).
    private mutating func move(_ delta: Int, reopenIfClosed: Bool) {
        guard state.hasFocus, !state.isComposing else {
            handled = false
            return
        }
        guard state.isPopupOpen else {
            if reopenIfClosed, state.phase == .editing, state.keyword == nil,
               !state.edit.userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                query()
                return
            }
            handled = false
            return
        }
        let count = state.popup.rows.count
        guard let current = state.popup.highlighted else {
            select(delta > 0 ? 0 : count - 1)
            return
        }
        let next = current + delta
        select(((next % count) + count) % count)
    }

    /// PageUp/PageDown jump to the first or last suggestion row
    /// (Chromium `OmniboxEditModel::OnUpOrDownPressed` with `page = true`).
    private mutating func jump(toFirst: Bool) {
        guard state.isPopupOpen, !state.isComposing else {
            handled = false
            return
        }
        select(toFirst ? 0 : state.popup.rows.count - 1)
    }

    /// The keyboard highlight moves to `row`; the field shows its text.
    mutating func select(_ row: Int) {
        state.popup.selected = row
        state.popup.hover = nil
        state.popup.source = .keyboard
        state.lastEditKind = nil
        if row > 0 || state.isZeroPrefix {
            state.edit.selection = Self.caretAtEnd(state.fieldText)
        } else if state.edit.inlineCompletion.isEmpty {
            state.edit.selection = Self.caretAtEnd(state.edit.userText)
        } else {
            state.edit.selection = state.completionRange
        }
    }

    private mutating func enter(_ disposition: OmnibarInput.Disposition) {
        guard state.hasFocus, !state.isComposing else {
            // No focus: the field editor outlived editing; IME: the input
            // method commits the composition.
            handled = false
            return
        }
        if state.phase == .editing, openCmuxLink(state.edit.userText, disposition) { return }
        if state.keyword != nil { return commitKeyword(keywordCommitText, disposition) }
        if let row = chosenRow, row.kind == .switchToTab, let key = row.tabKey { return switchToTab(row, key: key, disposition) }
        if let row = chosenRow, row.kind == .answer { return effects.append(.copyAnswer(row.content ?? row.title)) }
        if let fixed = typoFixedDestination {
            effects.append(.hostTypoFixed(typedHost: fixed.typedHost))
            effects.append(.typedNavigation(fixed.url))
            noteHTTPSUpgrade(fixed.url, disposition)
            return commit(fixed.url, disposition)
        }
        guard let destination = commitDestination else {
            effects.append(.beep)
            return
        }
        if let typed = typedDestination, typed == destination {
            effects.append(.typedNavigation(typed))
            if OmnibarRules.isHTTPSUpgrade(of: state.fieldText, to: typed, resolver: resolver.urlResolver) { noteHTTPSUpgrade(typed, disposition) }
        }
        commit(destination, disposition)
    }

    /// A typed https upgrade loading in this tab may fall back to http.
    private mutating func noteHTTPSUpgrade(_ url: URL, _ disposition: OmnibarInput.Disposition) {
        guard disposition == .currentTab, url.scheme?.lowercased() == "https" else { return }
        effects.append(.typedHTTPSUpgrade(url))
    }

    /// Control-Enter (Chromium `OmniboxEditModel::OnControlKeyChanged`,
    /// `AutocompleteInput` desired TLD "com"): a bare host without a dot (typed
    /// text or an arrowed search row) gets `www.` and `.com`, keeping its path.
    /// Keyword sessions, calculator answers, and anything else commit as Enter.
    private mutating func enterAddingTLD(_ disposition: OmnibarInput.Disposition) {
        guard state.hasFocus, !state.isComposing else {
            handled = false
            return
        }
        if state.phase == .editing, openCmuxLink(state.edit.userText, disposition) { return }
        if let row = chosenRow, row.kind == .answer || row.kind == .switchToTab {
            return enter(disposition)
        }
        let arrowed = state.popup.selected.map { $0 > 0 || state.isZeroPrefix } ?? false
        let source = arrowed ? state.fieldText : state.edit.userText
        guard state.keyword == nil, state.phase == .editing || arrowed,
              let url = OmnibarRules.desiredTLDURL(for: source, resolver: resolver.urlResolver) else {
            return enter(disposition)
        }
        effects.append(.typedNavigation(url))
        noteHTTPSUpgrade(url, disposition)
        commit(url, disposition)
    }

    /// Chromium `OmniboxEditModel::OnEscapeKeyPressed`, one step per press:
    /// an arrowed row reverts to the typed text; else an open card closes;
    /// else the text reverts to the page URL (display text, all selected;
    /// Cmd-Z brings typed text back), and when the user had not typed,
    /// focus returns to the page in the same press.
    private mutating func escape() {
        guard state.hasFocus, !state.isComposing else {
            handled = false
            return
        }
        if state.isZeroPrefix, let selected = state.popup.selected, state.popup.rows.indices.contains(selected) {
            state.popup.selected = nil
            state.popup.hover = nil
            state.popup.source = .keyboard
            state.edit.selection = state.phase == .focused ? Self.all(state.fieldText) : Self.caretAtEnd(state.edit.userText)
            return
        }
        if state.phase == .editing, let selected = state.popup.selected, selected > 0, state.popup.rows.indices.contains(selected) {
            // RevertTemporaryTextAndPopup: back to the default row.
            select(0)
            return
        }
        if state.isPopupOpen {
            closePopup()
            // Results of the query in flight must not reopen the card.
            state.generation &+= 1
            effects.append(.cancelQuery)
            return
        }
        // Escape ends a keyword session and reverts.
        leaveKeyword(restoreText: false)
        let wasEditing = state.phase == .editing
        if wasEditing { pushUndo() }
        state.editHasPaste = false
        state.phase = .focused
        state.elided = state.canElide
        state.edit = .init(selection: Self.all(state.fieldText))
        state.lastEditKind = nil
        closePopup()
        effects.append(.cancelQuery)
        if !wasEditing {
            state.phase = .idle
            endSession()
            effects.append(.ended(.cancel))
        }
    }

    /// Shift-Delete: `TryDeletingPopupLine` on the keyboard-selected row.
    /// Only history rows can be deleted; otherwise the field deletes forward.
    private mutating func deleteSuggestion() {
        guard state.isPopupOpen, !state.isComposing, let line = state.popup.selected,
              state.popup.rows.indices.contains(line), state.popup.rows[line].kind == .history else {
            handled = false
            return
        }
        let url = state.popup.rows[line].url
        state.popup.rows.remove(at: line)
        // The query in flight may still return the deleted row.
        state.generation &+= 1
        effects.append(.cancelQuery)
        effects.append(.deleteSuggestion(url))
        if line == 0 { state.edit.inlineCompletion = "" }
        guard !state.popup.rows.isEmpty else {
            closePopup()
            state.edit.selection = Self.caretAtEnd(state.edit.userText)
            return
        }
        select(min(line, state.popup.rows.count - 1))
    }

    // MARK: Results

    mutating func suggestionsArrived(_ rows: [BrowserSuggestion], generation: UInt64) {
        // Only the latest query counts; anything else is stale.
        guard generation == state.generation, state.hasFocus else { return }
        if state.isZeroPrefix {
            if let selected = state.popup.selected, state.popup.rows.indices.contains(selected) {
                let chosen = state.popup.rows[selected]
                guard let index = rows.firstIndex(where: { $0.url == chosen.url }) else { return }
                state.popup.rows = rows
                state.popup.selected = index
                state.popup.stale = false
                return
            }
            guard !rows.isEmpty else {
                closePopup()
                return
            }
            let wasOpen = !state.popup.rows.isEmpty
            state.popup.rows = rows
            state.popup.selected = nil
            state.popup.hover = nil
            state.popup.source = .keyboard
            state.popup.stale = false
            if !wasOpen { state.popup.pointer = nil }
            return
        }
        if let selected = state.popup.selected, selected > 0, state.popup.rows.indices.contains(selected) {
            // The user is arrowing through rows: keep their row, or keep the
            // rows they are looking at when it is gone.
            let chosen = state.popup.rows[selected]
            guard let index = rows.firstIndex(where: { $0.url == chosen.url }), index > 0 else { return }
            state.popup.rows = rows
            state.popup.selected = index
            state.popup.stale = false
            return
        }
        var rows = rows
        let text = state.edit.userText
        let atEnd = state.edit.selection == Self.caretAtEnd(text)
            || (!state.edit.inlineCompletion.isEmpty && state.edit.selection == state.completionRange)
        let mayComplete = !state.isComposing && !state.edit.suppressCompletion && atEnd
        state.edit.inlineCompletion = ""
        if mayComplete,
           let index = rows.firstIndex(where: { OmnibarRules.inlineCompletion(for: $0, typed: text) != nil }),
           let completion = OmnibarRules.inlineCompletion(for: rows[index], typed: text) {
            // The completed row becomes the default match.
            rows.insert(rows.remove(at: index), at: 0)
            state.edit.inlineCompletion = completion
            state.edit.selection = state.completionRange
        } else if mayComplete {
            state.edit.selection = Self.caretAtEnd(text)
        }
        guard !rows.isEmpty else {
            closePopup()
            return
        }
        let wasOpen = !state.popup.rows.isEmpty
        state.popup.rows = rows
        state.popup.selected = 0
        state.popup.hover = nil
        state.popup.source = .keyboard
        state.popup.stale = false
        if !wasOpen { state.popup.pointer = nil }
    }

    // MARK: Mouse over rows

    /// Hover highlights a row only after the pointer actually moved, so a
    /// card opening under a resting pointer never steals the keyboard
    /// highlight.
    mutating func rowHover(_ row: Int?, pointer: CGPoint) {
        guard state.isPopupOpen, state.popup.pointer != pointer else { return }
        let first = state.popup.pointer == nil
        state.popup.pointer = pointer
        guard !first else { return }
        // The card reports no row only once the pointer leaves it (`OmniboxSuggestionPanel`): moving between rows
        // never clears the hover, so it never flashes the keyboard's row (Lucas 2026-11-14).
        if let row, state.popup.rows.indices.contains(row) {
            state.popup.hover = row
            state.popup.source = .mouse
        } else {
            state.popup.hover = nil
        }
    }

    mutating func rowClick(_ row: Int, _ disposition: OmnibarInput.Disposition) {
        // The view commits marked text first; never commit around the IME.
        guard state.isPopupOpen, state.popup.rows.indices.contains(row), !state.isComposing else {
            handled = false
            return
        }
        if state.phase == .editing, openCmuxLink(state.edit.userText, disposition) { return }
        if state.keyword != nil { return commitKeyword(OmnibarRules.fillText(for: state.popup.rows[row]), disposition) }
        let chosen = state.popup.rows[row]
        if chosen.kind == .switchToTab, let key = chosen.tabKey { return switchToTab(chosen, key: key, disposition) }
        if chosen.kind == .answer { return effects.append(.copyAnswer(chosen.content ?? chosen.title)) }
        commit(chosen.url, disposition)
    }
}
