import AppKit
import CmuxCommandPalette
import Foundation

extension Notification.Name {
    /// Asks the main window (the notification's object) to open find-window.
    static let findTmuxWindowRequested = Notification.Name(CommandPaletteRequestKind.findTmuxWindow.notificationName)
}

extension AppDelegate {
    /// Opens find-window for its shortcut while any mirrored tmux pane exists.
    /// Returns whether the event was used. The shortcut router calls this after its
    /// marked-text check, so a find-window binding without Command (such as Control-F)
    /// leaves the key to an input method that is composing.
    func routeFindTmuxWindowShortcut(event: NSEvent, targetWindow: NSWindow?) -> Bool {
        guard hasRemoteTmuxFindWindowCandidates,
              matchConfiguredShortcut(event: event, action: .findTmuxWindow) else { return false }
        requestRemoteTmuxFindWindow(preferredWindow: targetWindow, source: "shortcut.findTmuxWindow")
        return true
    }

    /// Opens find-window, the panel that searches every mirrored tmux pane.
    func requestRemoteTmuxFindWindow(preferredWindow: NSWindow? = nil, source: String = "api.findTmuxWindow") {
        postCommandPaletteRequest(
            kind: .findTmuxWindow,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    /// Whether any mirrored tmux pane exists for find-window to search.
    var hasRemoteTmuxFindWindowCandidates: Bool {
        remoteTmuxController.sessionMirrors.values.contains {
            !$0.connection.exited && $0.mirroredWorkspaceId != nil
        }
    }

    /// The find-window model for one opening of the panel.
    ///
    /// - Parameters:
    ///   - focusedWorkspaceId: searched first and listed first.
    ///   - jumper: opens the find bar for a content match, one jump at a time.
    ///   - didJump: called after a result was activated, so the panel can close.
    func makeRemoteTmuxFindWindowModel(
        focusedWorkspaceId: UUID?,
        jumper: RemoteTmuxFindWindowJumper,
        didJump: @escaping @MainActor () -> Void
    ) -> RemoteTmuxFindWindowModel {
        RemoteTmuxFindWindowModel(environment: .init(
            candidates: { [weak self] in
                guard let self else { return [] }
                let order = self.mainWindowContexts.values
                    .sorted { $0.windowId.uuidString < $1.windowId.uuidString }
                    .flatMap { $0.tabManager.tabs.map(\.id) }
                return self.remoteTmuxController.findWindowCandidates(
                    workspaceOrder: order,
                    focusedWorkspaceId: focusedWorkspaceId
                )
            },
            readText: { [weak self] candidate, budget in
                await self?.remoteTmuxController.readFindWindowText(for: candidate, budget: budget)
            },
            jump: { [weak self] result in
                didJump()
                self?.jumpToRemoteTmuxFindWindowResult(result, jumper: jumper)
            },
            paneActivity: { [weak self] hostKey in
                await self?.remoteTmuxController.findWindowPaneActivity(hostKey: hostKey)
            },
            textCache: .shared
        ))
    }

    /// Goes to a find-window result: selects its workspace and tab, focuses the
    /// pane, and for a content match opens the pane's find bar on the matched text
    /// so the surface scrolls to it. A match older than the attach seed reached
    /// loads the pane's full tmux history first.
    func jumpToRemoteTmuxFindWindowResult(_ result: RemoteTmuxFindWindowResult, jumper: RemoteTmuxFindWindowJumper) {
        let candidate = result.candidate
        guard let context = mainWindowContexts.values.first(where: { context in
            context.tabManager.tabs.contains { $0.id == candidate.workspaceId }
        }), let workspace = context.tabManager.tabs.first(where: { $0.id == candidate.workspaceId }) else {
            NSSound.beep()
            return
        }
        _ = focusMainWindow(windowId: context.windowId)
        context.tabManager.selectTab(workspace)
        TerminalController.shared.setActiveTabManager(context.tabManager)
        guard let surfaceId = candidate.surfaceId else { return }
        context.tabManager.focusSurface(tabId: workspace.id, surfaceId: surfaceId)
        guard case let .content(hit) = result.match,
              !hit.matchedText.isEmpty,
              let panel = workspace.terminalPanel(for: surfaceId) else { return }
        let tabManager = context.tabManager
        jumper.jump(
            loadsFullHistoryFirst: hit.isBeyondAttachSeed,
            reseed: { [weak self] in
                guard let search = self?.remoteTmuxController.fullHistorySearch(forSurfaceId: surfaceId) else {
                    return .failed
                }
                return await search.loadForFindWindowJump()
            },
            isStillTarget: { [weak tabManager, weak workspace] in
                guard let tabManager, let workspace else { return false }
                return tabManager.selectedTabId == workspace.id && workspace.focusedSurfaceId == surfaceId
            },
            openSearch: { [weak panel] in
                guard let surface = panel?.surface else { return }
                _ = startOrFocusTerminalSearch(surface, initialNeedle: hit.matchedText)
            }
        )
    }
}
