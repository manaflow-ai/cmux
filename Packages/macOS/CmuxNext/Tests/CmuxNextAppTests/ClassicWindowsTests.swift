import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextClassic
import Testing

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

        var anotherCopyIsRunning = false
        var opened = 0
        func openWindow() { opened += 1 }
        func owns(_ window: NSWindow) -> Bool { window is ClassicWindow }
        var hasWindows: Bool { !windows.isEmpty }
        func bringForward() { broughtForward += 1 }
        func menuBar(titles: [String: String], appItems: [NSMenuItem], editMenu: NSMenu, windowItems: [NSMenuItem]) -> NSMenu? {
            parts = (appItems, editMenu, windowItems)
            return bar
        }
        func prepareToQuit(asking: Bool, reply: @escaping (Bool) -> Void) { asked.append(asking); reply(quits) }
        var windowsChanged: (() -> Void)?
        var hasBusyTerminals = false
        var refusals = 0, terminations = 0
        func quitWasRefused() { refusals += 1 }
        func willTerminate() { terminations += 1 }
        func open(_ url: URL) -> Bool { false }
    }

    /// The key window as `ClassicWindows` reads it, and Classic's report that it changed.
    @MainActor final class Keys {
        var window: NSWindow?
        func classic() -> ClassicWindows {
            ClassicWindows(plugIns: nil, menuTitles: { [:] }, keyWindow: { [self] in window })
        }
    }

    static func window(_ type: NSWindow.Type) -> NSWindow {
        let window = type.init(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// The menu bar is Classic's exactly while a Classic window is key, with this app's Quit, Edit and Minimize in it.
    @Test func theMenuBarFollowsTheKeyWindow() throws {
        let keys = Keys()
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        let host = MainMenu.make(registry: .standard())
        app.mainMenu = host
        let entry = Entry(), classic = keys.classic()
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self), new = Self.window(NSWindow.self)
        entry.windows = [old]

        keys.window = old
        entry.windowsChanged?()
        #expect(app.mainMenu === entry.bar)
        let parts = try #require(entry.parts)
        #expect(parts.app.last?.keyEquivalent == "q")
        #expect(parts.app.contains { $0.action == #selector(NSApplication.hide(_:)) })
        #expect(parts.edit.items.contains { $0.action == #selector(NSText.paste(_:)) })
        #expect(parts.window.map(\.action) == [#selector(NSWindow.performMiniaturize(_:)), #selector(NSWindow.performZoom(_:))])

        // Help's search field makes the open menu key: swapping the bar under it would close it.
        let openMenu = Self.window(NSWindow.self)
        openMenu.level = .popUpMenu
        keys.window = openMenu
        entry.windowsChanged?()
        #expect(app.mainMenu === entry.bar)

        keys.window = new
        entry.windowsChanged?()
        #expect(app.mainMenu === host)
        keys.window = old
        entry.windowsChanged?()
        #expect(app.mainMenu === entry.bar)
    }

    /// macOS fills `NSApp.windowsMenu` again each time it is set, so switching leaves this app's Window menu alone and
    /// Classic's copies what macOS put there, without this app's own rows.
    @Test func switchingLeavesTheWindowMenusAsTheyAre() throws {
        let keys = Keys()
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        app.mainMenu = MainMenu.make(registry: .standard())
        let host = try #require(app.windowsMenu)
        host.insertItem(withTitle: "Fill", action: nil, keyEquivalent: "", at: 0)
        host.addItem(.separator())
        host.addItem(withTitle: "An Open Window", action: #selector(NSWindow.makeKeyAndOrderFront(_:)), keyEquivalent: "")
        let entry = Entry(), classic = keys.classic()
        let window = NSMenuItem(title: "Window", action: nil, keyEquivalent: ""), help = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Window")
        menu.addItem(withTitle: "Task Manager", action: nil, keyEquivalent: "")
        window.submenu = menu
        entry.bar.items = [window, help]
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self), new = Self.window(NSWindow.self)
        entry.windows = [old]
        let before = host.items
        for _ in 0..<3 {
            keys.window = old
            entry.windowsChanged?()
            // Classic's own rows are found though macOS put its rows first.
            #expect(entry.parts?.window.map(\.action) == [#selector(NSWindow.performMiniaturize(_:)), #selector(NSWindow.performZoom(_:))])
            menu.delegate?.menuNeedsUpdate?(menu)
            let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
            #expect(titles.first == "Task Manager" && titles.last == "An Open Window")
            #expect(Set(titles).count == titles.count)
            #expect(!menu.items.contains { $0.representedObject is String })
            keys.window = new
            entry.windowsChanged?()
            #expect(app.windowsMenu === host && host.items == before)
        }
    }

    /// Closing the last Classic window gives this app its menu bar back though no window became key.
    @Test func closingTheLastClassicWindowBringsTheMenusBack() {
        let keys = Keys()
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        let host = MainMenu.make(registry: .standard())
        app.mainMenu = host
        let entry = Entry(), classic = keys.classic()
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self)
        entry.windows = [old]
        keys.window = old
        entry.windowsChanged?()
        #expect(app.mainMenu === entry.bar)
        entry.windows = []
        keys.window = nil
        entry.windowsChanged?()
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
        // Whoever refused the quit, Classic forgets its own Yes; its cleanup runs once, whichever quit step comes first.
        classic.quitWasRefused()
        #expect(entry.refusals == 1)
        classic.willTerminate()
        classic.willTerminate()
        #expect(entry.terminations == 1)
    }

    /// Two copies of cmux would save over each other's Classic session, so the second does not start it.
    @Test func anotherOpenCopyKeepsClassicClosed() async throws {
        let plugIns = FileManager.default.temporaryDirectory.appending(path: "classic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plugIns.appending(path: "CmuxClassic.bundle"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plugIns) }
        let entry = Entry()
        entry.anotherCopyIsRunning = true
        let classic = ClassicWindows(plugIns: plugIns, menuTitles: { [:] }, load: { _ in entry })
        #expect(classic.unavailableReason == nil)
        #expect(await classic.openWindow() != nil && entry.opened == 0)
        // The other copy quit: the same command works without a relaunch.
        entry.anotherCopyIsRunning = false
        #expect(await classic.openWindow() == nil && entry.opened == 1)
    }

    /// An app with no window open may have no Dock icon: it is told before each Classic window, and once none is left.
    @Test func theAppLeavesAndReentersBackgroundModeWithClassic() {
        var told: [String] = []
        let entry = Entry(), keys = Keys()
        let classic = ClassicWindows(plugIns: nil, menuTitles: { [:] }, willOpen: { told.append("opens after \(entry.opened)") },
                                     noneOpen: { told.append("none") }, keyWindow: { keys.window })
        entry.windows = [Self.window(ClassicWindow.self)]
        classic.begin(entry)
        #expect(classic.openAnotherWindow() && told == ["opens after 0"] && entry.opened == 1)
        entry.windows = []
        entry.windowsChanged?()
        #expect(told == ["opens after 0", "none"])
    }

    /// A Dock click brings back the window that was in front, whichever app version it belongs to.
    @Test func aDockClickReturnsToTheFrontWindow() {
        let keys = Keys()
        let entry = Entry(), classic = keys.classic()
        classic.begin(entry)
        let old = Self.window(ClassicWindow.self), new = Self.window(NSWindow.self)
        entry.windows = [old]
        keys.window = old
        entry.windowsChanged?()
        #expect(classic.reopen(hostHasWindow: true))
        keys.window = new
        entry.windowsChanged?()
        #expect(!classic.reopen(hostHasWindow: true))
        #expect(classic.reopen(hostHasWindow: false))
        #expect(entry.broughtForward == 2)
    }

    /// A build without Classic says so and shows no menu row.
    @Test func aBuildWithoutClassicHasNoRow() async {
        let registry = ActionRegistry.standard(), classic = ClassicWindows(plugIns: nil, menuTitles: { [:] })
        classic.bind(into: registry)
        #expect(classic.unavailableReason != nil)
        #expect(await classic.openWindow() == classic.unavailableReason)
        #expect(registry.action(for: "newClassicWindow")?.menuHidden?() == true)
    }
}
