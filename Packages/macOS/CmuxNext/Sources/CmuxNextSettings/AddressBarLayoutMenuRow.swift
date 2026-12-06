public import AppKit
import CmuxNextActions
import CmuxNextDesign

/// "Search Bar Layout" in the tab bar's empty-area menu, above its vertical tabs rows (Lucas 2026-12-04: "order this
/// above turn on vertical tabs"; "change it to Search Bar Layout and have it say Separate, Compact"): a submenu of
/// the two layouts, the one in effect checked. A choice writes `browser.addressBarLayout`, so every window follows.
/// That menu's own rows come from the action catalog, which ships in the pinned app library and has no action for
/// this setting, so the two choices are actions of the row's own registry, as the toolbar's app rows are
/// (`AppToolbarButtons`): `makeMenuItem` builds them and the registry runs and enables them, with no selector of their
/// own (check-menu-actions.py). A menu with no vertical tabs row (a pane with no tab bar) gets none.
@MainActor
public final class AddressBarLayoutMenuRow: NSObject {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.setting.browser.addressBarLayout")
    /// The choices' actions. Not the app's registry: there they would join the palette and the control catalog as a
    /// bare "Separate" and "Compact".
    let registry = ActionRegistry()

    init(isManaged: @escaping () -> Bool, write: @escaping (OmnibarPlacement) -> Void) {
        super.init()
        for layout in OmnibarPlacement.allCases {
            // A layout an administrator set shows its state and takes no click; the layout in effect writes nothing.
            registry.register(Action(id: Self.actionID(of: layout), title: Self.title(of: layout), isEnabled: { !isManaged() }) {
                if layout != OmnibarPlacement.current { write(layout) }
            })
        }
    }

    static func actionID(of layout: OmnibarPlacement) -> ActionID {
        ActionID(rawValue: "settings.browser.addressBarLayout.\(layout.rawValue)")
    }

    /// `menu` with the row. The settings bring the written layout back to every pane (`SettingsApplier.applyPlacement`).
    public static func add(to menu: NSMenu, settings: SettingsController?) -> NSMenu {
        guard let settings else { return menu }
        let path = ChromePlacementSetting.browserAddressBarLayoutPath
        let row = AddressBarLayoutMenuRow(isManaged: { settings.managedKey(forPath: path) != nil }, write: { layout in
            // task-owner: one settings write; ends when it lands
            Task { @MainActor in
                let value: JSONValue? = layout == ChromePlacementSetting.browserAddressBarLayoutDefault ? nil : .string(layout.rawValue)
                do { try await settings.setSetting(at: path, to: value, by: .user) } catch { NSSound.beep() }
            }
        })
        return row.add(to: menu)
    }

    func add(to menu: NSMenu) -> NSMenu {
        let isVerticalTabsRow = { (item: NSMenuItem) in ActionRegistry.menuRun(of: item)?.id.rawValue.hasPrefix("tabs.verticalTabs.") == true }
        guard let below = menu.items.firstIndex(where: isVerticalTabsRow) else { return menu }
        let item = NSMenuItem(title: Self.title, action: nil, keyEquivalent: "")
        // The item keeps the row and its registry: a choice holds its target (the registry's) weakly.
        item.representedObject = self
        item.identifier = Self.identifier
        // Icons are all or none in a group of rows (`ActionRegistry.styleV2`).
        if menu.items[below].image != nil { item.image = NSImage.menuSymbol("menubar.rectangle") }
        let choices = NSMenu(title: Self.title)
        for layout in OmnibarPlacement.allCases {
            guard let choice = registry.makeMenuItem(for: Self.actionID(of: layout)) else { continue }
            choice.state = OmnibarPlacement.current == layout ? .on : .off
            choices.addItem(choice)
        }
        item.submenu = choices
        menu.insertItem(item, at: below)
        return menu
    }

    /// The setting's own title and choice titles (Settings shows the same words).
    static var title: String { String(localized: "settings.browser.addressBarLayout", defaultValue: "Search Bar Layout", bundle: .localizedModule) }
    static func title(of layout: OmnibarPlacement) -> String {
        switch layout {
        case .separate: String(localized: "settings.choice.addressBarLayout.separate", defaultValue: "Separate", bundle: .localizedModule)
        case .compact: String(localized: "settings.choice.addressBarLayout.compact", defaultValue: "Compact", bundle: .localizedModule)
        }
    }
}
