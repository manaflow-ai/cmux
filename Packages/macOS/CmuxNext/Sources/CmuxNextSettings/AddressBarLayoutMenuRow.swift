public import AppKit
import CmuxNextActions
import CmuxNextDesign

/// "Search Bar Layout" in the tab bar's empty-area menu, above its vertical tabs rows (Lucas 2026-12-04: "order this
/// above turn on vertical tabs"; "change it to Search Bar Layout and have it say Separate, Compact"): a submenu of
/// the two layouts, the one in effect checked. A choice writes `browser.addressBarLayout`, so every window follows.
/// A hand row: that menu's own rows come from the action catalog, which ships in the pinned app library. A menu with
/// no vertical tabs row (a pane with no tab bar) gets none. The address field's right-click menu shows the same row
/// (``item(settings:)``; Lucas 2026-12-05: "also add Search Bar Layout to right clicking the omnibar here too").
@MainActor
public final class AddressBarLayoutMenuRow: NSObject, NSMenuItemValidation {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.setting.browser.addressBarLayout")
    private let isManaged: () -> Bool
    private let write: (OmnibarPlacement) -> Void

    init(isManaged: @escaping () -> Bool, write: @escaping (OmnibarPlacement) -> Void) {
        (self.isManaged, self.write) = (isManaged, write)
    }

    /// `menu` with the row. The settings bring the written layout back to every pane (`SettingsApplier.applyPlacement`).
    public static func add(to menu: NSMenu, settings: SettingsController?) -> NSMenu {
        row(settings: settings)?.add(to: menu) ?? menu
    }

    /// The row alone, with no icon, for a menu that places it itself (the address field's right-click menu, whose
    /// own rows show none). Nil with no settings to write.
    public static func item(settings: SettingsController?) -> NSMenuItem? {
        row(settings: settings)?.item(icon: false)
    }

    private static func row(settings: SettingsController?) -> AddressBarLayoutMenuRow? {
        guard let settings else { return nil }
        let path = ChromePlacementSetting.browserAddressBarLayoutPath
        return AddressBarLayoutMenuRow(isManaged: { settings.managedKey(forPath: path) != nil }, write: { layout in
            // task-owner: one settings write; ends when it lands
            Task { @MainActor in
                let value: JSONValue? = layout == ChromePlacementSetting.browserAddressBarLayoutDefault ? nil : .string(layout.rawValue)
                do { try await settings.setSetting(at: path, to: value, by: .user) } catch { NSSound.beep() }
            }
        })
    }

    func add(to menu: NSMenu) -> NSMenu {
        let isVerticalTabsRow = { (item: NSMenuItem) in ActionRegistry.menuRun(of: item)?.id.rawValue.hasPrefix("tabs.verticalTabs.") == true }
        guard let below = menu.items.firstIndex(where: isVerticalTabsRow) else { return menu }
        // Icons are all or none in a group of rows (`ActionRegistry.styleV2`).
        menu.insertItem(item(icon: menu.items[below].image != nil), at: below)
        return menu
    }

    /// The row: its title and a submenu of the layouts, the one in effect checked.
    func item(icon: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: Self.title, action: nil, keyEquivalent: "")
        // The item keeps the row: a choice holds its target weakly.
        item.representedObject = self
        item.identifier = Self.identifier
        if icon { item.image = NSImage.menuSymbol("menubar.rectangle") }
        let choices = NSMenu(title: Self.title)
        for layout in OmnibarPlacement.allCases {
            let choice = NSMenuItem(title: Self.title(of: layout), action: #selector(choose(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = layout.rawValue
            choice.state = OmnibarPlacement.current == layout ? .on : .off
            choices.addItem(choice)
        }
        item.submenu = choices
        return item
    }

    @objc func choose(_ sender: NSMenuItem) {
        guard let layout = (sender.representedObject as? String).flatMap(OmnibarPlacement.init(rawValue:)), layout != OmnibarPlacement.current else { return }
        write(layout)
    }

    /// A layout an administrator set shows its state and takes no click.
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { !isManaged() }

    /// The setting's own title and choice titles (Settings shows the same words).
    static var title: String { String(localized: "settings.browser.addressBarLayout", defaultValue: "Search Bar Layout", bundle: .localizedModule) }
    static func title(of layout: OmnibarPlacement) -> String {
        switch layout {
        case .separate: String(localized: "settings.choice.addressBarLayout.separate", defaultValue: "Separate", bundle: .localizedModule)
        case .compact: String(localized: "settings.choice.addressBarLayout.compact", defaultValue: "Compact", bundle: .localizedModule)
        }
    }
}
