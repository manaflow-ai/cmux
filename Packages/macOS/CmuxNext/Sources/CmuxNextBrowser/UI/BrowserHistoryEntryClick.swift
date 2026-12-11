import AppKit
import CmuxNextBrowserCore

/// Where a click on Back, Forward or a row of their history menus opens that entry: the rule is
/// cmux-browser-rules' `history_entry_open` (op `browser_rules_history_entry_open`), the same gesture and
/// `browser.links.*` mapping a page's link follows. Leo, 2026-12-11: "let's get middle clicking opening new tabs
/// working in our built in browser. and i guess command click or whatever as well."
nonisolated enum BrowserHistoryEntryClick {
    /// The new tab's disposition for a click with `flags` on `button` (2: the middle button); nil goes to the
    /// entry in the tab itself (a plain click, a gesture mapped to the current tab or a download, no answer).
    static func newTab(flags: NSEvent.ModifierFlags, button: Int, mapping: BrowserLinkClickMapping) -> BrowserNewTabDisposition? {
        let request: [String: Any] = [
            "command": flags.contains(.command), "shift": flags.contains(.shift), "option": flags.contains(.option),
            "button": button, "mapping": mapping.ruleJSON,
        ]
        return (BrowserLinkRulesFFI.link("history_entry_open", request) as? String).flatMap(BrowserNewTabDisposition.init(ruleName:))
    }

    /// The person's `browser.links.*` as `tab`'s engine holds it (the App sets both engines' copies).
    @MainActor static func mapping(of tab: any BrowserTab) -> BrowserLinkClickMapping {
        if let webKit = tab as? WebKitTab { return webKit.engine?.linkClicks ?? .chrome }
        return tab.engineKind == .cef ? CEFRuntime.shared.windowRequests.linkClicks.mapping : .chrome
    }
}

extension BrowserNewTabDisposition {
    /// cmux-browser-rules' `NewTabDisposition` name.
    init?(ruleName: String) {
        switch ruleName {
        case "foregroundTab": self = .foregroundTab
        case "backgroundTab": self = .backgroundTab
        case "linkPlacement": self = .linkPlacement
        case "popup": self = .popup
        case "newWindow": self = .newWindow
        default: return nil
        }
    }
}
