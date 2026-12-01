public import AppKit
public import CmuxNextActions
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
    private var item: NSStatusItem?
    private weak var openMenu: NSMenu?

    init(registry: ActionRegistry, icon: NSImage, host: any MenuBarExtraHost,
         floatingPreview: @escaping () -> MenuBarExtra.FloatingPreview?) {
        self.registry = registry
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
            focusCU.image = Self.symbol("eye", label: focusCU.title)
            menu.addItem(focusCU)
        }
        let focusCmuxTitle = String(localized: "menuBar.computerUse.focusCmux", defaultValue: "Focus cmux", bundle: .localizedModule)
        let focusCmux = NSMenuItem(title: focusCmuxTitle, action: #selector(focusCmuxAction(_:)), keyEquivalent: "")
        focusCmux.target = self
        focusCmux.image = Self.symbol("macwindow", label: focusCmuxTitle)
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
                info.image = Self.symbol(session.stopped ? "stop.circle" : (session.acting ? "cursorarrow.motionlines" : "cursorarrow"), label: title)
                menu.addItem(info)

                if session.stopped {
                    let resumeTitle = String(localized: "menuBar.computerUse.resume", defaultValue: "Resume", bundle: .localizedModule)
                    let row = NSMenuItem(title: resumeTitle, action: #selector(resumeAction(_:)), keyEquivalent: "")
                    row.target = self
                    row.representedObject = session.id
                    row.image = Self.symbol("play.circle", label: resumeTitle)
                    row.indentationLevel = 1
                    menu.addItem(row)
                } else if let stopRow = registry.makeArgumentMenuItem(
                    for: "computerUseStop", arguments: ["session": .string(session.id)],
                    title: String(localized: "menuBar.computerUse.stop", defaultValue: "Stop", bundle: .localizedModule)) {
                    stopRow.image = Self.symbol("stop.circle", label: stopRow.title)
                    stopRow.keyEquivalent = ""
                    stopRow.indentationLevel = 1
                    menu.addItem(stopRow)
                }

                let cursorTitle = String(localized: "menuBar.computerUse.showCursor", defaultValue: "Show Cursor", bundle: .localizedModule)
                let cursorRow = NSMenuItem(title: cursorTitle, action: #selector(showCursorAction(_:)), keyEquivalent: "")
                cursorRow.target = self
                cursorRow.representedObject = session.id
                cursorRow.image = Self.symbol("scope", label: cursorTitle)
                cursorRow.indentationLevel = 1
                menu.addItem(cursorRow)

                if let showWin = registry.makeArgumentMenuItem(
                    for: "computerUseFocus", arguments: ["session": .string(session.id)],
                    title: String(localized: "menuBar.computerUse.showWindow", defaultValue: "Show Window", bundle: .localizedModule)) {
                    showWin.image = Self.symbol("macwindow", label: showWin.title)
                    showWin.keyEquivalent = ""
                    showWin.indentationLevel = 1
                    menu.addItem(showWin)
                }
            }
        }

        menu.addItem(.separator())
        if let stopAll = registry.makeMenuItem(for: "computerUseStop") {
            stopAll.title = String(localized: "menuBar.computerUse.stopAll", defaultValue: "Stop Computer Use", bundle: .localizedModule)
            stopAll.image = Self.symbol("stop.circle", label: stopAll.title)
            menu.addItem(stopAll)
        }
        if let shown = floatingPreview()?.shown() {
            let previewTitle = shown
                ? String(localized: "menuBar.computerUse.hidePreview", defaultValue: "Hide Floating Preview", bundle: .localizedModule)
                : String(localized: "menuBar.computerUse.showPreview", defaultValue: "Show Floating Preview", bundle: .localizedModule)
            let row = NSMenuItem(title: previewTitle, action: #selector(togglePreviewAction(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = !shown
            row.image = Self.symbol(shown ? "pip.remove" : "pip", label: previewTitle)
            menu.addItem(row)
        }
        if let activity = registry.makeMenuItem(for: "agentActivity.open") {
            activity.image = Self.symbol("cursorarrow.click.2", label: activity.title)
            menu.addItem(activity)
        }
    }

    /// Focus cmux: brings cmux to the front and reveals the active Computer Use session's calling terminal or chat.
    @objc private func focusCmuxAction(_ sender: Any?) {
        WindowActivation.activateApp()
        _ = registry.perform("showMainWindow", invocation: ActionInvocation(origin: .user))
        if host?.menuBarComputerUseSessions.isEmpty == false {
            _ = registry.perform("computerUseFocusCallingTerminal", invocation: ActionInvocation(origin: .user))
        }
    }

    @objc private func resumeAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        host?.menuBarResumeComputerUse(id)
    }

    @objc private func showCursorAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        host?.menuBarShowComputerUseCursor(id)
    }

    @objc private func togglePreviewAction(_ sender: NSMenuItem) {
        guard let shown = sender.representedObject as? Bool else { return }
        floatingPreview()?.setShown(shown)
    }

    private static func sessionLine(_ session: MenuBarMenuState.ComputerUse.Session) -> String {
        switch (session.agent, session.appName) {
        case (let agent?, let app?): "\(agent) in \(app)"
        case (let agent?, nil): agent
        case (nil, let app?): app
        case (nil, nil): String(localized: "menuBar.computerUse.anAgent", defaultValue: "An agent", bundle: .localizedModule)
        }
    }

    private static func symbol(_ name: String, label: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }
}
