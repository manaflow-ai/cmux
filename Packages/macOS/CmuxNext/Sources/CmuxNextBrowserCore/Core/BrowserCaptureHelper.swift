public import Foundation

/// The Screen Sharing helper (`<app> Helper.app`, the process that runs Computer Use and Screen Sharing) as the
/// browser uses it for pages' screen shares (plans/cmux-next/browser-permissions-shared-helper.md §7.1): Chromium
/// asks cmux, the person picks a display or window, and the helper's capture worker records it under the
/// helper's own Screen Recording grant, so a grant never makes cmux quit and reopen. The App hands the browser a
/// ``Lookup`` (CmuxNextMacScreen's `MacScreenHelper.pageCaptureHelper`); with none, or an engine without the
/// external capture API, pages capture in cmux's process as before.
public nonisolated struct BrowserCaptureHelper: Sendable {
    /// Finds this build's helper, off the main actor (a directory read): nil when the build carries none. Asked
    /// once, when a page first shares its screen.
    public typealias Lookup = @Sendable () async -> BrowserCaptureHelper?

    /// The helper's name as System Settings lists it ("cmux NIGHTLY Helper").
    public var name: String
    /// Whether the helper reads pages' location: its bundle names the Location Services usage macOS shows in its
    /// prompt (`NSLocationUsageDescription`), which a helper without the worker's location (an older or a
    /// separately built one) lacks. Without it pages' location stays in cmux, as before.
    public var readsLocation: Bool
    /// Starts a capture worker (`cmux-screen-sharing __browser-capture`) whose stdin and stdout are `channel`,
    /// with responsibility disclaimed, and reaps it when it exits: its pid, or nil when it did not start. Off the
    /// main actor (it stages and checks the helper's signed copy).
    public var start: @Sendable (_ channel: Int32) async -> Int32?

    public init(name: String, readsLocation: Bool = false, start: @escaping @Sendable (_ channel: Int32) async -> Int32?) {
        self.name = name
        self.readsLocation = readsLocation
        self.start = start
    }
}
