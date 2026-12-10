import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextFloating
import CmuxNextSettings

/// The bottom-left menu and the floating Mini both use the same toggle as the Settings page.
@MainActor final class ChiefMini {
    private let registry: ActionRegistry
    private weak var settings: SettingsController?
    private var observation: Task<Void, Never>?
    private var panel: ChiefMiniPanel?

    init(registry: ActionRegistry) {
        self.registry = registry
    }

    func follow(_ settings: SettingsController) {
        observation?.cancel()
        self.settings = settings
        observation = Task { [weak self, weak settings] in
            for await enabled in ObservationStream({
                settings.map { HomeChiefPetSetting.isEnabled(in: $0) } ?? false
            }) {
                guard let self else { return }
                if enabled {
                    show()
                } else {
                    panel?.orderOut(nil)
                }
            }
        }
    }

    func menuItem() -> NSMenuItem? {
        guard let settings, let descriptor = SettingsSchema.descriptor(for: HomeChiefPetSetting.configPath),
              settings.managedKey(forPath: descriptor.path) == nil else { return nil }
        let enabled = HomeChiefPetSetting.isEnabled(in: settings)
        let item = registry.makeArgumentMenuItem(
            for: "palette.toggleSetting",
            arguments: ["setting": .string(descriptor.id), "on": .bool(!enabled)],
            title: descriptor.title
        )
        item?.identifier = NSUserInterfaceItemIdentifier("cmux.chiefMini.toggle")
        item?.image = NSImage(systemSymbolName: "pawprint", accessibilityDescription: nil)
        item?.state = enabled ? .on : .off
        return item
    }

    private func show() {
        if panel == nil {
            panel = ChiefMiniPanel(
                label: registry.title(for: "home.openChief") ?? "Chief",
                open: { [weak registry] in
                    NSApp.activate()
                    let invocation = ActionInvocation(origin: .user)
                    _ = registry?.perform("home.show", invocation: invocation)
                    _ = registry?.perform("home.openChief", invocation: invocation)
                },
                menu: { [weak self] in self?.contextMenu() }
            )
        }
        panel?.present()
    }

    private func contextMenu() -> NSMenu? {
        let menu = NSMenu()
        if let settings = registry.makeArgumentMenuItem(for: "openSettings", arguments: ["section": .string("chief")]) {
            menu.addItem(settings)
        }
        if let item = menuItem() { menu.addItem(item) }
        return menu.items.isEmpty ? nil : menu
    }
}
