#if DEBUG
public import AppKit
import CmuxNextActions

/// DEBUG ONLY: the UI shell's AgentLanes scene (Prototypes/UiLayerHost `cmux-ui-agentlanes --shoot DIR --scene
/// dock-menu`, goal auto-ui-preview-under-60s). It builds the Dock icon's menu with ``DockMenuBuilder`` over sample
/// chats and choices (Continue, Unread and Recent with their More rows, New Chat in) and lays it out with
/// ``MenuSheetView``, the main menu and its New Chat in submenu each in a window of their own. A push to
/// CmuxNextAgentLanes (a Dock menu row, its order, its strings) gets a before and after without the app.
@MainActor
public struct AgentLanesUiScene {
    public init() {}

    static let chats = DockMenuChats(
        last: .init(id: "c1", title: "Move the sidebar renderer to AppKit"),
        unread: [.init(id: "c2", title: "Approve the schema migration"), .init(id: "c3", title: "Fix the flaky upload test")],
        unreadMore: [.init(id: "c4", title: "Bump the toolchain to 0.17")],
        recent: [.init(id: "c5", title: "Index the docs for search"), .init(id: "c6", title: "Profile the daemon launch"),
                 .init(id: "c7", title: DockMenuChats.title("Ship the palette ranking with the new scorer and its tests"))],
        recentMore: [.init(id: "c8", title: "Trim the release notes")])

    static let choices = DockMenuChoices(
        harnesses: [.init(id: "claude", title: "Claude Code"), .init(id: "codex", title: "Codex")],
        machines: [.init(id: "local", title: "This Mac"), .init(id: "cloud", title: "Cloud")])

    /// Opens the scene's windows and returns what the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let menu = DockMenuBuilder.menu(chats: chats, choices: choices, target: nil, action: NSSelectorFromString("noop:"))
        var held: [AnyObject] = [open(menu, title: "Dock menu")]
        if let submenu = menu.items.first(where: { $0.title == DockMenuStrings.newChatIn })?.submenu {
            held.append(open(submenu, title: DockMenuStrings.newChatIn))
        }
        return held
    }

    private static func open(_ menu: NSMenu, title: String) -> NSWindow {
        let sheet = MenuSheetView(menu: menu)
        let size = sheet.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = sheet
        window.setContentSize(size)
        window.orderFrontRegardless()
        sheet.layoutSubtreeIfNeeded()
        return window
    }
}
#endif
