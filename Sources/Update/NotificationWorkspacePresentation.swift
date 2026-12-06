import Foundation

/// Workspace values captured above the popover's lazy rows.
struct NotificationWorkspacePresentation: Equatable {
    var titles: [UUID: String] = [:]
    var colors: [UUID: String] = [:]

    struct Input: Equatable {
        let workspaceIds: Set<UUID>
        let originColorsEnabled: Bool

        /// Coalesce synchronous workspace edits and stop listening when the popover task ends.
        @MainActor
        func observe(
            app: AppDelegate? = AppDelegate.shared,
            update: (NotificationWorkspacePresentation) -> Void
        ) async {
            guard let app, !workspaceIds.isEmpty else {
                update(NotificationWorkspacePresentation())
                return
            }
            let center = NotificationCenter.default
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            var names: [Notification.Name] = [
                .workspaceTitleDidChange, .workspaceColorDidChange,
                .workspaceGroupNameDidChange, .workspaceOrderDidChange,
            ]
            if originColorsEnabled { names.append(.workspaceRemoteConnectionPresentationDidChange) }
            let ids = workspaceIds
            let tokens = names.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { notification in
                    if let id = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                       !ids.contains(id) { return }
                    continuation.yield(())
                }
            }
            defer {
                for token in tokens { center.removeObserver(token) }
                continuation.finish()
            }
            continuation.yield(())
            for await _ in events {
                guard !Task.isCancelled else { break }
                update(NotificationWorkspacePresentation(
                    titles: app.tabTitlesByTabId(for: ids),
                    colors: app.workspaceColorHexByTabId(for: ids, originColorsEnabled: originColorsEnabled)
                ))
            }
        }
    }
}
