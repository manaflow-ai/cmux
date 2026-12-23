package import AppKit
import os
package import UserNotifications

/// cmux Classic's windows beside this app's own (File > New Classic Window; plans/cmux-next/classic-side-by-side.md).
///
/// Classic ships as `Contents/PlugIns/CmuxClassic.bundle` and runs in this process under this bundle id, so it reads
/// and writes the preferences, session and sign-in it always had. Nothing of it is loaded before the first Classic
/// window. From then on its windows get their events untouched, bring their own menu bar while one is key, and are
/// asked before a quit.
@MainActor
package final class ClassicWindows {
    private let bundleURL: URL?
    private let menuTitles: () -> [String: String]
    private var entry: (any ClassicEntryPoint)?
    private var opening: Task<String?, Never>?
    private var observers: [any NSObjectProtocol] = []
    /// This app's menu bar while Classic's is up.
    private var hostMenus: MenuBar?
    private var classicMenus: MenuBar?
    /// The window that was key last is Classic's (a Dock click brings that one forward).
    private var wasFront = false
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "classic")

    struct MenuBar {
        let main: NSMenu
        let windows: NSMenu?
        let help: NSMenu?
    }

    /// `menuTitles`: this app's own titles for `file`, `view`, `window` and `help`, read when Classic's menu bar is made.
    package init(plugIns: URL? = Bundle.main.builtInPlugInsURL, menuTitles: @escaping () -> [String: String]) {
        self.menuTitles = menuTitles
        let url = plugIns?.appendingPathComponent("CmuxClassic.bundle", isDirectory: true)
        bundleURL = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Whether this build carries Classic.
    package var isBundled: Bool { bundleURL != nil }
    package var unavailableReason: String? { isBundled ? nil : ClassicStrings.notBundled }

    /// Opens a Classic window; the reason when it could not.
    package func openWindow() async -> String? {
        if let entry { entry.openWindow(); return nil }
        // A second press while Classic loads waits for the same start.
        if let opening { return await opening.value }
        guard let bundleURL else { return ClassicStrings.notBundled }
        let task = Task { await start(bundleURL) }
        opening = task
        let failure = await task.value
        opening = nil
        return failure
    }

    private func start(_ url: URL) async -> String? {
        do {
            // Mapping and checking the bundle's program takes longer than a frame: off the main thread.
            try await Task.detached(priority: .userInitiated) { try Self.load(url) }.value
        } catch {
            logger.error("Classic did not load: \(String(describing: error), privacy: .public)")
            return ClassicStrings.didNotOpen
        }
        guard let type = Bundle(url: url)?.principalClass as? NSObject.Type,
              let entry = type.init() as? any ClassicEntryPoint else {
            logger.error("Classic's bundle has no entry point")
            return ClassicStrings.didNotOpen
        }
        begin(entry)
        entry.openWindow()
        return nil
    }

    private nonisolated static func load(_ url: URL) throws {
        guard let bundle = Bundle(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        try bundle.loadAndReturnError()
    }

    /// Follows the key window from here on.
    package func begin(_ entry: any ClassicEntryPoint) {
        self.entry = entry
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated { self?.becameKey(window) } // main-proof: AppKit posts window notifications on main
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
                // The next main turn: the window still counts while this is posted.
                Task { @MainActor in self?.windowClosed() } // task-owner: one check, ends at once
            },
        ]
        becameKey(NSApp?.keyWindow)
    }

    package var hasWindows: Bool { entry?.hasWindows ?? false }

    package func owns(_ window: NSWindow?) -> Bool {
        guard let entry, let window else { return false }
        return entry.owns(window)
    }

    // MARK: Menu bar

    private func becameKey(_ window: NSWindow?) {
        guard let window else { return }
        wasFront = owns(window)
        wasFront ? showClassicMenus() : showHostMenus()
    }

    private func windowClosed() {
        guard let entry, !entry.hasWindows else { return }
        wasFront = false
        showHostMenus()
    }

    private func showClassicMenus() {
        guard hostMenus == nil, let entry, let app = NSApp, let host = app.mainMenu else { return }
        if classicMenus == nil {
            let parts = ClassicMenuParts(host: host, windows: app.windowsMenu)
            guard let bar = entry.menuBar(
                titles: menuTitles(), appItems: parts.app, editMenu: parts.edit, windowItems: parts.window
            ) else { return }
            classicMenus = MenuBar(main: bar, windows: bar.items.dropLast().last?.submenu, help: bar.items.last?.submenu)
        }
        guard let classicMenus else { return }
        hostMenus = MenuBar(main: host, windows: app.windowsMenu, help: app.helpMenu)
        show(classicMenus, in: app)
    }

    private func showHostMenus() {
        guard let hostMenus, let app = NSApp else { return }
        self.hostMenus = nil
        show(hostMenus, in: app)
    }

    private func show(_ bar: MenuBar, in app: NSApplication) {
        app.mainMenu = bar.main
        app.windowsMenu = bar.windows
        app.helpMenu = bar.help
    }

    // MARK: The app's own events

    /// A Dock click: Classic's window when it was in front, or when this app has none to show.
    package func reopen(hostHasWindow: Bool) -> Bool {
        guard let entry, entry.hasWindows, wasFront || !hostHasWindow else { return false }
        entry.bringForward()
        return true
    }

    /// Classic's question and last save, before this app's own quit steps. False: the person cancelled the quit.
    package func readyToQuit(asking: Bool) async -> Bool {
        guard let entry else { return true }
        return await withCheckedContinuation { continuation in
            entry.prepareToQuit(asking: asking) { continuation.resume(returning: $0) }
        }
    }

    package func willTerminate() { entry?.willTerminate() }

    package func opens(_ url: URL) -> Bool { entry?.open(url) ?? false }

    /// A click on a banner Classic posted: true when Classic took it and calls `completion` itself.
    package func takes(_ response: UNNotificationResponse, completion: @escaping () -> Void) -> Bool {
        guard let entry, entry.ownsNotification(category: response.notification.request.content.categoryIdentifier) else { return false }
        entry.receive(response, completion: completion)
        return true
    }
}

/// This app's rows that Classic's menu bar shows too: About, Hide and Quit; Edit; Minimize and Zoom.
@MainActor
struct ClassicMenuParts {
    let app: [NSMenuItem]
    let edit: NSMenu
    let window: [NSMenuItem]

    init(host: NSMenu, windows: NSMenu?) {
        let appRows = host.items.first?.submenu?.items ?? []
        let kept = [#selector(NSApplication.hide(_:)), #selector(NSApplication.hideOtherApplications(_:)),
                    #selector(NSApplication.unhideAllApplications(_:))]
        // About is the menu's first row and Quit its last; Hide and its neighbours are found by what they do.
        var rows = appRows.prefix(1).map(Self.copy)
        rows += appRows.filter { $0.action.map(kept.contains) ?? false }.map(Self.copy)
        rows.append(.separator())
        if appRows.count > 1, let quit = appRows.last { rows.append(Self.copy(quit)) }
        app = rows
        let editItem = host.items.first { $0.submenu?.items.contains { $0.action == #selector(NSText.copy(_:)) } ?? false }
        edit = editItem?.submenu.flatMap { $0.copy() as? NSMenu } ?? NSMenu()
        window = (windows?.items ?? []).prefix(2).map(Self.copy)
    }

    private static func copy(_ item: NSMenuItem) -> NSMenuItem { item.copy() as? NSMenuItem ?? item }
}
