import AppKit
import CmuxNextBrowserCore

/// Where a click on Back, Forward or a row of their history menus opens that entry: the rule is
/// cmux-browser-rules' `history_entry_open` (op `browser_rules_history_entry_open`), the same gesture and
/// `browser.links.*` mapping a page's link follows. Leo, 2026-12-11: "let's get middle clicking opening new tabs
/// working in our built in browser. and i guess command click or whatever as well."
public nonisolated struct BrowserHistoryEntryClick {
    public nonisolated init() {}
    /// The new tab's disposition for a click with `flags` on `button` (2: the middle button); nil goes to the
    /// entry in the tab itself (a plain click, a gesture mapped to the current tab or a download, no answer).
    static func newTab(flags: NSEvent.ModifierFlags, button: Int, mapping: BrowserLinkClickMapping) -> BrowserNewTabDisposition? {
        let request: [String: Any] = [
            "command": flags.contains(.command), "shift": flags.contains(.shift), "option": flags.contains(.option),
            "button": button, "mapping": mapping.ruleJSON,
        ]
        return (BrowserLinkRulesFFI.link("history_entry_open", request) as? String).flatMap(BrowserNewTabDisposition.init(ruleName:))
    }

    /// How a History page row opens: `newTab` (the page asked for one) or the click's new tab.
    /// `nil` keeps the entry in the current tab. The complete disposition is returned so custom
    /// `browser.links.*` choices such as link placement and new window survive the History page path.
    @MainActor public static func opening(newTab: Bool, button: Int, command: Bool, shift: Bool) -> BrowserNewTabDisposition? {
        opening(newTab: newTab, button: button, command: command, shift: shift, mapping: personMapping)
    }

    @MainActor static func opening(newTab: Bool, button: Int, command: Bool, shift: Bool,
                                   mapping: BrowserLinkClickMapping) -> BrowserNewTabDisposition? {
        let flags: NSEvent.ModifierFlags = [command ? .command : [], shift ? .shift : []]
        if button == 2 || command, let disposition = Self.newTab(flags: flags, button: button, mapping: mapping) {
            return disposition
        }
        return newTab ? .foregroundTab : nil
    }

    /// The person's `browser.links.*` (the App sets the Chromium runtime's copy, as WebKit's).
    @MainActor static var personMapping: BrowserLinkClickMapping { CEFRuntime.shared.windowRequests.linkClicks.mapping }

    /// The person's `browser.links.*` as `tab`'s engine holds it (the App sets both engines' copies).
    @MainActor static func mapping(of tab: any BrowserTab) -> BrowserLinkClickMapping {
        if let webKit = tab as? WebKitTab { return webKit.engine?.linkClicks ?? .chrome }
        return personMapping
    }
}

extension BrowserNewTabDisposition {
    /// cmux-browser-rules' `NewTabDisposition` name.
    nonisolated init?(ruleName: String) {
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
