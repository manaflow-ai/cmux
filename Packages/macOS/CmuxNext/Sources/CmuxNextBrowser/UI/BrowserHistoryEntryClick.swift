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

    /// A History page row's middle click or Cmd-click: the new tab's disposition from `browser.links.*`, so custom
    /// choices such as link placement and new window survive the History page path. Every other open (a plain
    /// double-click, Enter, the menu's Open in New Tab) is nil: it keeps the History restorer's own routing and the
    /// entry's recorded profile, exactly as before middle clicks were read.
    @MainActor public static func opening(button: Int, command: Bool, shift: Bool) -> BrowserNewTabDisposition? {
        opening(button: button, command: command, shift: shift, mapping: personMapping)
    }

    @MainActor public static func opening(button: Int, command: Bool, shift: Bool,
                                          mapping: BrowserLinkClickMapping) -> BrowserNewTabDisposition? {
        guard button == 2 || command else { return nil }
        return Self.newTab(flags: [command ? .command : [], shift ? .shift : []], button: button, mapping: mapping)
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

/// Where a History entry's page opens. With no `click` (a plain open, Enter, the menu's Open in New Tab, a palette
/// page) it is the routing from before middle clicks were read: the selected browser tab loads it unless a new tab
/// was asked for, else a new tab with the entry's recorded profile. Only a History row's middle click or Cmd-click
/// (`click`, `BrowserHistoryEntryClick.opening`) changes it: a new tab with the recorded profile, or, for an entry
/// with no recorded profile, a browser page's own request for a placement or a window (a new tab when no browser
/// page is open).
public nonisolated enum BrowserHistoryPageRoute: Hashable, Sendable {
    case loadInSelectedTab
    case newTab(background: Bool, profile: String?)
    case request(BrowserNewTabDisposition)

    public static func of(newTab: Bool, selectedBrowser: Bool, anyBrowser: Bool, profile: String?,
                          click: BrowserNewTabDisposition?) -> Self {
        switch click {
        case nil: !newTab && selectedBrowser ? .loadInSelectedTab : .newTab(background: false, profile: profile)
        case .foregroundTab?: .newTab(background: false, profile: profile)
        case .backgroundTab?: .newTab(background: true, profile: profile)
        // A request goes through an open browser page and takes that page's profile, so only an entry with no
        // recorded profile may use it; an entry with a profile opens a new tab with that profile.
        case let other?: anyBrowser && profile == nil ? .request(other) : .newTab(background: false, profile: profile)
        }
    }
}
