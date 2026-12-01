import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemonService
import CmuxNextWindowRules
import Foundation

/// The one user-initiated Open Chat path shared by the palette, notifications and the New Tab
/// page. Until the engine's chat index is ported it only shows a tab that already runs the chat.
@MainActor
final class ChatsOpenCoordinator {
    private weak var services: AppServices?
    /// A click while this Mac's sessions restore waits there and opens once they are ready.
    let pending: PendingSessionOpen

    init(services: AppServices) {
        self.services = services
        pending = PendingSessionOpen(daemon: services.daemon, activeWindow: { [weak services] in services?.windows.active },
                                     openWindows: { [weak services] in services?.windows.controllers.map { $0 as AnyObject } ?? [] },
                                     show: { [weak services] in services?.refusalHUD.show($0, in: services?.windows.active?.window ?? services?.keyWindowSource()) })
    }

    /// Open in Terminal (the row's right-click menu): the same as Open now.
    func openInTerminal(_ key: String) { open(key, inTerminal: true) }

    /// Shows the tab that already runs chat `key` (`<harness>:<session id>`), scrolled to `reveal`.
    /// While this Mac's sessions are not ready, the click waits and runs once they are
    /// (``PendingSessionOpen``). A chat that no tab runs does not open: there is no chat index now.
    /// `page`, `watch` and `inTerminal` are kept for the callers and have no effect now.
    func open(_ key: String, inTerminal: Bool = false, watch: Bool = false, replacing page: String? = nil, reveal: String? = nil) {
        if pending.holds({ [weak self] in self?.open(key, inTerminal: inTerminal, watch: watch, replacing: page, reveal: reveal) }) { return }
        _ = revealRunning(key, reveal: reveal)
    }

    /// Shows the tab that already shows chat `key`: the agent chat resuming it, else a live
    /// terminal running it (the lookup `cmux://agent` links use). False when no tab shows it.
    private func revealRunning(_ key: String, reveal: String? = nil) -> Bool {
        guard let services else { return false }
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        // The key names Claude Code `claude-code`; tabs and terminals name it `claude`.
        guard let harness = WindowRules().agentHarness(parts.first), let session = parts.count == 2 ? parts[1] : nil else { return false }
        return services.revealedAgentSessionTab(harness: harness, session: session).map { (shown) -> Void in
            if let reveal, shown.adopted { services.agentTabs.revealTurn(reveal, in: shown.tab) } } != nil
    }
}
