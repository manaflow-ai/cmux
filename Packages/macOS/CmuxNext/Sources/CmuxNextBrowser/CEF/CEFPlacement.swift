import CoreGraphics

/// How the next tab a window request sent to a window opens: its
/// disposition and, for a popup, the window features the page gave.
nonisolated struct CEFPlacement: Equatable, Sendable {
    var disposition: BrowserNewTabDisposition
    var bounds: CGRect?
    /// The page whose window request this is (a Shift-click), 0 for none: the tab Chromium then makes names no opener.
    var opener: Int32 = 0

    /// The popup features to use: the renderer's (OnBeforePopup, reported
    /// at creation), whose zero x and y mean the page gave no position,
    /// else the window request's bounds (`chrome.windows.create`, where
    /// Chromium has no renderer features). The request's own x and y are
    /// always set: Chromium fills in a default position.
    static func resolvedBounds(request: CGRect?, created: CGRect?) -> CGRect? {
        created ?? request
    }
}

/// Placements by Chromium window id, oldest first.
nonisolated struct CEFPlacementQueue: Equatable, Sendable {
    private var queues: [Int32: [CEFPlacement]] = [:]

    mutating func record(window: Int32, _ placement: CEFPlacement) {
        queues[window, default: []].append(placement)
    }

    mutating func take(window: Int32) -> CEFPlacement? {
        guard var queue = queues[window], !queue.isEmpty else { return nil }
        let first = queue.removeFirst()
        queues[window] = queue.isEmpty ? nil : queue
        return first
    }

    /// Withdraws the newest placement of `window` (one recorded for a tab
    /// that was never created).
    mutating func withdrawLast(window: Int32) {
        guard var queue = queues[window], !queue.isEmpty else { return }
        queue.removeLast()
        queues[window] = queue.isEmpty ? nil : queue
    }
}
