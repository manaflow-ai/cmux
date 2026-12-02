public import Foundation

/// The Screen Sharing helper (`<app> Helper.app`, the process that runs Computer Use and Screen Sharing) as the
/// browser uses it for pages' screen shares (plans/cmux-next/browser-permissions-shared-helper.md §7.1): Chromium
/// asks cmux, the person picks a display or window, and the helper's capture worker records it under the
/// helper's own Screen Recording grant, so a grant never makes cmux quit and reopen. CmuxNextApp makes it from
/// `MacScreenHelper` and ``install()``s it; with none installed, or an engine without the external capture API,
/// pages capture in cmux's process as before (`BrowserSystemCaptureGate`).
public nonisolated struct BrowserCaptureHelper: Sendable {
    /// The helper's name as System Settings lists it ("cmux NIGHTLY Helper").
    public var name: String
    /// Starts a capture worker (`cmux-screen-sharing __browser-capture`) whose stdin and stdout are `channel`,
    /// with responsibility disclaimed, and reaps it when it exits: its pid, or nil when it did not start. Off the
    /// main actor (it stages and checks the helper's signed copy).
    public var start: @Sendable (_ channel: Int32) async -> Int32?

    public init(name: String, start: @escaping @Sendable (_ channel: Int32) async -> Int32?) {
        self.name = name
        self.start = start
    }

    /// Pages' screen shares from now on run in this helper.
    @MainActor public func install() {
        CEFPageCapture.shared.helper = self
    }
}
