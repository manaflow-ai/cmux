import AppKit
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTerminal
import CmuxNextFocus
import CmuxNextFocusUI

// Resolution (plans/cmux-next/keybindings.md section 4): a key-down to its
// binding table winner, before the tier check. The table holds the Ghostty
// keybinds too (GHOSTTY-CONFIG order: cmux.json > the user's Ghostty keybinds
// > cmux defaults > Ghostty keybinds as a fallback).
extension KeyRouter {
    typealias Candidate = KeyBindingCandidate

    /// Option normally types text. Only let an explicit tab binding take the key,
    /// using the same window, input method and tier checks as the dry run.
    func routesOptionTab(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard Shortcut.isOptionDigit(event), let window, case (let controller?, .content) = focus(for: window) else { return false }
        let focus = controller.focus.currentState()
        let facts = facts(in: window, controller: controller)
        guard case .run(let tab) = decide(event, focus: focus, keyWindow: .content, facts: facts) else { return false }
        decided.add(event)
        DebugTabSwitch.handling(input: event.timestamp) {
            run(tab, context: keyContext(for: focus, facts: facts), window: controller.state.id)
        }
        return true
    }

    /// The winning binding for a key-down in `context`: its characters, then
    /// its unshifted key ("}" or "]" for Shift-]).
    /// `ghostty: false` leaves the Ghostty entries out (a browser chord in
    /// a browser context, which never runs a Ghostty keybind).
    func resolve(_ event: NSEvent, context: KeyContext, ghostty: Bool = true) -> KeyBinding? {
        let table = RegistryKeyBindings(registry).table
        let bits = context.bits
        let accepts = Self.acceptsEntry(ghostty: ghostty, codeEditor: bits.contains(.codeEditorFocused), editsText: context.editsText)
        for shortcut in registry.shortcuts(for: event) {
            if let winner = table.resolve([shortcut], in: context, isRunnable: { [registry] in RegistryKeyBindings(registry).canPerform($0, in: bits) },
                                          accepts: accepts).winner {
                return winner
            }
        }
        return nil
    }

    /// Which table entries may win a key. `ghostty: false` drops every Ghostty entry (a browser
    /// chord in a browser context). In the code editor (`codeEditor`) Ghostty's own default
    /// keybinds (`.ghosttyFallback`) never win: they are a terminal's defaults, and they took the
    /// editor's keys after the cmux defaults stepped aside (R127): Cmd-D split the pane instead of
    /// adding the next match, Cmd-Opt-Up/Down moved focus instead of adding a cursor. A keybind the
    /// user wrote in their Ghostty config (`.ghostty`) still wins, as everywhere (`KeyContext.editsText`).
    nonisolated static func acceptsEntry(ghostty: Bool, codeEditor: Bool, editsText: Bool = false) -> @Sendable (KeyBinding) -> Bool {
        { entry in
            if !ghostty, entry.source.isGhostty { return false }
            if entry.source == .ghosttyFallback, codeEditor || (editsText && entry.isTextUndoChord) { return false }
            return true
        }
    }

    /// The candidate for a key-down in a window with `focus` (no chord).
    func candidate(for event: NSEvent, focus: FocusState, facts: Facts = Facts()) -> Candidate? {
        candidate(for: event, context: keyContext(for: focus, facts: facts), focus: focus)
    }

    func candidate(for event: NSEvent, context: KeyContext, focus: FocusState) -> Candidate? {
        guard let winner = resolve(event, context: context) else { return nil }
        let tier = registry.keyTier(for: winner.command)
        guard winner.source.isGhostty else {
            return Candidate(id: winner.command, tier: tier, source: .registry(argument: winner.argument), arguments: winner.arguments)
        }
        let isBrowser = BrowserChordTable.isBrowserContext(focus.resolved)
        // Page Back/Forward chords never run a Ghostty keybind.
        if !isBrowser, BrowserChordTable.isBrowserOnlyChord(event, registry: registry) { return nil }
        // Nor does a browser chord while a page, the address bar or the find
        // bar has the keyboard (Cmd-[ is Back there, not Ghostty's
        // `goto_split:previous`; Cmd-Y is Show History); see
        // BrowserChordTable. A browser action below the user's Ghostty
        // keybind (or any cmux.json entry) keeps the key; with no cmux entry
        // the page gets it. A general cmux default there (Cmd-D Split Right)
        // still loses to the user's keybind.
        if isBrowser, BrowserChordTable.isChromeChord(event) {
            guard let cmux = resolve(event, context: context, ghostty: false) else { return nil }
            let isBrowserAction = registry.descriptor(for: cmux.command)?.requires.contains(.browserFocused) ?? false
            if winner.source == .ghostty, cmux.source == .default, !isBrowserAction {
                return Candidate(id: winner.command, tier: tier, source: .ghostty(arguments: winner.arguments))
            }
            return Candidate(id: cmux.command, tier: registry.keyTier(for: cmux.command), source: .registry(argument: cmux.argument),
                             arguments: cmux.arguments)
        }
        return Candidate(id: winner.command, tier: tier, source: .ghostty(arguments: winner.arguments))
    }

    /// The Ghostty keybind a key-down has in the table (the shortcut
    /// recorder's note), whatever the focus: the routed action.
    func ghosttyBinding(for event: NSEvent) -> ActionID? {
        let entries = RegistryKeyBindings(registry).table.entries
        for shortcut in registry.shortcuts(for: event) {
            if let entry = entries.last(where: { $0.source.isGhostty && $0.keys == [shortcut] }) { return entry.command }
        }
        return nil
    }

    /// A browser-only chord (page Back/Forward) outside a browser context
    /// does nothing and reaches no view (browser focus mode is a browser
    /// context, so it never gets here).
    func consumesBrowserOnlyChord(_ event: NSEvent, focus: FocusState) -> Bool {
        !BrowserChordTable.isBrowserContext(focus.resolved) && BrowserChordTable.isBrowserOnlyChord(event, registry: registry)
    }

    /// Whether the app-wide dispatcher runs `candidate` now: tiers 0 and 1
    /// for a cmux window or a Chromium page window over it (kept for the
    /// tier tables in tests; ``decide(_:focus:keyWindow:facts:)`` is the
    /// whole rule).
    nonisolated static func intercepts(_ candidate: Candidate, focus: FocusState, keyWindow: KeyWindowKind) -> Bool {
        guard keyWindow == .content, candidate.tier != .content else { return false }
        if case .ghostty = candidate.source, case .terminal = focus.resolved { return false }
        return allows(candidate.tier, focus: focus)
    }
}

extension BrowserChordTable {
    /// Whether the focus target is browser content (page, address bar, find
    /// bar, docked DevTools).
    nonisolated static func isBrowserContext(_ resolved: FocusState.Resolved) -> Bool {
        switch resolved {
        case .browserPage, .addressBar, .findBar, .devTools: true
        default: false
        }
    }
}
