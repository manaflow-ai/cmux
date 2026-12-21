public import AppKit

/// A click on a link, by its modifiers and button.
public nonisolated enum BrowserLinkGesture: String, Hashable, Sendable, CaseIterable {
    /// No modifier, left button.
    case plain
    case cmd
    case cmdShift
    /// Shift alone.
    case shift
    /// Option alone.
    case option
    /// The middle button.
    case middle
    /// The middle button with Shift.
    case middleShift

    /// The gesture of a click with `flags` on `button` (2 is the middle button), from Rust
    /// (cmux-browser-rules `links.rs`, op `browser_rules_link_gesture`); a plain click when it gives none.
    public init(flags: NSEvent.ModifierFlags, button: Int) {
        let reply = BrowserLinkRulesFFI.rules("link_gesture", [
            "command": flags.contains(.command), "shift": flags.contains(.shift), "option": flags.contains(.option),
            "button": button,
        ]) as? String
        self = reply.flatMap(BrowserLinkGesture.init(rawValue:)) ?? .plain
    }
}

/// What a link click does.
public nonisolated enum BrowserLinkAction: String, Hashable, Sendable, CaseIterable {
    /// Loads the link in the tab that shows it.
    case currentTab
    /// A new unselected tab next to the opener.
    case backgroundTab
    /// A new selected tab next to the opener.
    case foregroundTab
    /// Where the host puts every link the person opens (`layout.linkPlacement`;
    /// default: the pane right of the opener's pane, or a new split there).
    case linkPlacement
    /// A new cmux window (a new workspace holding the tab).
    case newWindow
    /// Downloads the link target.
    case download

    /// The new tab's disposition; nil when no new tab opens.
    public var newTabDisposition: BrowserNewTabDisposition? {
        switch self {
        case .backgroundTab: .backgroundTab
        case .foregroundTab: .foregroundTab
        case .linkPlacement: .linkPlacement
        case .newWindow: .newWindow
        case .currentTab, .download: nil
        }
    }
}

/// What each modified link click does, for both engines (cmux.json
/// `browser.links.*`; the App maps the parsed setting to this value). A
/// plain click always loads the link in the current tab (a page's own
/// `target=_blank` opens a selected tab).
public nonisolated struct BrowserLinkClickMapping: Hashable, Sendable {
    public var cmdClick: BrowserLinkAction
    public var cmdShiftClick: BrowserLinkAction
    public var shiftClick: BrowserLinkAction
    public var optionClick: BrowserLinkAction
    public var middleClick: BrowserLinkAction

    /// Chrome's defaults (what a script's request without a user gesture
    /// follows), which are also cmux.json `browser.links`'s defaults (a
    /// person's own choices come from there).
    public static let chrome = BrowserLinkClickMapping()
    /// The mapping as cmux-browser-rules' `ClickMapping` reads it.
    var ruleJSON: [String: Any] {
        ["cmdClick": cmdClick.rawValue, "cmdShiftClick": cmdShiftClick.rawValue, "shiftClick": shiftClick.rawValue,
         "optionClick": optionClick.rawValue, "middleClick": middleClick.rawValue]
    }

    public init(cmdClick: BrowserLinkAction = .backgroundTab, cmdShiftClick: BrowserLinkAction = .foregroundTab,
                shiftClick: BrowserLinkAction = .newWindow, optionClick: BrowserLinkAction = .download,
                middleClick: BrowserLinkAction = .backgroundTab) {
        self.cmdClick = cmdClick
        self.cmdShiftClick = cmdShiftClick
        self.shiftClick = shiftClick
        self.optionClick = optionClick
        self.middleClick = middleClick
    }

    /// What `gesture` does, from Rust (op `browser_rules_link_action`); the current tab when it gives none.
    public func action(for gesture: BrowserLinkGesture) -> BrowserLinkAction {
        let reply = BrowserLinkRulesFFI.rules("link_action", ["mapping": wire, "gesture": gesture.rawValue]) as? String
        return reply.flatMap(BrowserLinkAction.init(rawValue:)) ?? .currentTab
    }

    /// The mapping as the Rust ops take it (`ClickMapping`).
    var wire: [String: Any] {
        ["cmdClick": cmdClick.rawValue, "cmdShiftClick": cmdShiftClick.rawValue, "shiftClick": shiftClick.rawValue,
         "optionClick": optionClick.rawValue, "middleClick": middleClick.rawValue]
    }
}
