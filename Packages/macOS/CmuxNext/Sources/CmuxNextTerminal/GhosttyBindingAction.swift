import GhosttyNextKit

/// A Ghostty binding action the Mac app runs on a surface (`ghostty_surface_binding_action`; the
/// names are ghostty-next's `Binding.Action`). ``TerminalSurfaceView/performBindingAction(_:_:)``
/// takes only these names, and `GhosttyBindingActionTests` parses every one in the linked
/// Ghostty, so a Ghostty bump that renames or drops an action fails CI instead of refusing a
/// person's shortcut.
public struct GhosttyBindingAction: Sendable, Equatable {
    public enum Name: String, CaseIterable, Sendable {
        case adjustSelection = "adjust_selection"
        case copyToClipboard = "copy_to_clipboard"
        case decreaseFontSize = "decrease_font_size"
        case endSearch = "end_search"
        case increaseFontSize = "increase_font_size"
        case jumpToPrompt = "jump_to_prompt"
        case navigateSearch = "navigate_search"
        case pasteFromClipboard = "paste_from_clipboard"
        case reset
        case resetFontSize = "reset_font_size"
        case scrollPageDown = "scroll_page_down"
        case scrollPageFractional = "scroll_page_fractional"
        case scrollPageLines = "scroll_page_lines"
        case scrollPageUp = "scroll_page_up"
        case scrollToBottom = "scroll_to_bottom"
        case scrollToRow = "scroll_to_row"
        case scrollToSelection = "scroll_to_selection"
        case scrollToTop = "scroll_to_top"
        case search
        case selectAll = "select_all"
        case setFontSize = "set_font_size"
    }

    public let name: Name
    public let parameter: String?

    public init(_ name: Name, _ parameter: String? = nil) {
        self.name = name
        self.parameter = parameter
    }

    /// An action from a table (Rust's `TERMINAL_BINDINGS`): `name` or `name:parameter`. Nil for a
    /// name the app does not send.
    public init?(text: String) {
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let name = Name.allCases.first(where: { $0.rawValue == parts[0] }) else { return nil }
        self.init(name, parts.count > 1 ? String(parts[1]) : nil)
    }

    /// The action as Ghostty parses it.
    public var text: String { parameter.map { "\(name.rawValue):\($0)" } ?? name.rawValue }
}

extension TerminalSurfaceView {
    /// Runs a Ghostty binding action such as `copy_to_clipboard` or
    /// `search:foo` (ghostty.h:1665). False without a surface, or when the
    /// action had nothing to act on (Scroll to Selection with no selection).
    @discardableResult
    public func performBindingAction(_ name: GhosttyBindingAction.Name, _ parameter: String? = nil) -> Bool {
        performBindingAction(GhosttyBindingAction(name, parameter))
    }

    @discardableResult
    public func performBindingAction(_ action: GhosttyBindingAction) -> Bool {
        guard let surface else { return false }
        let text = action.text
        return clipboardRequests.asUserClipboardWrite {
            text.withCString { ghostty_surface_binding_action(surface, $0, UInt(text.utf8.count)) }
        }
    }
}
