import CmuxNextCopyMode
import CmuxNextTerminal
import CmuxNextWindowRules
import GhosttyNextKit
import Testing

/// Every Ghostty binding action the app sends parses in the linked Ghostty (the pinned
/// GhosttyNextKit). A Ghostty bump that renames or drops an action, or a typo, fails here
/// instead of refusing a person's shortcut ("Ghostty rejected keyboard_copy_cursor_set").
/// Ghostty parses a keybind's action as it parses `ghostty_surface_binding_action`'s
/// (`Binding.Action.parse`), and reports one it does not know as a config diagnostic.
@MainActor struct GhosttyBindingActionTests {
    /// The parameters the app sends with each action. A new name has to add its own here.
    static func parameters(_ name: GhosttyBindingAction.Name) -> [String?] {
        switch name {
        case .adjustSelection: CopyModeMove.allCases.map(\.rawValue)
        case .increaseFontSize, .decreaseFontSize: ["1"]
        case .jumpToPrompt, .scrollPageLines: ["-3", "3"]
        case .navigateSearch: ["next", "previous"]
        case .scrollPageFractional: ["-0.5", "0.5"]
        case .scrollToRow: ["0", "120"]
        case .search: ["needle"]
        case .setFontSize: ["13.5"]
        case .copyToClipboard, .endSearch, .pasteFromClipboard, .reset, .resetFontSize, .scrollPageDown,
             .scrollPageUp, .scrollToBottom, .scrollToSelection, .scrollToTop, .selectAll: [nil]
        }
    }

    /// The diagnostics of a config whose one keybind runs `action`: none when Ghostty knows it.
    static func diagnostics(_ action: String) -> [String] {
        _ = GhosttyRuntime.shared // runs ghostty_init, which config_new needs
        guard let config = ghostty_config_new() else { return ["no config"] }
        defer { ghostty_config_free(config) }
        let line = "keybind = ctrl+shift+f12=\(action)\n"
        // An absolute path: Ghostty resolves the config's relative paths against its folder.
        line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "/cmux-test/keybind.conf") }
        return (0..<ghostty_config_diagnostics_count(config)).map { String(cString: ghostty_config_get_diagnostic(config, $0).message) }
    }

    @Test func theLinkedGhosttyReportsAnActionItDoesNotKnow() {
        #expect(!Self.diagnostics("keyboard_copy_cursor_set").isEmpty)
        #expect(!Self.diagnostics("adjust_selection:sideways").isEmpty)
        #expect(Self.diagnostics("adjust_selection:left").isEmpty)
    }

    @Test(arguments: GhosttyBindingAction.Name.allCases)
    func everyActionTheAppSendsParses(_ name: GhosttyBindingAction.Name) {
        for parameter in Self.parameters(name) {
            let text = GhosttyBindingAction(name, parameter).text
            #expect(Self.diagnostics(text).isEmpty, "the linked Ghostty does not know \(text)")
        }
    }

    @Test func everyRustTerminalBindingIsAnActionTheAppSends() {
        let rows = WindowRules().terminalBindings()
        #expect(!rows.isEmpty)
        for row in rows {
            #expect(GhosttyBindingAction(text: row.binding)?.text == row.binding,
                    "\(row.action) sends \(row.binding), which is not a GhosttyBindingAction")
            #expect(Self.diagnostics(row.binding).isEmpty, "the linked Ghostty does not know \(row.binding)")
        }
    }
}
