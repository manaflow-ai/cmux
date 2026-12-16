import Foundation

/// A key of the key row (classic cmux iOS's accessory toolbar, SPEC 10.2).
enum KeyBarKey: Hashable, Sendable {
    case escape, tab, returnKey, control, alternate, command, shift
    case up, down, left, right, home, end, pageUp, pageDown
    case paste, zoomOut, zoomIn
    /// The pinned compose key: opens, focuses or closes the composer (`ComposerDockState`).
    case composer
    /// Hides the key row, the composer and the keyboard until the next terminal tap.
    case hideChrome
    case chord(Character)
    case symbol(String)
    case launcher(KeyBarLauncher)
    /// F1-F24.
    case function(Int)
    /// A key the person made (Customize Keys): its text or keystrokes.
    case custom(KeyBarCustomKey)

    var label: String {
        switch self {
        case .escape: "Esc"
        case .tab: "Tab"
        case .returnKey: "⏎"
        // The phone always drives a Mac's terminal: Mac modifier glyphs (classic).
        case .control: "⌃"
        case .alternate: "⌥"
        case .command: "⌘"
        case .shift: "⇧"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "PgUp"
        case .pageDown: "PgDn"
        case .paste, .zoomOut, .zoomIn, .composer, .hideChrome: ""
        case .chord("l"): String(localized: "Clear", bundle: .module)
        case .chord(let letter): "^" + String(letter).uppercased()
        case .symbol(let text): text
        case .launcher(let launcher): launcher.title
        case .function(let number): "F\(number)"
        case .custom(let custom): custom.title
        }
    }

    /// The SF Symbol of an icon key.
    var symbolName: String? {
        switch self {
        case .paste: "doc.on.clipboard"
        case .zoomOut: "minus.magnifyingglass"
        case .zoomIn: "plus.magnifyingglass"
        // Shows or hides the text field (not "compose a new message").
        case .composer: "character.textbox"
        case .hideChrome: "chevron.down.square"
        default: nil
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .escape: String(localized: "Escape", bundle: .module)
        case .tab: String(localized: "Tab", bundle: .module)
        case .returnKey: String(localized: "Return", bundle: .module)
        case .control: String(localized: "Control", bundle: .module)
        case .alternate: String(localized: "Option", bundle: .module)
        case .command: String(localized: "Command", bundle: .module)
        case .shift: String(localized: "Shift", bundle: .module)
        case .up: String(localized: "Up Arrow", bundle: .module)
        case .down: String(localized: "Down Arrow", bundle: .module)
        case .left: String(localized: "Left Arrow", bundle: .module)
        case .right: String(localized: "Right Arrow", bundle: .module)
        case .home: String(localized: "Home", bundle: .module)
        case .end: String(localized: "End", bundle: .module)
        case .pageUp: String(localized: "Page Up", bundle: .module)
        case .pageDown: String(localized: "Page Down", bundle: .module)
        case .paste: String(localized: "Paste", bundle: .module)
        case .zoomOut: String(localized: "Zoom Out", bundle: .module)
        case .zoomIn: String(localized: "Zoom In", bundle: .module)
        case .composer: String(localized: "Text Field", bundle: .module)
        case .hideChrome: String(localized: "Hide Toolbar", bundle: .module)
        case .chord("l"): String(localized: "Clear (Control-L)", bundle: .module)
        case .chord(let letter): String(localized: "mobile.terminal.key.controlLetter", defaultValue: "Control \(String(letter).uppercased())", bundle: .module)
        case .symbol(let text): text
        case .launcher(let launcher): launcher.title
        case .function(let number): "F\(number)"
        case .custom(let custom): custom.title
        }
    }

    /// A stable accessibility identifier suffix (`terminal.key.<id>`).
    var identifier: String {
        switch self {
        case .escape: "escape"
        case .tab: "tab"
        case .returnKey: "return"
        case .control: "control"
        case .alternate: "alt"
        case .command: "command"
        case .shift: "shift"
        case .up: "up"
        case .down: "down"
        case .left: "left"
        case .right: "right"
        case .home: "home"
        case .end: "end"
        case .pageUp: "page-up"
        case .pageDown: "page-down"
        case .paste: "paste"
        case .zoomOut: "zoom-out"
        case .zoomIn: "zoom-in"
        case .composer: "composer"
        case .hideChrome: "hide-chrome"
        case .chord(let letter): "ctrl-" + String(letter).lowercased()
        case .symbol(let text): "symbol-" + text.unicodeScalars.map { String($0.value) }.joined(separator: "-")
        case .launcher(let launcher): "launcher-" + launcher.rawValue
        case .function(let number): "f\(number)"
        case .custom(let custom): "custom-" + custom.id.uuidString.lowercased()
        }
    }

    /// Arrows repeat while held.
    var repeats: Bool {
        switch self {
        case .up, .down, .left, .right: true
        default: false
        }
    }

    /// A one-glyph key (modifiers, arrows, icons) is exactly `KeyRowMetrics.minKeyWidth`
    /// wide; a word key hugs its label (classic).
    var isGlyph: Bool {
        switch self {
        case .control, .alternate, .command, .shift, .up, .down, .left, .right, .returnKey: true
        case .paste, .zoomOut, .zoomIn, .composer, .hideChrome: true
        case .symbol: true
        default: false
        }
    }

    var modifier: TerminalStickyModifiers.Modifier? {
        switch self {
        case .control: .control
        case .alternate: .alternate
        case .command: .command
        case .shift: .shift
        default: nil
        }
    }

    /// The scrolling keys, in classic cmux iOS's default order
    /// (`TerminalInputAccessoryAction.defaultConfigurableOrder`), ending in Hide Toolbar.
    static let row: [KeyBarKey] = [
        .control, .alternate, .command, .shift, .paste,
        .tab, .escape, .returnKey,
        .chord("c"), .chord("d"),
        .launcher(.claude), .launcher(.codex), .launcher(.ollama),
        .up, .down, .left, .right,
        .chord("l"),
        .symbol("~"), .symbol("$"), .symbol("/"), .symbol("@"), .symbol("|"),
        .chord("z"),
        .home, .end, .pageUp, .pageDown,
        .zoomOut, .zoomIn,
        .hideChrome,
    ]
}

/// The key row's agent launchers (classic cmux iOS): each types its command line.
enum KeyBarLauncher: String, Hashable, Sendable {
    case claude, codex, ollama

    var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .ollama: "Ollama"
        }
    }

    /// What the key types. Claude and Codex run at once; Ollama waits for the
    /// model name, so it has no Return.
    var command: String {
        switch self {
        case .claude: "claude --dangerously-skip-permissions"
        case .codex: "codex --yolo -c model_reasoning_effort=xhigh --search"
        case .ollama: "ollama run "
        }
    }

    var pressesReturn: Bool { self != .ollama }
}
