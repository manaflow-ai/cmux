package import AppKit
import os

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
    /// This app's menu bar while Classic's is up.
    private var hostMenus: MenuBar?
    private var classicMenus: MenuBar?
    /// The window that was key last is Classic's (a Dock click brings that one forward).
    private var wasFront = false
    /// A quit is being decided: a Classic still loading does not start.
    private var isQuitting = false
    private var hasTerminated = false
    private let keyWindow: () -> NSWindow?
    private let otherCopyIsOpen: () -> Bool
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "classic")

    struct MenuBar {
        let main: NSMenu
        let windows: NSMenu?
        let help: NSMenu?
    }

    /// `menuTitles`: this app's own titles for `file`, `view`, `window` and `help`, read when Classic's menu bar is made.
    /// `otherCopyIsOpen`: another cmux with this bundle id runs, which may be writing Classic's files.
    package init(plugIns: URL? = Bundle.main.builtInPlugInsURL, menuTitles: @escaping () -> [String: String],
                 keyWindow: @escaping () -> NSWindow? = { NSApp?.keyWindow },
                 otherCopyIsOpen: @escaping () -> Bool = ClassicWindows.otherCopyIsOpen) {
        self.menuTitles = menuTitles
        self.keyWindow = keyWindow
        self.otherCopyIsOpen = otherCopyIsOpen
        let url = plugIns?.appendingPathComponent("CmuxClassic.bundle", isDirectory: true)
        bundleURL = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Whether this build carries Classic.
    package var isBundled: Bool { bundleURL != nil }
    package var unavailableReason: String? { isBundled ? nil : ClassicStrings.notBundled }

    /// Opens a Classic window; the reason when it could not.
    package func openWindow() async -> String? {
        guard !isQuitting else { return nil }
        if let entry { entry.openWindow(); return nil }
        // A second press while Classic loads waits for the same start.
        if let opening { return await opening.value }
        guard let bundleURL else { return ClassicStrings.notBundled }
        // Two Classics would save over each other's session.
        guard !otherCopyIsOpen() else { return ClassicStrings.otherCopy }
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
        guard !isQuitting else { return nil }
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

    /// Whether another copy of this app runs (an older cmux from another folder shares Classic's files). Its helpers
    /// carry its bundle id too, so only a copy's own main program counts.
    package nonisolated static func otherCopyIsOpen() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { app in
            guard app.processIdentifier != getpid(), let program = app.executableURL?.resolvingSymlinksInPath(),
                  let main = app.bundleURL.flatMap(Bundle.init(url:))?.executableURL?.resolvingSymlinksInPath() else { return false }
            return program == main
        }
    }

    /// Follows the key window from here on.
    package func begin(_ entry: any ClassicEntryPoint) {
        self.entry = entry
        entry.windowsChanged = { [weak self] in self?.windowsChanged() }
        windowsChanged()
    }

    package var hasWindows: Bool { entry?.hasWindows ?? false }

    package func owns(_ window: NSWindow?) -> Bool {
        guard let entry, let window else { return false }
        return entry.owns(window)
    }

    // MARK: Menu bar

    private func windowsChanged() {
        // No key window (cmux is behind another app) keeps the bar, unless Classic's last window closed.
        guard let window = keyWindow() else {
            if !hasWindows { wasFront = false; showHostMenus() }
            return
        }
        wasFront = owns(window)
        wasFront ? showClassicMenus() : showHostMenus()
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
        isQuitting = true
        _ = await opening?.value
        guard let entry else { return true }
        return await withCheckedContinuation { continuation in
            entry.prepareToQuit(asking: asking) { continuation.resume(returning: $0) }
        }
    }

    /// Something else, or Classic, refused the quit.
    package func quitWasRefused() {
        isQuitting = false
        entry?.quitWasRefused()
    }

    /// Classic's cleanup and clean-exit mark, once: when the quit is decided, before the quit's deadline can end the process.
    package func willTerminate() {
        guard !hasTerminated else { return }
        hasTerminated = true
        entry?.willTerminate()
    }

    /// Whether an update must wait: a Classic terminal is running something, and it would end with this process.
    package var hasBusyTerminals: Bool { entry?.hasBusyTerminals ?? false }

    package func opens(_ url: URL) -> Bool { entry?.open(url) ?? false }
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
        // This app's Zoom finds its own windows only: Classic's is the standard one, under the same title.
        let rows = (windows?.items ?? []).prefix(2)
        window = rows.prefix(1).map(Self.copy)
            + rows.dropFirst().map { NSMenuItem(title: $0.title, action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "") }
    }

    private static func copy(_ item: NSMenuItem) -> NSMenuItem { item.copy() as? NSMenuItem ?? item }
}
