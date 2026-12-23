package import AppKit

/// What cmux Classic's bundle answers (`CmuxClassicEntry` in scripts/cmux-next/classic/embed.patch, which declares
/// this protocol under the same Objective-C name): Classic's windows in this process. Every call is on the main thread.
@MainActor
@objc(CmuxClassicEntryPoint)
package protocol ClassicEntryPoint: NSObjectProtocol {
    /// Another open cmux (an older one in another folder) holds Classic's session. Asked before the first window.
    var anotherCopyIsRunning: Bool { get }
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
    /// Called when a window became key or closed, Classic's or this app's.
    var windowsChanged: (() -> Void)? { get set }
    /// Whether a Classic terminal runs something a quit would end (its programs run in this process, not the daemon).
    var hasBusyTerminals: Bool { get }
    /// Classic's quit question, when `asking` and it has one, then its last save. False: the person cancelled.
    func prepareToQuit(asking: Bool, reply: @escaping (Bool) -> Void)
    /// This app stays open after all: the next quit asks again.
    func quitWasRefused()
    func willTerminate()
    /// True when `url` ends a sign-in Classic started.
    func open(_ url: URL) -> Bool
}
