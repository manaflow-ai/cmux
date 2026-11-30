import Foundation

extension CEFTab {
    /// Runs `body` once the window shows this tab's next frame where its view is now (`true`), or at the deadline
    /// (`false`): the hosted page joins this turn's window fence (``CEFLayerHosting/whenNextFrameShown(timeoutMs:_:)``).
    /// A tab its pane does not show, or not hosted: at once, `false`.
    public func whenNextFrameShown(_ body: @escaping @MainActor (_ shown: Bool) -> Void) {
        guard !isClosed, host.visibleTab === self else { return body(false) }
        host.hostView.layerHosting.whenNextFrameShown(timeoutMs: Self.nextFrameShownTimeoutMs, body)
    }

    /// How long the window's commit waits for the page's frame after a held page moves in (one second: a relaunch's
    /// renderer is busy, and the launch picture covers the wait).
    static let nextFrameShownTimeoutMs: Int32 = 1_000
}
