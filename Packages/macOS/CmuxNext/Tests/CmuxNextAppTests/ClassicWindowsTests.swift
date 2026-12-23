import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextClassic
import Testing
import UserNotifications

/// cmux Classic's windows in this process (`ClassicWindows`), with a stand-in for Classic's bundle.
@MainActor @Suite(.serialized) struct ClassicWindowsTests {
    final class ClassicWindow: NSWindow {}

    final class Entry: NSObject, ClassicEntryPoint {
        var windows: [NSWindow] = []
        var quits = true
        var asked: [Bool] = []
        var broughtForward = 0
        let bar = NSMenu(title: "Classic")
        var parts: (app: [NSMenuItem], edit: NSMenu, window: [NSMenuItem])?

        func openWindow() {}
        func owns(_ window: NSWindow) -> Bool { window is ClassicWindow }
        var hasWindows: Bool { !windows.isEmpty }
        func bringForward() { broughtForward += 1 }
        func menuBar(titles: [String: String], appItems: [NSMenuItem], editMenu: NSMenu, windowItems: [NSMenuItem]) -> NSMenu? {
            parts = (appItems, editMenu, windowItems)
            return bar
        }
        func prepareToQuit(asking: Bool, reply: @escaping (Bool) -> Void) { asked.append(asking); reply(quits) }
        func willTerminate() {}
        func open(_ url: URL) -> Bool { false }
        func ownsNotification(category: String) -> Bool { false }
        func receive(_ response: UNNotificationResponse, completion: @escaping () -> Void) { completion() }
    }

    static func window(_ type: NSWindow.Type) -> NSWindow {
        let window = type.init(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    static func becomesKey(_ window: NSWindow) {
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    /// The menu bar is Classic's exactly while a Classic window is key, with this app's Quit, Edit and Minimize in it.
    @Test func theMenuBarFollowsTheKeyWindow() throws {
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        let host = MainMenu.make(registry: .standard())
        app.mainMenu = host
        let entry = Entry(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self), new = Self.window(NSWindow.self)
        entry.windows = [old]

        Self.becomesKey(old)
        #expect(app.mainMenu === entry.bar)
        let parts = try #require(entry.parts)
        #expect(parts.app.last?.keyEquivalent == "q")
        #expect(parts.app.contains { $0.action == #selector(NSApplication.hide(_:)) })
        #expect(parts.edit.items.contains { $0.action == #selector(NSText.paste(_:)) })
        #expect(parts.window.first?.action == #selector(NSWindow.performMiniaturize(_:)))

        Self.becomesKey(new)
        #expect(app.mainMenu === host)
        Self.becomesKey(old)
        #expect(app.mainMenu === entry.bar)
    }

    /// Closing the last Classic window gives this app its menu bar back though no window became key.
    @Test func closingTheLastClassicWindowBringsTheMenusBack() async throws {
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        let host = MainMenu.make(registry: .standard())
        app.mainMenu = host
        let entry = Entry(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self)
        entry.windows = [old]
        Self.becomesKey(old)
        #expect(app.mainMenu === entry.bar)
        entry.windows = []
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: old)
        for _ in 0..<50 where app.mainMenu !== host { await Task.yield() }
        #expect(app.mainMenu === host)
        #expect(classic.reopen(hostHasWindow: false) == false)
    }

    /// Classic's Cancel refuses the whole quit; an app that never opened Classic is not held.
    @Test func classicCanRefuseAQuit() async {
        let entry = Entry(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        #expect(await classic.readyToQuit(asking: true))
        classic.begin(entry)
        entry.quits = false
        #expect(await classic.readyToQuit(asking: true) == false)
        entry.quits = true
        #expect(await classic.readyToQuit(asking: false))
        #expect(entry.asked == [true, false])
    }

    /// A Dock click brings back the window that was in front, whichever app version it belongs to.
    @Test func aDockClickReturnsToTheFrontWindow() {
        let entry = Entry(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self), new = Self.window(NSWindow.self)
        entry.windows = [old]
        Self.becomesKey(old)
        #expect(classic.reopen(hostHasWindow: true))
        Self.becomesKey(new)
        #expect(!classic.reopen(hostHasWindow: true))
        #expect(classic.reopen(hostHasWindow: false))
        #expect(entry.broughtForward == 2)
    }

    /// A build without Classic says so and shows no menu row.
    @Test func aBuildWithoutClassicHasNoRow() async {
        let registry = ActionRegistry.standard(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        ClassicWindowHandlers.bind(into: registry, classic: classic)
        #expect(classic.unavailableReason != nil)
        #expect(await classic.openWindow() == classic.unavailableReason)
        #expect(registry.action(for: "newClassicWindow")?.menuHidden?() == true)
    }
}
