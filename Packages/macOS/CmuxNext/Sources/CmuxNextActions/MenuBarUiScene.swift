#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's menu bar scene (Prototypes/UiLayerHost `cmux-ui-actions --shoot DIR --scene menu-bar
/// --variant NAME`). The cmux menu bar item's menu (``MenuBarMenuBuilder``) over made-up chats, drawn by
/// ``MenuSheetView`` as an open menu draws it (Leo, 2026-12-01: "we need to be able to actually surface the names of
/// the chats and/or workspaces"). Variants: `names` (chats by name and workspace) and `fallbacks` (no name of its own,
/// an agent-only name, a long name cut in the middle).
@MainActor
public struct MenuBarUiScene {
    public static let variants = ["names", "fallbacks"]

    public init() {}

    /// Opens the variant's window and returns what the caller keeps alive for the shot.
    public static func show(variant: String) -> [AnyObject] {
        let registry = ActionRegistry.standard()
        let menu = NSMenu()
        MenuBarMenuBuilder(registry: registry).fill(menu, state: state(variant), chatImage: { _ in
            NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil)
        })
        let sheet = MenuSheetView(menu: menu)
        let size = sheet.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Menu bar: \(variant)"
        window.isReleasedWhenClosed = false
        window.contentView = sheet
        window.setContentSize(size)
        window.orderFrontRegardless()
        sheet.layoutSubtreeIfNeeded()
        return [registry, window]
    }

    /// The made-up chats of each variant (no real chat or workspace).
    static func state(_ variant: String) -> MenuBarMenuState {
        let account = MenuBarMenuState.Account(lines: ["Ada Lovelace"], team: "Acme")
        switch variant {
        case "fallbacks":
            return MenuBarMenuState(account: account, unread: .init([
                .init(id: "f1", title: "Claude Code", harness: "claude", workspace: "acme-web"),
                .init(id: "f2", title: "", harness: "codex", project: "billing-api"),
                .init(id: "f3", title: "", harness: "codex"),
            ]), running: .init([
                .init(id: "f4", title: "migrate-the-invoice-exporter-to-the-new-ledger-schema-and-backfill", harness: "claude",
                      workspace: "payments-platform-monorepo-2026"),
            ]))
        default:
            return MenuBarMenuState(account: account, unread: .init([
                .init(id: "n1", title: "fix-login", harness: "claude", workspace: "acme-web"),
                .init(id: "n2", title: "flaky-upload-test", harness: "codex", workspace: "acme-api"),
            ]), running: .init([
                .init(id: "n3", title: "rename-billing-tables", harness: "claude", workspace: "acme-api"),
                .init(id: "n4", title: "dark-mode-polish", harness: "codex", workspace: "acme-web"),
            ]))
        }
    }
}
#endif
