import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextFocus
import Testing

/// cmux shortcuts work with every input source, in every place the keyboard can be. Austin
/// 2026-12-04: Cmd-D and the rest stopped working with Pinyin or Zhuyin on. AppKit's
/// `charactersIgnoringModifiers` is the layout's plain-table character (Zhuyin's D key is `ㄎ`,
/// Pinyin's ] key `」`), which named no shortcut; the key router now reads the key's US position for
/// a Command or Control chord, so each chord decides exactly as it does on US.
@MainActor @Suite struct NonASCIIInputSourceShortcutTests {
    let registry: ActionRegistry

    init() {
        let registry = ActionRegistry.standard()
        for descriptor in ActionCatalog.all { registry.bind(descriptor.id) {} }
        self.registry = registry
    }

    /// The plain-table characters of each input source, by key code (read on macOS 26 with the source on).
    nonisolated static let sources: [String: [UInt16: String]] = [
        "Zhuyin": [2: "ㄎ", 45: "ㄙ", 13: "ㄊ", 17: "ㄔ", 18: "ㄅ", 30: "」", 33: "「", 43: "ㄝ", 40: "ㄜ"],
        "Japanese Kana": [2: "し", 45: "み", 13: "て", 17: "か", 18: "ぬ", 30: "む", 33: "゛", 43: "ね", 40: "の"],
        "2-Set Korean": [2: "ㅇ", 45: "ㅜ", 13: "ㅈ", 17: "ㅅ", 18: "1", 30: "]", 33: "[", 43: ",", 40: "ㅏ"],
        "Russian": [2: "в", 45: "т", 13: "ц", 17: "е", 18: "1", 30: "ъ", 33: "х", 43: "б", 40: "л"],
        "Pinyin": [2: "d", 45: "n", 13: "w", 17: "t", 18: "1", 30: "】", 33: "【", 43: "，", 40: "k"],
        "Greek": [2: "δ", 45: "ν", 13: "ς", 17: "τ", 18: "1", 30: "]", 33: "[", 43: ",", 40: "κ"]
    ]

    /// The chords people reach for: split, new workspace, close, new tab, go to 1, next and previous tab, settings, palette.
    nonisolated static let chords: [(name: String, code: UInt16, flags: NSEvent.ModifierFlags)] = [
        ("Cmd-D", 2, [.command]), ("Cmd-Shift-D", 2, [.command, .shift]), ("Cmd-N", 45, [.command]),
        ("Cmd-W", 13, [.command]), ("Cmd-T", 17, [.command]), ("Cmd-1", 18, [.command]),
        ("Cmd-Shift-]", 30, [.command, .shift]), ("Cmd-Shift-[", 33, [.command, .shift]), ("Cmd-,", 43, [.command]),
        ("Cmd-K", 40, [.command]), ("Ctrl-D", 2, [.control])
    ]

    /// Where the keyboard is: a terminal, a web page, the agent chat, Home's list.
    nonisolated static let places = ["terminal", "browser page", "agent chat", "home list", "sidebar"]

    static func focus(_ place: String) -> (FocusState, KeyFacts) {
        var focus = FocusState()
        var facts = KeyFacts()
        switch place {
        case "terminal":
            focus.resolved = .terminal(pane: "pane_a", tab: "tab_a")
            focus.context.terminal = true
        case "browser page":
            focus.resolved = .browserPage(pane: "pane_a", tab: "tab_a")
            focus.context.browser = true
        case "agent chat":
            focus.resolved = .agentPage(pane: "pane_a", tab: "tab_a")
            focus.context.agent = true
        case "home list":
            focus.resolved = .conversation(pane: "pane_a", tab: "tab_a")
            facts = KeyFacts(listFocus: true, topPage: "home")
        default:
            focus.resolved = .sidebar
        }
        return (focus, facts)
    }

    /// US ANSI's unshifted characters for the chord keys.
    nonisolated static let us: [UInt16: String] = [2: "d", 45: "n", 13: "w", 17: "t", 18: "1", 30: "]", 33: "[", 43: ",", 40: "k"]

    static func event(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0,
                                      context: nil, characters: Self.us[code] ?? typed, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    @Test(arguments: sources.keys.sorted(), places)
    func everyChordDecidesAsOnUS(_ source: String, _ place: String) throws {
        let (focus, facts) = Self.focus(place)
        let router = KeyRouter(registry: registry)
        var ran = 0
        for chord in Self.chords {
            let typed = try #require(Self.sources[source]?[chord.code])
            let usKey = try #require(Self.us[chord.code])
            let onUS = router.decide(try Self.event(usKey, code: chord.code, chord.flags), focus: focus, keyWindow: .content, facts: facts)
            let decision = router.decide(try Self.event(typed, code: chord.code, chord.flags), focus: focus, keyWindow: .content, facts: facts)
            #expect(decision == onUS, "\(source) \(chord.name) in the \(place): \(decision), on US \(onUS)")
            if case .run = decision { ran += 1 }
        }
        #expect(ran > 0, "\(source) in the \(place) ran no chord at all")
    }

    /// Cmd-D (Split Right) runs with Zhuyin in a terminal: the reported repro.
    @Test func zhuyinCmdDSplitsInATerminal() throws {
        let (focus, facts) = Self.focus("terminal")
        let router = KeyRouter(registry: registry)
        let decision = router.decide(try Self.event("ㄎ", code: 2, [.command]), focus: focus, keyWindow: .content, facts: facts)
        guard case .run(let candidate) = decision else {
            Issue.record("Zhuyin Cmd-D in a terminal ran nothing: \(decision)")
            return
        }
        #expect(candidate.id.rawValue == "splitRight")
    }

    /// An input method composing (marked text) still gets its Control keys (Kotoeri's Ctrl-J/K/L) and
    /// plain keys: IME text entry is unchanged.
    @Test func composingInputMethodKeepsItsKeys() throws {
        let (focus, _) = Self.focus("agent chat")
        let facts = KeyFacts(hasMarkedText: true)
        let router = KeyRouter(registry: registry)
        for (typed, code, flags) in [("ㄎ", UInt16(2), NSEvent.ModifierFlags.control), ("ㄎ", 2, []), ("j", 38, .control)] {
            let decision = router.decide(try Self.event(typed, code: code, flags), focus: focus, keyWindow: .content, facts: facts)
            #expect(decision == .deliver, "\(typed) \(flags) while composing: \(decision)")
        }
    }
}
