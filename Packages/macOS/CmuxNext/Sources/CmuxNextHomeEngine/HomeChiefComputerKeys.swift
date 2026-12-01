import AppKit

/// A key press on the Chief's screen, as the computer's input (`HomeChiefComputerInput`): text the
/// person types goes as `type`, any other key or a chord as an xdotool key name (`ctrl+l`, `Return`).
/// The computer runs Linux, so Command stands for Control there (Command-C copies, as on the Mac).
/// The names and the rule are Rust's (cmux-home-rules `chief_settings.computerKeyInput`).
enum HomeChiefComputerKeys {
    private nonisolated struct Press: Encodable {
        let keyCode: UInt16
        let characters: String?
        let bare: String?
        let control: Bool
        let command: Bool
        let option: Bool
        let shift: Bool
    }

    /// The input for one key press; nil for a key the computer has no name for (a bare modifier), and
    /// without the rules (nothing is sent).
    /// - Parameters:
    ///   - characters: what the key typed (`NSEvent.characters`), Shift applied.
    ///   - bare: the key's character without modifiers but Shift (`charactersIgnoringModifiers`).
    static func input(keyCode: UInt16, characters: String?, bare: String?, modifiers: NSEvent.ModifierFlags) -> HomeChiefComputerInput? {
        let press = Press(keyCode: keyCode, characters: characters, bare: bare, control: modifiers.contains(.control),
                          command: modifiers.contains(.command), option: modifiers.contains(.option), shift: modifiers.contains(.shift))
        let input: HomeChiefComputerInput?? = try? ChiefHomeRules.rule("chief_settings.computerKeyInput", press)
        return input ?? nil
    }
}
