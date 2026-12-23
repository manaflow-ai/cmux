package import AppKit
package import UserNotifications

/// What cmux Classic's bundle answers (`CmuxClassicEntry` in scripts/cmux-next/classic/embed.patch, which declares
/// this protocol under the same Objective-C name): Classic's windows in this process. Every call is on the main thread.
@MainActor
@objc(CmuxClassicEntryPoint)
package protocol ClassicEntryPoint: NSObjectProtocol {
    /// Opens a Classic window. The first call starts Classic and brings back the windows it last had.
    func openWindow()
    /// Whether Classic made `window`, or a window Classic made owns it (a sheet, popover or panel).
    func owns(_ window: NSWindow) -> Bool
    var hasWindows: Bool { get }
    /// Brings Classic's last window forward.
    func bringForward()
    /// Classic's menu bar around this app's own rows and its translated `titles` (file, view,
    /// window, help), or nil when this macOS cannot show it (before 14.4).
    func menuBar(titles: [String: String], appItems: [NSMenuItem], editMenu: NSMenu, windowItems: [NSMenuItem]) -> NSMenu?
    /// Classic's quit question, when `asking` and it has one, then its last save. False: the person cancelled.
    func prepareToQuit(asking: Bool, reply: @escaping (Bool) -> Void)
    func willTerminate()
    /// True when `url` ends a sign-in Classic started.
    func open(_ url: URL) -> Bool
    func ownsNotification(category: String) -> Bool
    func receive(_ response: UNNotificationResponse, completion: @escaping () -> Void)
}
