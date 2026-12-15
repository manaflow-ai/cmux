import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import Testing

/// Send to Chief on selected text is gone (Lawrence, 2026-12-01: "get rid of 'send to chief'"):
/// the terminal and browser selection menus the app builds offer Send To… and no Send to Chief (the
/// Markdown and editor pages add only Send To…, FilePageService.installSelectionMenu). The catalog
/// side (no action, string or row in any surface) is cmux-action-catalog's
/// send_selection_to_chief_removed test.
@MainActor
struct SendToChiefRemovedTests {
    private func rows(_ menu: NSMenu) -> [(id: ActionID?, title: String)] {
        menu.items.flatMap { item in
            [(ActionRegistry.menuRun(of: item)?.id, item.title)] + (item.submenu.map(rows) ?? [])
        }
    }

    @Test(arguments: [ActionMenuContext.terminalSelection, .browserSelection])
    func theSelectionMenuHasNoSendToChief(context: ActionMenuContext) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let registry = services.registry
        registry.context = ActionContext(rawValue: .max)
        let arguments: [String: ActionValue] = context == .browserSelection ? ["text": .string("hello")] : [:]
        let menu = registry.makeContextMenu(for: context, target: ActionTargetRef(kind: .tab, id: "tab_1"),
                                            entries: ContextMenuCatalog.shared.entries(for: context), arguments: arguments)
        let shown = rows(menu)
        #expect(!shown.contains { $0.id == "home.sendSelectionToChief" }, "\(shown.map(\.title))")
        #expect(!shown.contains { $0.title.localizedCaseInsensitiveContains("Chief") }, "\(shown.map(\.title))")
        if context == .browserSelection {
            #expect(shown.contains { $0.id == "home.sendSelectionTo" }, "\(shown.map(\.title))")
        } else {
            #expect(!shown.contains { $0.id == "home.sendSelectionTo" }, "\(shown.map(\.title))")
            // Comment… is gated on Labs comment threads and a workspace agent chat
            // (TerminalHandlers.commentTarget); this bare app has neither, so the row stays out of the menu.
            #expect(services.settings?.snapshot.commentThreads != true)
            #expect(!shown.contains { $0.id == "terminal.sendSelectionToChat" }, "\(shown.map(\.title))")
            #expect(shown.contains { $0.id == "terminalCopy" }, "\(shown.map(\.title))")
        }
    }
}
