import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextDevices

/// Screen Sharing ▸ in the new tab ⌄ menu (and the pane and tab menus' Screen Sharing row): one row per
/// machine this Mac can view, so one click opens that machine's screen, then All Devices… (the Screen
/// Sharing page). Leo, 2026-11-18 (c-b99282b1ed): "you should be able to click the chevron next to teh +
/// of new tab and just go there", "i should be able to see into any connected mac or linux machine".
/// Which machines, their order and why one cannot be viewed are Rust's (``ScreenPicker``); this draws them.
/// A machine that cannot be viewed names why ("Sharing off", "Not allowed", "Offline") and, where its
/// host can fix it, opens the one step to do there (``MacScreenHostSetupGuide``).
@MainActor
struct MacScreenPickerMenu {
    let pages: MacScreenPages
    let registry: ActionRegistry

    static let action: ActionID = "macScreen.open"
    private static let symbolCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private static func cachedSymbol(_ name: String) -> NSImage? {
        let key = name as NSString
        if let cached = symbolCache.object(forKey: key) { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        symbolCache.setObject(image, forKey: key)
        return image
    }

    /// The submenu for a Screen Sharing row on `target`: This Mac first (one of its own windows in a pane, the
    /// app pane: no hub or sign-in needed), then the machines this Mac can view, then All Devices…; nil in a menu
    /// scoped to another machine. This Mac's own panes pass their daemon's id, `local` (``DaemonService/isLocal``),
    /// so `local` counts as this Mac.
    func menu(target: ActionTargetRef?, machineID: String?) -> NSMenu? {
        guard Self.isThisMac(machineID) else { return nil }
        let menu = NSMenu(title: registry.title(for: Self.action) ?? "")
        menu.addItem(thisMacItem(target: target))
        if let hub = pages.hub {
            let connected = hub.connection == .connected
            let machines = MacScreenHomeSnapshot.listed(hub.otherDevices).map { device in
                ScreenPicker.Machine(device, onlineKnown: connected,
                                     allowsRequests: MacScreenAccess(hub.scope(host: device.id, viewer: hub.identity.id)).allowsRequests)
            }
            let rows = ScreenPicker.make(machines).rows
            if !rows.isEmpty {
                let thisMac = MacScreenHostSetupGuide.ThisMac(id: hub.identity.id, name: hub.thisDevice?.name ?? hub.deviceName)
                menu.addItem(.separator())
                rows.map { item(for: $0, target: target, thisMac: thisMac) }.forEach(menu.addItem)
            }
        }
        menu.addItem(.separator())
        if let all = registry.makeArgumentMenuItem(for: Self.action, target: target, title: Self.allDevices) {
            all.image = nil
            all.setAccessibilityIdentifier("macScreen.picker.allDevices")
            menu.addItem(all)
        }
        return menu
    }

    /// This Mac ▸ its windows (the app pane).
    private func thisMacItem(target: ActionTargetRef?) -> NSMenuItem {
        let item = NSMenuItem(title: MacScreenPages.thisMacTitle, action: nil, keyEquivalent: "")
        item.image = Self.cachedSymbol("macwindow")
        item.setAccessibilityIdentifier("macScreen.picker.thisMac")
        item.submenu = Self.thisMacWindowsMenu(registry: registry, target: target)
        return item
    }

    /// This Mac's windows, front to back, one row each: a click runs `appPane.open` with that window.
    static func thisMacWindowsMenu(registry: ActionRegistry, target: ActionTargetRef?) -> NSMenu {
        let menu = NSMenu(title: MacScreenPages.thisMacTitle)
        let windows = MacScreenLocalWindows.offered()
        for window in windows {
            guard let item = registry.makeArgumentMenuItem(for: MacScreenActions.appPaneAction, target: target,
                                                           arguments: ["window": .int(Int(window.id))], title: window.menuTitle) else { continue }
            item.image = nil
            item.setAccessibilityIdentifier("macScreen.picker.thisMac.\(window.id)")
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            let none = NSMenuItem(title: L.t("macScreen.picker.noAppWindows", "No App Windows"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            none.toolTip = MacScreenLocalWindows.message(key: nil, value: "")
            menu.addItem(none)
        }
        return menu
    }

    /// Open App in Pane… from the palette: This Mac's windows as a menu in the middle of the key window.
    static func popUpThisMac(registry: ActionRegistry, target: ActionTargetRef?) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let view = window.contentView else { return }
        let menu = thisMacWindowsMenu(registry: registry, target: target)
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX, y: view.bounds.midY), in: view)
    }

    private func item(for row: ScreenPicker.Row, target: ActionTargetRef?, thisMac: MacScreenHostSetupGuide.ThisMac) -> NSMenuItem {
        let image = Self.cachedSymbol(row.symbol)
        if row.opens, let item = registry.makeArgumentMenuItem(for: Self.action, target: target,
                                                               arguments: ["device": .string(row.id)], title: row.name) {
            item.image = image
            item.setAccessibilityIdentifier("macScreen.picker.\(row.name)")
            return item
        }
        let reason = Self.reason(row.state)
        let item = NSMenuItem(title: row.name, action: nil, keyEquivalent: "")
        item.image = image
        item.setAccessibilityIdentifier("macScreen.picker.\(row.name)")
        if #available(macOS 14.4, *) {
            item.subtitle = reason
        } else {
            item.title = "\(row.name) — \(reason)"
        }
        if let fix = row.fix {
            // Enabled: a click opens the one step its host takes, not a dead grey row.
            let guide = MacScreenHostSetupGuide(host: row.name, fix: fix, thisMac: thisMac)
            let runner = MacScreenMenuRunner { guide.present(in: NSApp.keyWindow ?? NSApp.mainWindow) }
            item.target = runner
            item.action = #selector(MacScreenMenuRunner.run)
            item.representedObject = runner
            item.toolTip = guide.line
        } else {
            item.isEnabled = false
        }
        return item
    }

    static func reason(_ state: ScreenPicker.State) -> String {
        switch state {
        case .view: ""
        case .sharingOff: L.t("macScreen.home.sharingOff", "Sharing off")
        case .notAllowed: L.t("macScreen.home.blockedShort", "Not allowed")
        case .offline: L.t("macScreen.picker.offline", "Offline")
        }
    }

    /// Whether a menu scoped to `machineID` is this Mac's: no machine, or the local daemon's `local`.
    static func isThisMac(_ machineID: String?) -> Bool {
        machineID == nil || machineID == "local"
    }

    static var allDevices: String { L.t("macScreen.picker.allDevices", "All Devices…") }
}

/// A menu row's click, for a row that runs no action (``NSMenuItem/target`` is weak: the item keeps it).
@MainActor
final class MacScreenMenuRunner: NSObject {
    private let perform: () -> Void

    init(_ perform: @escaping () -> Void) {
        self.perform = perform
    }

    @objc func run() { perform() }
}

/// The one step a host takes so this Mac can view it, for a machine whose row says "Sharing off" or
/// "Not allowed" (Leo, 2026-11-18, c-2e1353ee11: "the whole \"allow blah blah\" is so annoying too").
/// Sharing off: Share This Mac there runs the whole setup as one guided step (the switch, Screen
/// Recording, Accessibility; ``CmuxRemoteSharingSetup``), and `cmux remote-host share on` there starts it.
/// Not allowed: its Settings › Devices lets this Mac in, and `cmux remote-host access` there does it.
/// It cannot run on the host from here: this Mac's signed approval has no carrier to it yet
/// (`share.needs_same_account_control`, cmux-tui `remote_host/share_approval.rs`).
@MainActor
struct MacScreenHostSetupGuide {
    struct ThisMac: Equatable {
        var id: String
        var name: String
    }

    let host: String
    let fix: ScreenPicker.Fix
    let thisMac: ThisMac

    var title: String {
        switch fix {
        case .shareThisMac: String(format: L.t("macScreen.guide.share.title", "Turn On Screen Sharing on %@"), host)
        case .deviceAccess: String(format: L.t("macScreen.guide.access.title", "Let %@ In on %@"), thisMac.name, host)
        }
    }

    /// The step, in one line (the dialog's first line and the row's tooltip).
    var line: String {
        switch fix {
        case .shareThisMac:
            String(format: L.t("macScreen.guide.share.body", "On %@, turn on Share This Mac. One guided step turns sharing on and asks for Screen Recording and Accessibility."), host)
        case .deviceAccess:
            String(format: L.t("macScreen.guide.access.body", "On %@, open Settings › Devices and set %@ to View Only or Full Control."), host, thisMac.name)
        }
    }

    /// The command that takes the step on the host, run there (by the person or an agent).
    var command: String {
        switch fix {
        case .shareThisMac: "cmux remote-host share on"
        case .deviceAccess: "cmux remote-host access \(thisMac.id) full"
        }
    }

    var spec: CmuxDialogSpec {
        CmuxDialogSpec(title: title,
                       lines: [line, String(format: L.t("macScreen.guide.command", "Or run this on %@: %@"), host, command)],
                       buttons: [.cancel(), CmuxDialogButton(id: "copy", title: L.t("macScreen.guide.copy", "Copy Command"), role: .default)],
                       identifier: "cmux.dialog.macScreen.hostSetup")
    }

    func present(in window: NSWindow?) {
        let command = command
        CmuxDialogCenter.shared.present(spec, in: window.map(CmuxDialogScope.window) ?? .app) { answer in
            guard answer.button == "copy" else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }
}
