#if os(iOS)
import UIKit

/// The hardware keyboard (ghostty-next section 5, KB2): Ctrl, Alt (as Meta)
/// and special keys go to Ghostty's encoder with their physical key; plain
/// printable keys go to the text system so input methods keep working.
/// Navigation keys are repeatable key commands, because UIKit repeats a held
/// key for key commands and the text system, never for `pressesBegan`.
extension TerminalSurfaceView {
    /// Keys and modifier sets the navigation key commands cover.
    private static let navigationInputs: [(input: String, usage: UInt16)] = [
        (UIKeyCommand.inputUpArrow, TerminalHIDUsage.up), (UIKeyCommand.inputDownArrow, TerminalHIDUsage.down),
        (UIKeyCommand.inputLeftArrow, TerminalHIDUsage.left), (UIKeyCommand.inputRightArrow, TerminalHIDUsage.right),
        (UIKeyCommand.inputHome, TerminalHIDUsage.home), (UIKeyCommand.inputEnd, TerminalHIDUsage.end),
        (UIKeyCommand.inputPageUp, TerminalHIDUsage.pageUp), (UIKeyCommand.inputPageDown, TerminalHIDUsage.pageDown),
        (UIKeyCommand.inputDelete, TerminalHIDUsage.forwardDelete),
    ]

    private static let navigationModifierSets: [UIKeyModifierFlags] = {
        let base: [UIKeyModifierFlags] = [.shift, .control, .alternate]
        return (0..<8).map { bits in
            base.enumerated().reduce(into: UIKeyModifierFlags()) { flags, item in
                if bits & (1 << item.offset) != 0 { flags.insert(item.element) }
            }
        }
    }()

    static func isNavigation(_ usage: UInt16) -> Bool {
        navigationInputs.contains { $0.usage == usage }
    }

    /// Command alone on a key of the Mac terminal's line editing (⌘⌫ ⌘← ⌘→).
    static func isCommandLineEdit(_ key: UIKey) -> Bool {
        TerminalKeyMods(key.modifierFlags) == .command
            && TerminalInputRouter.commandLineEdit(usage: UInt16(truncatingIfNeeded: key.keyCode.rawValue)) != nil
    }

    /// The navigation key commands (none while an input method composes).
    func navigationKeyCommands() -> [UIKeyCommand]? {
        guard input.markedText == nil else { return nil }
        return Self.navigationInputs.flatMap { entry in
            Self.navigationModifierSets.map { flags in
                let command = UIKeyCommand(input: entry.input, modifierFlags: flags, action: #selector(navigationKey(_:)))
                command.wantsPriorityOverSystemBehavior = true
                command.repeatBehavior = .repeatable
                return command
            }
        }
    }

    @objc private func navigationKey(_ command: UIKeyCommand) {
        guard let usage = Self.navigationInputs.first(where: { $0.input == command.input })?.usage else { return }
        var mods = TerminalKeyMods(command.modifierFlags)
        var sticky = input.sticky.consume()
        sticky.remove(.command)
        mods.formUnion(sticky)
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods)
        perform(input.inOrder([.key(event), .key(event.released)]))
        sendHeldKeysWhenDue()
    }

    /// Keys pressed while the text system still held earlier ones wait in the router and go
    /// out behind that text (`insertText`). This sends them when the text system hands
    /// nothing more over (``TerminalInputRouter/textSystemWait``): a key it swallowed must
    /// not keep Return back for good.
    func sendHeldKeysWhenDue() {
        guard let deadline = input.heldKeysDeadline else { return }
        let overdue = input.releaseOverdueKeys()
        if !overdue.isEmpty { return perform(overdue) }
        guard !heldKeysTimerArmed else { return }
        heldKeysTimerArmed = true
        let wait = max(deadline - ProcessInfo.processInfo.systemUptime, 0.01)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                self?.heldKeysTimerArmed = false
                self?.sendHeldKeysWhenDue()
            }
        }
    }

    /// Sends the presses the router handles; returns the ones for UIKit.
    func beginPresses(_ presses: Set<UIPress>) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else {
                unhandled.insert(press)
                continue
            }
            let usage = UInt16(truncatingIfNeeded: key.keyCode.rawValue)
            // Navigation keys arrive through their key commands; ⌘← and ⌘→ have none (they are
            // the router's line editing, `commandLineEdit`).
            if Self.isNavigation(usage), !Self.isCommandLineEdit(key) { continue }
            switch input.pressBegan(usage: usage, mods: TerminalKeyMods(key.modifierFlags), characters: key.characters,
                                    unmodified: key.charactersIgnoringModifiers) {
            case .system:
                unhandled.insert(press)
            case .handled(let actions):
                handledPresses[ObjectIdentifier(press)] = actions
                perform(actions)
                sendHeldKeysWhenDue()
            }
        }
        return unhandled
    }

    /// Sends the releases of presses the router handled; returns the others.
    func endPresses(_ presses: Set<UIPress>) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            if let actions = handledPresses.removeValue(forKey: ObjectIdentifier(press)) {
                perform(input.pressEnded(actions))
            } else if let key = press.key, Self.isNavigation(UInt16(truncatingIfNeeded: key.keyCode.rawValue)),
                      !Self.isCommandLineEdit(key) {
                continue
            } else {
                unhandled.insert(press)
            }
        }
        return unhandled
    }
}
#endif
