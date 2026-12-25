public import AppKit
import Carbon.HIToolbox
import CmuxNextWakeups
import GhosttyNextKit

/// One invocation of interpretKeyEvents can deliver both text and an editing command.
@MainActor
struct TerminalKeyInput {
    var commits: [String] = []
    /// Command selectors the input method handed back through doCommand(by:).
    var commands: [Selector] = []

    func sendCommit(to view: TerminalSurfaceView, action: ghostty_input_action_e, event: NSEvent, translation: NSEvent) {
        var sentText = false
        for text in commits where !text.isEmpty && !GhosttyInput.isComposingControl(text, composing: true) {
            view.sendCommittedText(text, action: action)
            sentText = true
        }
        // Korean 2-Set commits, then hands the key back (deleteBackward:, insertNewline:).
        // A cancelled preedit or empty insert must leave the preceding character alone.
        let handedBack = sentText && !view.hasMarkedText()
            && commands.contains { GhosttyInput.isHandedBackAfterCommit($0, by: event) }
        if handedBack || GhosttyInput.shouldReplayAfterCommit(event) {
            view.sendKey(action, event: event, translationEvent: translation)
        }
    }
}

// Keyboard and IME input.
//
// keyDown runs the event through `interpretKeyEvents` so input methods
// (Japanese, Korean, Chinese, dead keys, emoji) see it first. Committed text
// accumulates in `keyInput` and goes to `ghostty_surface_key` with
// the physical key attached, marked text goes to `ghostty_surface_preedit`,
// and the IME candidate window is positioned from `ghostty_surface_ime_point`
// (ghostty.h:1571, :1586, :1656).
extension TerminalSurfaceView {
    public override func keyDown(with event: NSEvent) { // perf-hot: 1ms terminal-key (every key typed into a terminal)
        if TypingLatencyProbe.isEnabled { TypingLatencyProbe.shared.hop("app.key.terminal") }
        // Return starts the next command: the last one's Fix chip goes (one compare while none shows).
        if event.keyCode == 36 || event.keyCode == 76, let host = superview as? TerminalHostView, host.offersFix {
            host.commandSubmitted()
        }
        if TerminalClipboardRequests.isPasteChord(event), !clipboardRequests.userPasteInProgress {
            return clipboardRequests.asUserPaste { keyDown(with: event) }
        }
        handleKeyDown(event) { interpretKeyEvents([$0]) }
    }

    func handleKeyDown(_ event: NSEvent, interpret: (NSEvent) -> Void) {
        guard let surface else {
            interpret(event)
            return
        }
        // Copy mode takes every key except Command chords before Ghostty or
        // an input method sees it.
        if copyMode.handleKeyDown(event) { return }

        // Ghostty decides which modifiers take part in text translation (for
        // example `macos-option-as-alt`). Rebuild the event only when that
        // changes the flags: reusing the original event object is required
        // for some input methods (Korean) to keep their state.
        let translationGhosttyMods = ghostty_surface_key_translation_mods(surface, GhosttyInput.mods(event.modifierFlags))
        let translationEvent = GhosttyInput.translationEvent(for: event, translationMods: translationGhosttyMods)

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        keyInput = TerminalKeyInput()
        defer { keyInput = nil }

        let hadMarkedText = markedText.length > 0
        // A key that switches the input source (for example Ctrl-Space) must
        // not also reach the terminal. Only a key with Control, Option, Command
        // or Fn can be such a shortcut: a plain key pays no TIS lookup (two
        // TISCopyCurrentKeyboardInputSource calls per typed character).
        let mayChangeInputSource = !hadMarkedText && GhosttyInput.mayChangeInputSource(event.modifierFlags)
        let inputSourceBefore = mayChangeInputSource ? GhosttyInput.currentInputSourceID() : nil
        lastPerformKeyEventTimestamp = nil

        interpret(translationEvent)

        if mayChangeInputSource, inputSourceBefore != GhosttyInput.currentInputSourceID() {
            return
        }

        syncPreedit(clearIfNeeded: hadMarkedText)

        // Composing covers the key that ended a composition too: Backspace
        // that cancels Japanese preedit must not also delete a character.
        let composing = markedText.length > 0 || hadMarkedText
        if let input = keyInput, !input.commits.isEmpty {
            if hadMarkedText {
                input.sendCommit(to: self, action: action, event: event, translation: translationEvent)
            } else {
                for text in input.commits where !GhosttyInput.isComposingControl(text, composing: composing) {
                    sendKey(action, event: event, translationEvent: translationEvent, text: text)
                }
            }
            return
        }

        if GhosttyInput.isComposingControl(event.characters, composing: composing) {
            return
        }
        sendKey(
            action,
            event: event,
            translationEvent: translationEvent,
            text: GhosttyInput.keyText(for: translationEvent),
            composing: composing
        )
    }

    /// A key held for this terminal while another view had the keyboard (a creation hold, P0 1193), typed into it now
    /// without taking the keyboard: this surface's own Ghostty key encoder (its modifiers, Option-as-Alt setting, cursor
    /// and keypad modes, the Kitty keyboard protocol) turns it into bytes, written to this terminal as a typed key is
    /// (by the terminal id its create chose while it is being made). No input method sees it: a held key has no
    /// composition. A Command chord is an app action and never comes here.
    public func typeHeldKey(_ event: NSEvent) {
        guard let surface else { return }
        let translationEvent = GhosttyInput.translationEvent(
            for: event, translationMods: ghostty_surface_key_translation_mods(surface, GhosttyInput.mods(event.modifierFlags)))
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        sendKey(action, event: event, translationEvent: translationEvent, text: GhosttyInput.keyText(for: translationEvent))
        sendKey(GHOSTTY_ACTION_RELEASE, event: event)
    }

    public override func keyUp(with event: NSEvent) {
        if copyMode.handleKeyUp(event) { return }
        sendKey(GHOSTTY_ACTION_RELEASE, event: event)
    }

    public override func flagsChanged(with event: NSEvent) {
        guard !hasMarkedText(), let action = GhosttyInput.modifierAction(for: event) else { return }
        sendKey(action, event: event)
        // Ghostty looks for a link under a resting pointer only on a move to another cell (and, in
        // a program that has the mouse, not on a key): a modifier change looks again, after the key.
        linkPointer.modifiersChanged(event.modifierFlags)
    }

    /// Key equivalents reach the view before the main menu
    /// (`TerminalKeyEquivalent`).
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard TerminalClipboardRequests.isPasteChord(event) else { return TerminalKeyEquivalent(view: self).perform(event) }
        return clipboardRequests.asUserPaste { TerminalKeyEquivalent(view: self).perform(event) }
    }

    /// Swallows unhandled selectors so AppKit does not beep, and re-sends a
    /// Command/Control chord that `performKeyEquivalent` passed on.
    public override func doCommand(by selector: Selector) {
        keyInput?.commands.append(selector)
        guard let previous = lastPerformKeyEventTimestamp,
              let current = NSApp.currentEvent,
              previous == current.timestamp else { return }
        NSApp.sendEvent(current)
    }

    // MARK: Sending

    func sendKey(
        _ action: ghostty_input_action_e,
        event: NSEvent,
        translationEvent: NSEvent? = nil,
        text: String? = nil,
        composing: Bool = false
    ) {
        guard let surface else { return }
        var keyEvent = GhosttyInput.keyEvent(event, action: action, translationMods: translationEvent?.modifierFlags)
        keyEvent.composing = composing
        // Ghostty encodes control characters from keycode + mods itself so
        // the Kitty keyboard protocol still sees the physical key.
        if let text, !text.isEmpty, !GhosttyInput.startsWithControlCharacter(text) {
            text.withCString { pointer in
                keyEvent.text = pointer
                _ = clipboardRequests.asUserClipboardWrite { ghostty_surface_key(surface, keyEvent) }
            }
        } else {
            _ = clipboardRequests.asUserClipboardWrite { ghostty_surface_key(surface, keyEvent) }
        }
    }

    /// Text an input method committed while handling a key that belongs to
    /// the IME. Sent as a key event without a physical key so programs can
    /// still interpret it.
    func sendCommittedText(_ text: String, action: ghostty_input_action_e) {
        guard let surface else { return }
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = action
        keyEvent.mods = GHOSTTY_MODS_NONE
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        text.withCString { pointer in
            keyEvent.text = pointer
            _ = clipboardRequests.asUserClipboardWrite { ghostty_surface_key(surface, keyEvent) }
        }
    }

    func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let text = markedText.string
            text.withCString { pointer in
                ghostty_surface_preedit(surface, pointer, UInt(text.utf8.count))
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}
