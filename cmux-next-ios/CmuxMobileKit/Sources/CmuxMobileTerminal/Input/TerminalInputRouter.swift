import Foundation

/// Decides what each input step sends to Ghostty (plans/cmux-next/ios-keyboard.md,
/// decisions D5, KB2): hardware Ctrl, Alt (as Meta) and special keys go to the
/// key encoder; plain printable hardware keys and the software keyboard go
/// through the text system, so input methods keep working; marked text is
/// only drawn; the key row's sticky ⌃ ⌥ ⌘ ⇧ apply to the next key from
/// either keyboard (⌘ with classic cmux iOS's meanings: ⌘← / ⌘→ are line
/// start / end, otherwise the key goes unmodified). Adapted from CmuxiOSTerminal for cmux-next-ios. Pure: no UIKit, no Ghostty; the view runs the actions.
public struct TerminalInputRouter: Sendable {
    public var sticky = TerminalStickyModifiers()
    /// Option sends Meta (ESC prefix) instead of typing its symbol
    /// (setting `ios.terminal.optionAsMeta`, default true).
    public var optionAsMeta = true
    /// An input method holds marked text: every key belongs to it.
    public private(set) var markedText: String?

    // Keystroke order (hardware keyboard). A key left to the text system (`Press.system`)
    // comes back later, through `insertText` or `deleteBackward`: UIKit queues it behind its
    // own keyboard work, while `pressesBegan` runs at once for the next key. So a key the
    // router sends itself (Return, Esc, Tab, a Ctrl or Alt chord, an arrow) waits here until
    // the text system has handed over every key pressed before it. On the fleet rig, 41
    // characters in 0.32 s and then Return ran the line 19 characters short (2026-12-11).

    /// Keys left to the text system that it has not handed back yet.
    private var awaitedKeys = 0
    /// When the text system last took one of them or handed one back.
    private var awaitedSince: TimeInterval = 0
    /// Keys pressed behind them, held in order (each press with its release).
    private var held: [TerminalInputAction] = []
    /// The last `insertText` or `deleteBackward` also returned held keys (the view's keyboard
    /// context is stale after them).
    public private(set) var releasedHeldKeys = false
    /// How long a held key waits for a text system that hands nothing more over (a key it
    /// swallowed, a layout that types nothing for it). Each key handed back restarts the wait,
    /// so a slow text system that keeps delivering is never overtaken.
    public static let textSystemWait: TimeInterval = 1

    public init() {}

    /// What a hardware key press does.
    public enum Press: Equatable, Sendable {
        /// UIKit handles it (text system, input method, app commands).
        case system
        /// The router sent it; the release goes to `pressEnded`.
        case handled([TerminalInputAction])
    }

    // MARK: Hardware keyboard

    /// A hardware key went down. `characters` is the text the key types with
    /// its modifiers, `unmodified` the text without any modifier.
    public mutating func pressBegan(usage: UInt16, mods: TerminalKeyMods, characters: String,
                                    unmodified: String,
                                    at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Press {
        // Input methods come first, then the Mac terminal's Command line editing (⌘⌫ ⌘← ⌘→),
        // then app commands (every other Command key).
        if markedText != nil { return .system }
        if mods == .command, let letter = Self.commandLineEdit(usage: usage) {
            let edit = chord(letter, mods: [])
            if holds(at: time) {
                held += edit
                return .handled([])
            }
            return .handled(Array(edit.prefix(1)))
        }
        if mods.contains(.command) { return .system }
        var mods = mods
        if !optionAsMeta { mods.remove(.alternate) }
        let special = TerminalHIDUsage.isSpecial(usage)
        // Unmodified Backspace stays with the text system, which repeats it
        // and lets an input method take it; `deleteBackward` sends the key.
        if usage == TerminalHIDUsage.backspace, mods.isEmpty {
            leaveToTextSystem(keys: 1, at: time)
            return .system
        }
        guard special || mods.contains(.control) || mods.contains(.alternate) else {
            // A key that types nothing (Shift, Caps Lock, a dead key) hands nothing back.
            leaveToTextSystem(keys: characters.count, at: time)
            return .system
        }
        let event = keyEvent(usage: usage, mods: mods, characters: characters, unmodified: unmodified, special: special)
        // Behind keys the text system still holds, the press waits with its release (the
        // caller's `pressEnded` of nothing sends nothing).
        if holds(at: time) {
            held += [.key(event), .key(event.released)]
            return .handled([])
        }
        return .handled([.key(event)])
    }

    // MARK: Keystroke order

    /// Input that is no text-system key (a key command's arrow, a hardware paste), in its
    /// place: `actions` now, or nothing while the text system still holds keys pressed before
    /// it. Then it is held, and comes back from `insertText`, `deleteBackward`,
    /// `setMarkedText` or ``releaseOverdueKeys(at:)``.
    public mutating func inOrder(_ actions: [TerminalInputAction],
                                 at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [TerminalInputAction] {
        if holds(at: time) {
            held += actions
            return []
        }
        return actions
    }

    /// When the held keys go out if the text system hands nothing more over (nil: none held).
    public var heldKeysDeadline: TimeInterval? {
        held.isEmpty ? nil : awaitedSince + Self.textSystemWait
    }

    /// The held keys, once the text system has handed nothing over for ``textSystemWait``.
    /// Empty before that, and when none are held.
    public mutating func releaseOverdueKeys(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [TerminalInputAction] {
        guard !isAwaitingText(at: time) else { return [] }
        // Given up on: a key it hands back after all no longer holds anything.
        awaitedKeys = 0
        return takeHeld()
    }

    private mutating func leaveToTextSystem(keys: Int, at time: TimeInterval) {
        guard keys > 0 else { return }
        // Keys it never handed back are forgotten once they are too old to wait for.
        if !isAwaitingText(at: time) { awaitedKeys = 0 }
        awaitedKeys += keys
        awaitedSince = time
    }

    /// New input waits: the text system still holds keys, or earlier keys are still held
    /// (overdue ones go first, through ``releaseOverdueKeys(at:)``).
    private func holds(at time: TimeInterval) -> Bool {
        isAwaitingText(at: time) || !held.isEmpty
    }

    private func isAwaitingText(at time: TimeInterval) -> Bool {
        awaitedKeys > 0 && time - awaitedSince < Self.textSystemWait
    }

    /// The text system handed `keys` back: the held keys follow once it holds none.
    private mutating func textArrived(keys: Int, at time: TimeInterval) -> [TerminalInputAction] {
        awaitedKeys = max(awaitedKeys - keys, 0)
        awaitedSince = time
        let released = awaitedKeys == 0 ? takeHeld() : []
        releasedHeldKeys = !released.isEmpty
        return released
    }

    private mutating func takeHeld() -> [TerminalInputAction] {
        defer { held = [] }
        return held
    }

    /// The release of a press the router handled.
    public func pressEnded(_ handled: [TerminalInputAction]) -> [TerminalInputAction] {
        handled.compactMap { action in
            guard case .key(let event) = action, event.isPress else { return nil }
            return .key(event.released)
        }
    }

    private func keyEvent(usage: UInt16, mods: TerminalKeyMods, characters: String, unmodified: String,
                          special: Bool) -> TerminalKeyEvent {
        let unshifted = unmodified.lowercased().unicodeScalars.first?.value ?? 0
        // Ctrl and Alt combos give the encoder the key's own text, not the
        // Option symbol or the control character UIKit made (Ctrl-C is `c`
        // plus ctrl; Alt-x is ESC x). Shift with Alt uppercases letters only:
        // the layout's shifted symbols are unknown without Option (a known
        // limit). Special keys carry no text.
        let text: String? = if special {
            nil
        } else if mods.contains(.control) || mods.contains(.alternate) {
            mods.contains(.shift) ? unmodified.uppercased() : unmodified
        } else {
            characters
        }
        return TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods, text: text,
                                unshiftedCodepoint: special ? 0 : unshifted)
    }

    // MARK: Text system (software keyboard, dictation, printable hardware keys)

    /// Committed text. With a sticky modifier armed, a single key becomes a
    /// key event with that modifier; Return is the Enter key.
    /// Keys held behind this text (``pressBegan``) follow it.
    public mutating func insertText(_ text: String,
                                    at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [TerminalInputAction] {
        let typed = typedText(text)
        return typed + textArrived(keys: text.count, at: time)
    }

    private mutating func typedText(_ text: String) -> [TerminalInputAction] {
        markedText = nil
        if text == "\n" || text == "\r" { return press(usage: TerminalHIDUsage.enter, text: nil) }
        if text == "\t" { return press(usage: TerminalHIDUsage.tab, text: nil) }
        var mods = stickyMods()
        mods.remove(.command)
        if mods == .shift, text.count == 1 { return [.text(text.uppercased())] }
        if !mods.isEmpty, text.count == 1, let character = text.first {
            let usage = TerminalHIDUsage.usage(forASCII: character) ?? 0
            let typed = mods.contains(.shift) ? text.uppercased() : text
            let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods,
                                         text: typed, unshiftedCodepoint: text.lowercased().unicodeScalars.first?.value ?? 0)
            return [.key(event), .key(event.released)]
        }
        return [.text(text)]
    }

    /// Backspace from the software keyboard or the text system.
    public mutating func deleteBackward(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [TerminalInputAction] {
        let backspace = press(usage: TerminalHIDUsage.backspace, text: nil)
        return backspace + textArrived(keys: 1, at: time)
    }

    /// The input method changed its marked text (nil or empty: cancelled).
    public mutating func setMarkedText(_ text: String?) -> [TerminalInputAction] {
        let value = text ?? ""
        markedText = value.isEmpty ? nil : value
        // The awaited key became marked text (or cancelled it): it types nothing now, so
        // the keys held behind it go.
        awaitedKeys = 0
        return takeHeld() + [.preedit(value)]
    }

    /// The input method committed its marked text.
    public mutating func unmarkText() -> [TerminalInputAction] {
        guard let text = markedText else { return [] }
        markedText = nil
        return [.preedit(""), .text(text)]
    }

    /// A key typed into the composer while the key bar's ctrl or alt is
    /// armed or locked (SPEC M1): it goes to the terminal as that chord
    /// (`c` with ctrl is 0x03), never into the composer's text, and an armed
    /// modifier disarms. Nil: no modifier is on, or the text is not one key
    /// (a paste, dictation, Return), and the composer keeps it.
    public mutating func composerKey(_ text: String) -> [TerminalInputAction]? {
        guard sticky.isActive(.control) || sticky.isActive(.alternate), text.count == 1, text != "\n" else { return nil }
        return insertText(text)
    }

    // MARK: Key bar

    /// Arms or locks a sticky modifier (the key row's ⌃ ⌥ ⌘ ⇧) at `time`.
    public mutating func tapSticky(_ modifier: TerminalStickyModifiers.Modifier, at time: TimeInterval) {
        sticky.tap(modifier, at: time)
    }

    /// The Mac terminal's line editing on Command (Ghostty's macOS default keybinds, "natural text
    /// editing"; classic cmux iOS): ⌘⌫ is ^U (delete to the line's start), ⌘← ^A (line start), ⌘→ ^E
    /// (line end). Nil for any other key.
    static func commandLineEdit(usage: UInt16) -> Character? {
        switch usage {
        case TerminalHIDUsage.backspace: "u"
        case TerminalHIDUsage.left: "a"
        case TerminalHIDUsage.right: "e"
        default: nil
        }
    }

    /// Press and release of a physical key with the sticky modifiers plus `extra`.
    /// A sticky ⌘ is the Mac terminal's line editing (``commandLineEdit(usage:)``);
    /// on any other key it is dropped.
    public mutating func key(usage: UInt16, extra: TerminalKeyMods = []) -> [TerminalInputAction] {
        var mods = stickyMods()
        if mods.contains(.command) {
            mods.remove(.command)
            if let letter = Self.commandLineEdit(usage: usage) { return chord(letter, mods: mods) }
        }
        mods.formUnion(extra)
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods)
        return [.key(event), .key(event.released)]
    }

    /// Press and release of a key with no modifiers, sticky ones left as they
    /// are: the composer's Return after its paste (an armed ⇧ must not turn
    /// Send into Shift-Enter, which agents read as a new line).
    public func plainKey(usage: UInt16) -> [TerminalInputAction] {
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage))
        return [.key(event), .key(event.released)]
    }

    /// A control chord such as ^C: the letter's key with Control (sticky Alt still applies).
    public mutating func control(_ letter: Character) -> [TerminalInputAction] {
        var mods = stickyMods()
        mods.remove(.command)
        return chord(letter, mods: mods)
    }

    /// `letter` with Control plus `mods`.
    private func chord(_ letter: Character, mods: TerminalKeyMods) -> [TerminalInputAction] {
        let usage = TerminalHIDUsage.usage(forASCII: letter) ?? 0
        var mods = mods
        mods.insert(.control)
        let text = String(letter).lowercased()
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods, text: text,
                                     unshiftedCodepoint: text.unicodeScalars.first?.value ?? 0)
        return [.key(event), .key(event.released)]
    }

    /// Press and release of one key with the sticky modifiers (a sticky ⌘ as in ``key(usage:extra:)``).
    private mutating func press(usage: UInt16, text: String?) -> [TerminalInputAction] {
        var mods = stickyMods()
        if mods.contains(.command) {
            mods.remove(.command)
            if let letter = Self.commandLineEdit(usage: usage) { return chord(letter, mods: mods) }
        }
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods, text: text)
        return [.key(event), .key(event.released)]
    }

    private mutating func stickyMods() -> TerminalKeyMods {
        sticky.consume()
    }
}
