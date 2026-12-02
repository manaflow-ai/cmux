import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import Testing

/// Send to Chief on selected text is gone (Lawrence, 2026-12-01: "get rid of 'send to chief'"):
/// the app binds no handler for it, and the Markdown and editor pages' selection menu adds only
/// Send To… after Comment… and Quote in Chat. The catalog side (no action, string or row in a
/// terminal, browser, palette, CLI or MCP surface) is cmux-action-catalog's
/// send_selection_to_chief_removed test.
@MainActor
struct SendToChiefRemovedTests {
    @Test func theAppHasNoSendToChiefAndKeepsSendTo() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)

        #expect(!services.registry.isBound("home.sendSelectionToChief"))
        #expect(services.registry.isBound("home.sendSelectionTo"))
        #expect(FilePageService.selectionSendActions == ["home.sendSelectionTo"])
        let titles = FilePageService.selectionSendActions.compactMap { services.registry.title(for: $0) }
        #expect(!titles.contains { $0.localizedCaseInsensitiveContains("Chief") }, "\(titles)")
    }
}
