public import AppKit
import CmuxNextActions
import CmuxNextDesign

/// The dedicated macOS menu bar item for active cmux Computer Use sessions:
/// shows the cmux NEXT Computer Use logo kite while an agent session is active,
/// with quick actions to Focus Computer Use, Focus cmux, Show Cursor, and Stop Computer Use.
@MainActor
final class ComputerUseStatusItem: NSObject, NSMenuDelegate {
    private let registry: ActionRegistry
    private let icon: NSImage
    private weak var host: (any MenuBarExtraHost)?
    private let floatingPreview: () -> MenuBarExtra.FloatingPreview?
    /// The menu bar extra's command target: its rows run the same commands as the main item's Computer Use rows.
    private let commands: MenuBarCommandTarget
    private struct SymbolKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let label: String
    }
    private static let symbolCacheLimit = 32
    private var item: NSStatusItem?
    private weak var openMenu: NSMenu?
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    var resolveSymbol: @MainActor (String, CGFloat, String) -> NSImage? = { name, pointSize, label in
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    init(registry: ActionRegistry, icon: NSImage, host: any MenuBarExtraHost, commands: MenuBarCommandTarget,
         floatingPreview: @escaping () -> MenuBarExtra.FloatingPreview?) {
        self.registry = registry
        self.commands = commands
        self.icon = icon
        self.host = host
        self.floatingPreview = floatingPreview
        icon.isTemplate = true
        icon.accessibilityDescription = String(localized: "menuBar.computerUse.title", defaultValue: "cmux Computer Use", bundle: .localizedModule)
        super.init()
    }

    var isShown: Bool { item != nil }

    /// Shows the dedicated Computer Use item while Computer Use is available and has an active
    /// (non-stopped) session or is actively acting, and hides it otherwise. Refreshes an open menu in place.
    func sync(active: Bool) {
        guard let host else { return hide() }
        let hasActiveSession = host.menuBarComputerUseSessions.contains { !$0.stopped }
        let shouldShow = host.menuBarComputerUseAvailable && (active || hasActiveSession)
        if shouldShow {
            show()
            if let menu = openMenu { fill(menu) }
        } else {
            hide()
        }
    }

    func hide() {
        openMenu?.cancelTracking()
        openMenu = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    private func show() {
        guard item == nil else { return }
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.imageScaling = .scaleProportionallyDown
        statusItem.button?.image = icon
        statusItem.button?.identifier = NSUserInterfaceItemIdentifier("cmux.menuBarExtra.computerUse")
        let menu = NSMenu(title: String(localized: "menuBar.computerUse.title", defaultValue: "cmux Computer Use", bundle: .localizedModule))
        menu.delegate = self
        statusItem.menu = menu
        item = statusItem
    }

    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu) }
    func menuWillOpen(_ menu: NSMenu) { openMenu = menu }
    func menuDidClose(_ menu: NSMenu) { openMenu = nil }

    private func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = true
        guard let host else { return }
        let sessions = host.menuBarComputerUseSessions

        if let focusCU = registry.makeMenuItem(for: "computerUseFocus") {
            focusCU.title = String(localized: "menuBar.computerUse.focusTarget", defaultValue: "Focus Computer Use", bundle: .localizedModule)
            focusCU.image = symbol("eye", label: focusCU.title)
            menu.addItem(focusCU)
        }
        let focusCmuxTitle = String(localized: "menuBar.computerUse.focusCmux", defaultValue: "Focus cmux", bundle: .localizedModule)
        let focusCmux = commands.item(.focusCmux, title: focusCmuxTitle)
        focusCmux.image = symbol("macwindow", label: focusCmuxTitle)
        menu.addItem(focusCmux)

        if !sessions.isEmpty {
            menu.addItem(.separator())
            for session in sessions.prefix(MenuBarMenuSpec.computerUseSessionLimit) {
                let line = Self.sessionLine(session)
                let title = session.stopped
                    ? String(localized: "menuBar.computerUse.stoppedLine", defaultValue: "\(line) (Stopped)", bundle: .localizedModule)
                    : line
                let info = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                info.isEnabled = false
                info.image = symbol(session.stopped ? "stop.circle" : (session.acting ? "cursorarrow.motionlines" : "cursorarrow"), label: title)
                menu.addItem(info)

                if session.stopped {
                    let resumeTitle = String(localized: "menuBar.computerUse.resume", defaultValue: "Resume", bundle: .localizedModule)
                    let row = commands.item(.computerUseResume(session.id), title: resumeTitle)
                    row.image = symbol("play.circle", label: resumeTitle)
                    row.indentationLevel = 1
                    menu.addItem(row)
                } else if let stopRow = registry.makeArgumentMenuItem(
                    for: "computerUseStop", arguments: ["session": .string(session.id)],
                    title: String(localized: "menuBar.computerUse.stop", defaultValue: "Stop", bundle: .localizedModule)) {
                    stopRow.image = symbol("stop.circle", label: stopRow.title)
                    stopRow.keyEquivalent = ""
                    stopRow.indentationLevel = 1
                    menu.addItem(stopRow)
                }

                let cursorTitle = String(localized: "menuBar.computerUse.showCursor", defaultValue: "Show Cursor", bundle: .localizedModule)
                let cursorRow = commands.item(.computerUseShowCursor(session.id), title: cursorTitle)
                cursorRow.image = symbol("scope", label: cursorTitle)
                cursorRow.indentationLevel = 1
                menu.addItem(cursorRow)

                if let showWin = registry.makeArgumentMenuItem(
                    for: "computerUseFocus", arguments: ["session": .string(session.id)],
                    title: String(localized: "menuBar.computerUse.showWindow", defaultValue: "Show Window", bundle: .localizedModule)) {
                    showWin.image = symbol("macwindow", label: showWin.title)
                    showWin.keyEquivalent = ""
                    showWin.indentationLevel = 1
                    menu.addItem(showWin)
                }
            }
        }

        menu.addItem(.separator())
        if let stopAll = registry.makeMenuItem(for: "computerUseStop") {
            stopAll.title = String(localized: "menuBar.computerUse.stopAll", defaultValue: "Stop Computer Use", bundle: .localizedModule)
            stopAll.image = symbol("stop.circle", label: stopAll.title)
            menu.addItem(stopAll)
        }
        if let shown = floatingPreview()?.shown() {
            let previewTitle = shown
                ? String(localized: "menuBar.computerUse.hidePreview", defaultValue: "Hide Floating Preview", bundle: .localizedModule)
                : String(localized: "menuBar.computerUse.showPreview", defaultValue: "Show Floating Preview", bundle: .localizedModule)
            let row = commands.item(.computerUseFloatingPreview(!shown), title: previewTitle)
            row.image = symbol(shown ? "pip.remove" : "pip", label: previewTitle)
            menu.addItem(row)
        }
        if let activity = registry.makeMenuItem(for: "agentActivity.open") {
            activity.image = symbol("cursorarrow.click.2", label: activity.title)
            menu.addItem(activity)
        }
    }

    private static func sessionLine(_ session: MenuBarMenuState.ComputerUse.Session) -> String {
        switch (session.agent, session.appName) {
        case (let agent?, let app?): "\(agent) in \(app)"
        case (let agent?, nil): agent
        case (nil, let app?): app
        case (nil, nil): String(localized: "menuBar.computerUse.anAgent", defaultValue: "An agent", bundle: .localizedModule)
        }
    }

    func symbol(_ name: String, label: String) -> NSImage? {
        let pointSize = NSFont.menuFont(ofSize: 0).pointSize
        let key = SymbolKey(name: name, pointSize: pointSize, label: label)
        if let cached = cachedSymbols[key] { return cached }
        guard let image = resolveSymbol(name, pointSize, label) else { return nil }
        if cachedSymbols.count >= Self.symbolCacheLimit { cachedSymbols.removeAll(keepingCapacity: true) }
        cachedSymbols[key] = image
        return image
    }
}
