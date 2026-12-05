#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's menu bar scene (Prototypes/UiLayerHost `cmux-ui-actions --shoot DIR --scene menu-bar
/// --variant NAME`). The cmux menu bar item's menu (``MenuBarMenuBuilder``) over made-up chats, drawn by
/// ``MenuSheetView`` as an open menu draws it (Leo, 2026-12-01: "we need to be able to actually surface the names of
/// the chats and/or workspaces"). Variants: `names` (chats by name and workspace, each with its agent, state and
/// place), `fallbacks` (no name of its own, an agent-only name, a long name cut in the middle) and `many` (50 active
/// chats: the newest 8, More… and New Agent Chat).
@MainActor
public struct MenuBarUiScene {
    public static let variants = ["names", "fallbacks", "many"]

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

    /// The made-up chats of each variant (no real chat, workspace or machine).
    static func state(_ variant: String) -> MenuBarMenuState {
        let now = Date()
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        let account = MenuBarMenuState.Account(lines: ["Ada Lovelace"], team: "Acme")
        switch variant {
        case "fallbacks":
            return MenuBarMenuState(account: account, unread: .init([
                .init(id: "f1", title: "Claude Code", harness: "claude", harnessName: "Claude Code", workspace: "acme-web",
                      state: "idle", at: ago(3)),
                .init(id: "f2", title: "", harness: "codex", harnessName: "Codex", project: "billing-api", state: "failed", at: ago(9)),
                .init(id: "f3", title: "", harness: "codex", harnessName: "Codex", state: "idle", at: ago(30)),
            ], limit: 100), running: .init([
                .init(id: "f4", title: "migrate-the-invoice-exporter-to-the-new-ledger-schema-and-backfill", harness: "claude",
                      harnessName: "Claude Code", workspace: "payments-platform-monorepo-2026", state: "working", cloud: true, at: ago(1)),
            ], limit: 100))
        case "many":
            // Typed locals: three ternaries inline in one initializer time out the type checker.
            let chats: [MenuBarMenuState.Chat] = (1...50).map { (n: Int) -> MenuBarMenuState.Chat in
                let codex: Bool = n % 2 == 0
                let harness: String = codex ? "codex" : "claude"
                let harnessName: String = codex ? "Codex" : "Claude Code"
                let state: String = n % 5 == 0 ? "input" : "working"
                let at: Date = ago(Double(51 - n))
                return MenuBarMenuState.Chat(id: "m\(n)", title: "task-\(n)", harness: harness, harnessName: harnessName,
                                             workspace: "acme-web", state: state, at: at)
            }
            return MenuBarMenuState(account: account, running: .init(chats, limit: 100))
        default:
            return MenuBarMenuState(account: account, unread: .init([
                .init(id: "n1", title: "fix-login", harness: "claude", harnessName: "Claude Code", workspace: "acme-web",
                      state: "idle", at: ago(2)),
                .init(id: "n2", title: "flaky-upload-test", harness: "codex", harnessName: "Codex", workspace: "acme-api",
                      state: "failed", machine: "studio", at: ago(14)),
            ], limit: 100), running: .init([
                .init(id: "n3", title: "rename-billing-tables", harness: "claude", harnessName: "Claude Code", workspace: "acme-api",
                      state: "input", at: ago(1)),
                .init(id: "n4", title: "dark-mode-polish", harness: "codex", harnessName: "Codex", workspace: "acme-web",
                      state: "working", cloud: true, at: ago(6)),
            ], limit: 100))
        }
    }
}
#endif
