public import AppKit
public import CmuxNextActions
import CmuxNextDesign
import Foundation

/// Data supplied by the host for opening native New Tab omnibar menus (Extensions, Browser Profile, More).
@MainActor
public struct AgentPaneNewTabToolbarMenuContext {
    public var tabKey: String
    public var registry: ActionRegistry
    public var profileMenu: () -> NSMenu
    public var extensions: () -> [(id: String, name: String)]
    public var showInToolbar: () -> NSMenuItem?

    public init(
        tabKey: String,
        registry: ActionRegistry,
        profileMenu: @escaping () -> NSMenu,
        extensions: @escaping () -> [(id: String, name: String)],
        showInToolbar: @escaping () -> NSMenuItem?
    ) {
        self.tabKey = tabKey
        self.registry = registry
        self.profileMenu = profileMenu
        self.extensions = extensions
        self.showInToolbar = showInToolbar
    }
}

/// Builds and presents native menus for the New Tab omnibar's trailing buttons (owned per `AgentPaneView`).
@MainActor
final class AgentPaneNewTabToolbarPresenter {
    private var openGlass: (button: AgentPaneNewTabToolbarButton, menu: GlassMenu)?
    private var lastClosed: (button: AgentPaneNewTabToolbarButton, at: TimeInterval)?

    private static let browserOnlyMoreActions: Set<ActionID> = [
        "find",
        "browserPrint",
        "browserDevice",
        "browserScreenshotSection",
        "browserScreenshotPage",
        "toggleBrowserFocusMode",
        "browser.openInWebKit",
        "browser.openInChromium",
    ]

    func dismiss() {
        openGlass?.menu.close()
        openGlass = nil
    }

    @discardableResult
    func present(
        _ button: AgentPaneNewTabToolbarButton,
        context: AgentPaneNewTabToolbarMenuContext,
        anchor: NSView
    ) -> Bool {
        guard anchor.window != nil else { return false }
        if toggleIfOpen(button) { return true }
        switch button {
        case .profile:
            let menu = context.profileMenu()
            menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: anchor, gap: 4), in: anchor)
            return true
        case .more:
            return showGlass(Self.moreMenu(context: context), for: button, anchor: anchor)
        case .extensions:
            return showGlass(Self.extensionsMenu(context: context), for: button, anchor: anchor)
        }
    }

    private func toggleIfOpen(_ button: AgentPaneNewTabToolbarButton) -> Bool {
        if let open = openGlass, open.menu.isShown {
            let same = open.button == button
            open.menu.close()
            openGlass = nil
            if same { return true }
        }
        // A web button's click fires on mouseup right after GlassMenu's mousedown dismiss; do not immediately reopen.
        if let closed = lastClosed, closed.button == button,
           ProcessInfo.processInfo.systemUptime - closed.at < 0.25 {
            lastClosed = nil
            return true
        }
        return false
    }

    private func showGlass(_ menu: NSMenu, for button: AgentPaneNewTabToolbarButton, anchor: NSView) -> Bool {
        let glass = GlassMenu(menu: menu)
        glass.onClose = { [weak self, weak glass] in
            guard let self, self.openGlass?.menu === glass else { return }
            self.openGlass = nil
            self.lastClosed = (button, ProcessInfo.processInfo.systemUptime)
        }
        guard glass.show(from: anchor, trailing: true) else { return false }
        openGlass = (button, glass)
        return true
    }

    private static func moreMenu(context: AgentPaneNewTabToolbarMenuContext) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: context.tabKey)
        let footer = context.showInToolbar().map { [$0] } ?? []
        let menu = context.registry.makeBrowserMoreMenu(
            tabKey: context.tabKey,
            buttons: [],
            chromium: true,
            toolsFooter: footer,
            zoomRow: { _ in nil }
        )
        pruneBrowserOnlyItems(in: menu, target: target, registry: context.registry)
        return menu
    }

    private static func pruneBrowserOnlyItems(in menu: NSMenu, target: ActionTargetRef, registry: ActionRegistry) {
        for index in stride(from: menu.items.count - 1, through: 0, by: -1) {
            let item = menu.items[index]
            if let submenu = item.submenu {
                pruneBrowserOnlyItems(in: submenu, target: target, registry: registry)
                if submenu.items.isEmpty { menu.removeItem(at: index) }
                continue
            }
            guard let id = ActionRegistry.menuRun(of: item)?.id else { continue }
            if id == "browser.downloads.show" {
                if let folder = registry.makeContextMenuItem(
                    for: "browser.downloads.showFolder",
                    in: .browserPage,
                    target: target,
                    title: item.title
                ) {
                    folder.image = nil
                    menu.removeItem(at: index)
                    menu.insertItem(folder, at: index)
                } else {
                    menu.removeItem(at: index)
                }
            } else if browserOnlyMoreActions.contains(id) {
                menu.removeItem(at: index)
            }
        }
        dropStraySeparators(in: menu)
    }

    private static func dropStraySeparators(in menu: NSMenu) {
        for index in stride(from: menu.items.count - 1, through: 0, by: -1) where menu.items[index].isSeparatorItem {
            if index == 0 || index == menu.items.count - 1 || menu.items[index - 1].isSeparatorItem {
                menu.removeItem(at: index)
            }
        }
    }

    private static func extensionsMenu(context: AgentPaneNewTabToolbarMenuContext) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: context.tabKey)
        let enabled = context.extensions()
        let menu = NSMenu()
        if enabled.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "newTab.extensions.none", defaultValue: "No extensions installed", table: "NewTab"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for ext in enabled {
                guard let row = context.registry.makeContextMenuItem(
                    for: "browser.extension.details",
                    in: .browserPage,
                    target: target,
                    arguments: ["extension": .string(ext.id)],
                    title: ext.name
                ) else { continue }
                row.image = nil
                menu.addItem(row)
            }
        }
        let footer = context.registry.contextMenuItems(
            for: .browserPage,
            target: target,
            entries: [.action("browser.extensions.manage"), .action("browser.extensions.webStore")]
        )
        if !footer.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in footer {
                item.image = nil
                menu.addItem(item)
            }
        }
        return menu
    }
}
