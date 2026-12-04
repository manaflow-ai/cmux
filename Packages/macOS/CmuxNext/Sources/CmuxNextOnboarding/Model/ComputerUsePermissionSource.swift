public import Foundation

/// Where the computer use step reads the helper's grants and sends the
/// user to grant them. The App answers it from the helper's
/// `cua.permissions` read; `MockComputerUsePermissionSource` stands in for
/// the gallery and tests.
@MainActor
public protocol ComputerUsePermissionSource: AnyObject {
    /// The helper app to drag into a list (its icon and name show on the
    /// tile): a Developer ID signed helper only. Nil when this build has
    /// none (a dev build without a release, NIGHTLY or RC helper installed);
    /// Allow then reports computer use unavailable and offers nothing.
    var helperAppURL: URL? { get }
    /// The grants now, then each change (a grant in System Settings), until the step ends.
    func permissions() -> AsyncStream<ComputerUsePermissions>
    /// Whether the person's own input is behind the gesture being handled now: a click or key from the
    /// HID system, the app's latest input, within the last second. A click or key another process posted
    /// (a computer-use agent, a script) or a call with no input behind it is not (cmux#65901): only the
    /// person's Allow or Return opens System Settings and docks the drag panel. With VoiceOver or Switch
    /// Control on, their presses (no HID event) count too.
    var personGestureNow: Bool { get }
    /// Opens the pane in System Settings.
    func openSettings(_ pane: ComputerUsePermissionPane)
    /// Turns Computer Use on (Allow while the grants report `isOff`), so
    /// the helper starts and its grants can be read.
    func enable()
    /// Restarts the helper and reads its grants again.
    func restart()
    /// Reads the grants again now.
    func recheck()
    /// The helper app was dropped into a list, so a grant may be landing: reads the grants again,
    /// and restarts the helper once if it stops answering while this window shows (macOS's
    /// "Quit & Reopen" after a grant quits it).
    func recheckAfterGrant()
}
